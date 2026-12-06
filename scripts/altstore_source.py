#!/usr/bin/env python3
"""Publish Theta builds to the private AltStore source on the NAS.

The source is served tailnet-only by `tailscale serve` on the NAS:
  https://nas.quail-trench.ts.net/theta/apps.json   (folder /volume1/docker/theta-altstore)
Add that URL as a source in AltStore on the phone; AltServer on the Mac still does the signing.

Usage (after ./build.sh sideload):
  python3 -I scripts/altstore_source.py publish            # build noext IPA, upload, update apps.json
  python3 -I scripts/altstore_source.py publish --dry-run  # show the new apps.json, upload nothing

The IPA is the build with PlugIns/ and Extensions/ removed, because Instagram's extensions depend on
Meta's app groups, which a re-signed build cannot hold (NOTES-local.md § App extensions).
"""
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from datetime import date

BASE_URL = "https://nas.quail-trench.ts.net/theta"
NAS_HOST = "nas"
NAS_DIR = "/volume1/docker/theta-altstore"
KEEP_VERSIONS = 3
ICON_NAME = "icon.png"
BUNDLE_ID = "com.burbn.instagram"
STRIPPED_DIRS = ("PlugIns", "Extensions", "Watch", "com.apple.WatchPlaceholder")

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_SAFE_NAME = re.compile(r"^[A-Za-z0-9._-]+$")
_HEX64 = re.compile(r"^[0-9a-f]{64}$")


# ---------------------------------------------------------------- pure source logic

def new_source(base_url):
    """An empty source with the one app entry Theta publishes."""
    return {
        "name": "Theta (private)",
        "identifier": "ts.net.quail-trench.nas.theta",
        "sourceURL": f"{base_url}/apps.json",
        "apps": [{
            "name": "Instagram (Theta)",
            "bundleIdentifier": BUNDLE_ID,
            "developerName": "Theta fork, built locally",
            "subtitle": "Instagram with Theta injected",
            "localizedDescription": "Private builds of Instagram with the Theta tweak, built from the local-build-notes branch. App extensions are stripped.",
            "iconURL": f"{base_url}/{ICON_NAME}",
            "versions": [],
        }],
    }


def version_entry(*, base_url, filename, version, build_version, date, size, sha256, min_os, description):
    if not _SAFE_NAME.match(filename):
        raise ValueError(f"unsafe IPA filename: {filename!r}")
    if not _HEX64.match(sha256):
        raise ValueError("sha256 must be 64 lowercase hex characters")
    return {
        "version": version,
        "buildVersion": build_version,
        "date": date,
        "localizedDescription": description,
        "downloadURL": f"{base_url}/ipa/{filename}",
        "size": int(size),
        "sha256": sha256,
        "minOSVersion": min_os,
    }


def _filename(entry):
    return entry["downloadURL"].rsplit("/", 1)[1]


def add_version(source, entry, keep):
    """Return (new_source, pruned_filenames). Newest first; a re-published file replaces its entry."""
    if keep < 1:
        raise ValueError("keep must be at least 1")
    app = source["apps"][0]
    others = [v for v in app["versions"] if _filename(v) != _filename(entry)]
    versions = [entry] + others
    kept, dropped = versions[:keep], versions[keep:]
    new_app = {**app, "versions": kept}
    new_src = {**source, "apps": [new_app] + source["apps"][1:]}
    return new_src, [_filename(v) for v in dropped]


def permissions_from(info, entitlements):
    """AltStore's appPermissions: it refuses to install an app whose Info.plist usage descriptions or
    signed entitlements are not all declared by the source (VerificationError 6)."""
    privacy = {k: v for k, v in sorted(info.items()) if k.endswith("UsageDescription") and isinstance(v, str)}
    return {"entitlements": sorted(entitlements), "privacy": privacy}


def with_permissions(source, permissions):
    app = {**source["apps"][0], "appPermissions": permissions}
    return {**source, "apps": [app] + source["apps"][1:]}


# ---------------------------------------------------------------- side effects

def _run(args, **kw):
    return subprocess.run(args, check=True, stdin=kw.pop("stdin", subprocess.DEVNULL), **kw)


def _ssh(command, capture=False):
    return _run(["ssh", "-o", "BatchMode=yes", NAS_HOST, command],
                capture_output=capture, text=True)


def _scp(local, remote_path):
    """Copy a file to the NAS over plain ssh. Synology disables SFTP, which modern scp needs."""
    with open(local, "rb") as fh:
        _run(["ssh", "-o", "BatchMode=yes", NAS_HOST, f"cat > {remote_path}"], stdin=fh)


def _git(*args):
    return subprocess.run(["git", "-C", REPO, *args], check=True, capture_output=True, text=True).stdout.strip()


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def signed_entitlements(app_path):
    """Entitlement keys in the main binary's signature (the ad hoc build signs none)."""
    exe = os.path.join(app_path, plistlib.load(open(os.path.join(app_path, "Info.plist"), "rb"))["CFBundleExecutable"])
    out = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", exe],
                         capture_output=True, check=True).stdout
    return sorted(plistlib.loads(out).keys()) if out.strip() else []


def build_noext_ipa(app_path, out_ipa):
    """Zip app_path into out_ipa as Payload/<app>, leaving out extension bundles."""
    stage = tempfile.mkdtemp(prefix="altstage-", dir=os.path.join(REPO, "output"))
    try:
        payload = os.path.join(stage, "Payload")
        dest = os.path.join(payload, os.path.basename(app_path))
        ignore = lambda d, names: [n for n in names if d == app_path and n in STRIPPED_DIRS]
        shutil.copytree(app_path, dest, symlinks=True, ignore=ignore)
        if os.path.exists(out_ipa):
            os.remove(out_ipa)
        _run(["zip", "-qry", os.path.abspath(out_ipa), "Payload"], cwd=stage)
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def fetch_current_source():
    res = subprocess.run(["ssh", "-o", "BatchMode=yes", NAS_HOST, f"cat {NAS_DIR}/apps.json"],
                         stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if res.returncode != 0:
        if "No such file" in res.stderr:
            return new_source(BASE_URL)
        raise RuntimeError(f"could not read apps.json from the NAS: {res.stderr.strip()}")
    return json.loads(res.stdout)


def verify_published(entry):
    """Fetch apps.json and the IPA headers over tailnet HTTPS, as the phone will."""
    with urllib.request.urlopen(f"{BASE_URL}/apps.json", timeout=60) as r:
        live = json.load(r)
    if live["apps"][0]["versions"][0]["sha256"] != entry["sha256"]:
        raise RuntimeError("served apps.json does not list the new build first")
    req = urllib.request.Request(entry["downloadURL"], method="HEAD")
    with urllib.request.urlopen(req, timeout=60) as r:
        length = int(r.headers.get("Content-Length", "-1"))
    if length != entry["size"]:
        raise RuntimeError(f"served IPA is {length} bytes, expected {entry['size']}")


def publish(app_path, keep, dry_run):
    info = plistlib.load(open(os.path.join(app_path, "Info.plist"), "rb"))
    if not os.path.isfile(os.path.join(app_path, "Theta.dylib")):
        sys.exit(f"error: {app_path} has no Theta.dylib — run ./build.sh sideload first")
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        sys.exit(f"error: bundle id is {info.get('CFBundleIdentifier')!r}, expected {BUNDLE_ID}")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    # Name the build after the last commit that changed what goes into Theta.dylib, not HEAD,
    # so a docs-only commit does not make an identical build look new.
    sha = _git("log", "-1", "--format=%h", "--", "Source", "Include", "Makefile")
    if _git("status", "--porcelain", "--", "Source", "Include", "Makefile"):
        sys.exit("error: Source/, Include/ or Makefile has uncommitted changes; commit first so the build is traceable")
    filename = f"Instagram_{version}_theta_{sha}.ipa"
    out_ipa = os.path.join(REPO, "artifacts", filename)

    print(f"building {out_ipa}")
    build_noext_ipa(app_path, out_ipa)
    entry = version_entry(
        base_url=BASE_URL, filename=filename, version=version, build_version=build,
        date=date.today().isoformat(), size=os.path.getsize(out_ipa), sha256=_sha256(out_ipa),
        min_os=info.get("MinimumOSVersion", "16.0"),
        description=f"Theta {sha}: {_git('log', '-1', '--format=%s', sha)}",
    )
    perms = permissions_from(info, signed_entitlements(app_path))
    new_src, pruned = add_version(with_permissions(fetch_current_source(), perms), entry, keep)
    print(json.dumps(new_src, indent=2))
    if dry_run:
        print("dry run: nothing uploaded")
        return

    print(f"uploading {filename} ({entry['size'] / 1e6:.0f} MB)")
    _scp(out_ipa, f"{NAS_DIR}/ipa/.{filename}.part")
    _ssh(f"mv {NAS_DIR}/ipa/.{filename}.part {NAS_DIR}/ipa/{filename} && chmod 644 {NAS_DIR}/ipa/{filename}")
    _scp(os.path.join(app_path, "Icon-60-Prod@2x.png"), f"{NAS_DIR}/{ICON_NAME}")
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fh:
        json.dump(new_src, fh, indent=2)
        tmp = fh.name
    try:
        _scp(tmp, f"{NAS_DIR}/.apps.json.tmp")
    finally:
        os.remove(tmp)
    _ssh(f"chmod 644 {NAS_DIR}/.apps.json.tmp {NAS_DIR}/{ICON_NAME} && mv {NAS_DIR}/.apps.json.tmp {NAS_DIR}/apps.json")
    for name in pruned:
        _ssh(f"rm -f {NAS_DIR}/ipa/{name}")
        print(f"pruned {name}")
    verify_published(entry)
    print(f"published and verified: {BASE_URL}/apps.json")


def main():
    p = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    pub = sub.add_parser("publish")
    pub.add_argument("--app", default=os.path.join(REPO, "output", "Payload", "Instagram.app"))
    pub.add_argument("--keep", type=int, default=KEEP_VERSIONS, help="versions kept in the source")
    pub.add_argument("--dry-run", action="store_true")
    a = p.parse_args()
    publish(a.app, a.keep, a.dry_run)


if __name__ == "__main__":
    main()
