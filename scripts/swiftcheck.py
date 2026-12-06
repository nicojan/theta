#!/usr/bin/env python3
"""Catch the Instagram breaks that compat.py and hookcheck.py miss when IG rewrites classes in Swift.

compat.py counts a plain class name as present whenever some Swift class shares its trailing name, but
objc_getClass("Foo") returns nil once Foo only exists as _TtC<module>Foo. That is how the 457 Story Ghost
break (IGStoryViewerItemSeenReporter) passed it. compat.py also indexes the app extensions, whose own copies
of IGUser/IGMedia can hide a selector the main app lost. This script checks the MAIN binary only:

  1. MOVED  — a class name Theta uses resolved exactly in OLD and does not in NEW. Shows the Swift
              replacement and whether Source/ already names it.
  2. LOST   — per class Theta names: selectors Theta uses that the class (or its Swift replacement) lost.
  3. GONE   — selectors Theta uses that vanished from the whole main binary.
  4. IVARS  — classes that kept their ObjC name but became Swift (ivars lost the leading underscore), for
              the ones Theta names: `valueForKey:@"_foo"` throws on those; read with ThetaObjectIvar.

Usage (dumps from objcdump.py, main binary only):
  ./scripts/objcdump.py input/Payload_<old>/Instagram.app/Instagram /tmp/old.json
  ./scripts/objcdump.py input/Payload/Instagram.app/Instagram       /tmp/new.json
  python3 -I scripts/swiftcheck.py /tmp/old.json /tmp/new.json
Run from the repo root (it reads Source/). Exit 1 if anything is reported.
"""
import glob
import json
import re
import sys

_MANGLED = re.compile(r"^_TtC(\d+)(.*)$")


def demangle(k):
    """_TtC<n><module><m><class> -> (module, class), or None for a plain ObjC name."""
    m = _MANGLED.match(k)
    if not m:
        return None
    n = int(m.group(1))
    mod, rest = m.group(2)[:n], m.group(2)[n:]
    m2 = re.match(r"^(\d+)(.*)$", rest)
    return (mod, m2.group(2)[: int(m2.group(1))]) if m2 else None


def theta_refs(src="Source"):
    blob = "".join(open(f, errors="ignore").read() for f in glob.glob(src + "/**/*.[mhxS]*", recursive=True))
    classes = set(re.findall(r'"([A-Za-z_][A-Za-z0-9_.]{3,})"', blob))
    sels = (set(re.findall(r"@selector\(([^)]+)\)", blob))
            | set(re.findall(r'NSSelectorFromString\(@"([^"]+)"\)', blob))
            | set(re.findall(r'@"([a-z_][A-Za-z0-9_:]+)"', blob)))
    return blob, classes, sels


def resolve(dump, name):
    """Key of `name` in dump: exact, or by dotted Module.Class."""
    if name in dump:
        return name
    for k in dump:
        d = demangle(k)
        if d and f"{d[0]}.{d[1]}" == name:
            return k
    return None


def swift_successors(dump, plain):
    return [k for k in dump if (d := demangle(k)) and d[1] == plain.split(".")[-1]]


def main():
    old, new = (json.load(open(p)) for p in sys.argv[1:3])
    blob, classes, sels = theta_refs()
    issues = 0

    print("== 1. MOVED: class names that no longer resolve")
    for c in sorted(classes):
        ko, kn = resolve(old, c), resolve(new, c)
        if ko and not kn:
            succ = swift_successors(new, c)
            covered = [s for s in succ if s in blob or "{}.{}".format(*demangle(s)) in blob]
            tag = "covered" if covered else "MISSING"
            issues += not covered
            print(f"  {tag:8} {c} -> {', '.join(succ) or 'no same-named class'}")

    print("== 2. LOST: selectors Theta uses that a named class lost")
    for c in sorted(classes):
        ko = resolve(old, c)
        if not ko:
            continue
        kn = resolve(new, c) or next(iter(swift_successors(new, c)), None)
        used = set(old[ko]["methods"]) & sels
        if not kn:
            print(f"  CLASS GONE {c} (Theta uses {sorted(used)[:6]})")
            issues += 1
            continue
        lost = sorted(used - set(new[kn]["methods"]))
        if lost:
            issues += 1
            print(f"  {c}{' -> ' + kn if kn != c else ''}: {lost}")

    print("== 3. GONE: selectors Theta uses, gone from the whole main binary")
    all_old = set().union(*(set(v["methods"]) for v in old.values()))
    all_new = set().union(*(set(v["methods"]) for v in new.values()))
    for s in sorted(sels & all_old - all_new):
        issues += 1
        print(f"  {s}")

    print("== 4. IVARS: same-name classes Theta uses that became Swift")
    for c in sorted(classes):
        if c not in old or c not in new or c.startswith("_Tt"):
            continue
        ua = [i for i in old[c]["ivars"] if i.startswith("_")]
        ub = [i for i in new[c]["ivars"] if i.startswith("_")]
        if len(ua) >= 2 and len(ub) < len(ua) * 0.3:
            lost = sorted(i for i in ua if f'"{i}"' in blob and i not in new[c]["ivars"])
            print(f"  {c}: Theta-referenced ivars now without underscore: {lost or 'none'}")
            issues += bool(lost)

    print(f"\n{issues} issue(s)")
    return 1 if issues else 0


if __name__ == "__main__":
    sys.exit(main())
