# NOTES-local — Theta build on this machine

Local build notes for this fork. Not upstream documentation — `README.md` is the author's; this file records what it took to build on **macOS 26 / Darwin 25.6 with Xcode 26.6**, where the README's assumptions no longer hold.

Fork: `nicojan/theta` (`origin`) ← `objcmsgSend/theta` (`upstream`). Clone at `~/dev/theta`.

## Status

`./build.sh sideload` works (export `THEOS=/Users/nicojan/theos` first). The phone runs Instagram **457.1.0** with Theta (`003d318`), installed 2026-12-15 directly over USB, see [Instagram 457.1.0](#instagram-45710). Upstream Theta is no longer maintained, so every IG bump is ported here. **Installs are done directly with `./sideload install` over AltStore's bundle ID until further notice** (AltServer failed to sign in with the Apple ID, error -22410, on 2026-12-15; recipe under "Direct install over the AltStore copy" in the 457.1 section). Every build is still published to the private AltStore source below, which needs Tailscale up. `build.sh` wipes `output/` on each run, so anything worth keeping goes to `artifacts/` (gitignored), which currently holds:

| File | What it is |
| --- | --- |
| `Instagram_457.1.0_theta_003d318.ipa` | **current** 457.1 build (sticker crash guard, Follow Confirmation entry-point hooks), extensions stripped, as published and installed 2026-12-15 |
| `Instagram_457.1.0_theta_c322f0d.ipa`, `…_4b357f6.ipa`, `…_fceaab2.ipa` | earlier 457.1 builds, newest first; the AltStore source keeps the last three |
| `Instagram_457.1.0_theta_4c453a1.ipa` | first 457.1 build, installed from the AltStore source 2026-12-06 |
| `Instagram_457_theta.ipa` | the same build with all app extensions kept (as `build.sh` emits it) |
| `Instagram_457_theta_noext.ipa` | an earlier hand-made copy of the published build (same contents, different zip); can be deleted |
| `Instagram_454_theta.ipa` | 454.1 feature build, installed 2026-11-05; the fallback |
| `Instagram_448_theta.ipa` | last 448 feature build, the fallback if 454 misbehaves |

Old payloads for `compat.py`: `input/Payload_454/` (the baseline) and `input/Payload_448/`. `input/Payload/` is 457.1. The 442 and 447 payloads and builds were deleted on 2026-11-05 (see [Disk](#disk)).

Installs go on **in place** again as of `0e22302` (the sinf-manifest fix, see [App extensions](#app-extensions-are-stripped-at-install)), so login and Theta settings survive a rebuild. Settings were reset twice on 2026-09-24 by the uninstalls needed before that fix; Nico re-enabled the story buttons, and other toggles may still be at their defaults (off: no defaults are registered).

Runtime status on 448 / iOS 27.0, confirmed 2026-09-24: login, feed, story overlay (pinned left), manual mark-as-seen, Skip On Seen, and the eye's long-press menu (last on 447). Home-feed reels are starved, and the level-2 control says that is not Theta's feature code, see [Home-feed reels](#home-feed-reels-dead-open-2026-09-06-narrowed-2026-09-14-still-present-on-447-measured-2026-09-15-level-2-control-starved-too-2026-09-24). Earlier fixes (repost freeze, story download and the VP9 → FFmpeg path, photo and video story saves) were confirmed on 442 and iOS 26.6 and have not been re-checked since.

**Unverified on 454.1:** Follow Confirmation on the Swift `IGFollowController` (look for `FollowConfirm: tap`); Keep Deleted Messages (test by having a message unsent); Hide Tabs (no `os_log`, needs eyes); Messages-tab long-press; Hide Create Group (the bottom-buttons class missed at launch, see the 454.1 section); the grid-ad overlay hook. `.claude/HANDOFF.md` carries the next action.

dSYMs are kept in `symbols/` (gitignored), named by dylib UUID. `.theos` is overwritten on every build, so a shipped IPA is undiagnosable without its copy there.

## Porting to a new Instagram version (runbook)

Upstream Theta is unmaintained, so each IG release is ported here. The whole path from a new decrypted IPA to the phone, as done for 457.1 on 2026-12-06:

1. **Unpack and check the IPA.** Unzip into a fresh folder, then confirm `cryptid 0` on the app *and* every `PlugIns/*.appex` (`otool -l <binary> | grep cryptid`), and read `CFBundleShortVersionString` and `MinimumOSVersion`. Compare the `Frameworks/` and `PlugIns/` listings with the current payload.
2. **Rotate payloads.** `input/Payload` → `input/Payload_<oldver>` (the new baseline), new one → `input/Payload` (gitignored; folder renames are fine, but the guard hook blocks `rm -r`, so deletes need Nico to run them with `!`).
3. **Run all three static checks.** Each catches a failure mode the others miss:
   ```sh
   ./scripts/compat.py input/Payload_<old>/Instagram.app input/Payload/Instagram.app
   mkdir -p /tmp/dOld /tmp/dNew
   ./scripts/objcdump.py input/Payload_<old>/Instagram.app/Instagram /tmp/dOld/main.json
   ./scripts/objcdump.py input/Payload/Instagram.app/Instagram /tmp/dNew/main.json
   ./scripts/hookcheck.py Source /tmp/dOld /tmp/dNew
   python3 -I scripts/swiftcheck.py /tmp/dOld/main.json /tmp/dNew/main.json
   ```
   `swiftcheck.py` is the one that caught the 457 Story Ghost break: classes rewritten in Swift (exact name no longer resolves), selectors a class lost, and Swift ivars that dropped their underscore. All three keep listing deliberately retained fallbacks for older versions; compare against the previous version's section below before treating a line as new.
4. **Fix.** Usual patterns: put the mangled Swift name first in a `ThetaFirstClass(@[...])` list and keep the old name; add a hook for a changed selector beside the old one; read Swift stored properties with `ThetaObjectIvar` (KVC cannot see them). For a method that vanished outright, find the new call path in the binary: `__objc_selrefs` tells whether any ObjC call site remains, and `$(xcrun --find llvm-objdump) -d --start-address=… --stop-address=…` disassembles it (the 457 vanish-mode notes show the method).
5. **Build and verify statically.** `./build.sh sideload`, then the [Verification](#verification) checks (the `LC_LOAD_DYLIB` one matters most) and `strings -a output/Payload/Instagram.app/Theta.dylib` for the new class names. Save the dSYM to `symbols/`.
6. **Record and commit.** Add an `## Instagram <ver>` section (breaks table, what is still broken, what to check on device), update [Status](#status), commit the source.
7. **Publish** with `scripts/altstore_source.py` (next section). It refuses while `Source/` is dirty, so step 6 comes first.
8. **On device (Nico, via AltStore).** Install from the source, then check the launch log lines named in the version section, and Theta settings → gear → Hook Activity after a day of use: a hook at zero for a feature that was used is a break no static check can see.

## Publishing to the private AltStore source

Builds reach the phone through an AltStore source served **tailnet-only** from the NAS (set up 2026-12-06): `https://nas.quail-trench.ts.net/theta/apps.json`. Add that URL under Sources in AltStore on the phone. AltServer on the Mac still signs and installs, so the Mac must be on the same Wi-Fi when installing.

```sh
./build.sh sideload
python3 -I scripts/altstore_source.py publish --dry-run   # prints the new apps.json, uploads nothing
python3 -I scripts/altstore_source.py publish             # strips extensions, uploads, verifies over HTTPS
```

- The IPA is the build with `PlugIns/` and `Extensions/` removed, written to `artifacts/Instagram_<igver>_theta_<sha>.ipa`. `<sha>` is the last commit touching `Source/`, `Include/` or `Makefile`, and publishing refuses while those have uncommitted changes, so every published build traces to a commit.
- The source keeps the newest 3 versions (`--keep`); older IPAs are deleted from the NAS. The script checks the served `apps.json` lists the new build first and that the IPA's `Content-Length` matches. The first publish was also checked end to end by downloading the IPA and comparing SHA-256.
- AltStore refuses an install (`AltStore.VerificationError 6`, "requires additional permissions not specified by the source") unless the source's `appPermissions` declares every `NS…UsageDescription` in Info.plist and every signed entitlement. The script copies both from the built app on each publish (17 privacy keys on 457.1, no entitlements, since the ad hoc build signs none), so a new IG permission is picked up automatically. Found on the first install attempt, 2026-12-06.
- Uploads stream over `ssh … 'cat >'`: Synology disables SFTP, so modern `scp` fails with `Connection closed`.
- AltStore spots updates by version. A Theta-only rebuild on the same Instagram version has the same `version`/`buildVersion`, so it may not show as an update; reinstall it from the app's page in the source.
- Host side (folder `/volume1/docker/theta-altstore`, `tailscale serve --set-path /theta`, who can reach it): `infra-meta/DECISIONS.md` § "Theta AltStore source".

## Testing the current IPA

Install with `./sideload install --ipa output/Instagram_patched.ipa` (app extensions are stripped by default unless `--keep-extensions` — see [App extensions](#app-extensions-are-stripped-at-install)). Then start a capture *before* reproducing, because the interesting lines are gone by the time a toast appears:

```sh
./scripts/theta-log.sh --all      # Ctrl-C when done; writes logs/theta-<timestamp>.log
```

Each check below names the log line that decides it. Grep the capture with `grep -a` — the file has binary stretches and plain `grep` will call it binary and print nothing.

| # | Do this | Pass looks like | Fail looks like |
| --- | --- | --- | --- |
| 1 | Download a **video** story | `SaveVideo: source codec=vp09 ffmpeg=1`, then no `AV1Transcoder: dlopen` line at all, then a file in the camera roll | any `AV1Transcoder: dlopen … failed:` line — read the reason, it is now public. **Passed 2026-08-19** |
| 2 | Download a **photo** story | `StoryDownload: media=… mediaType=1 image=1 …` followed by `StorySave: downloading …` and either `StorySave: Photos import success=1` or `StorySave: local-folder save … moved=1` | a `StoryDownload:` line whose branch flags are all 0, or a `StorySave:` failure reason. **Passed 2026-08-19** |
| 3 | Download an H.264 story or reel | `source codec=avc1 ffmpeg=0` and a saved file | regression — this path already worked on 2026-08-18 |
| 4 | Repeat 1–3 a few times | no `Corpse allowed` and no `Terminating app due to uncaught exception` anywhere in the capture | the crash is back; symbolicate against `symbols/<UUID>.dSYM` |
| 5 | Open the first story of a tray, back out, reopen | `StoryOverlay: building overlay — buttons=4` each time | buttons missing on the recycled cell — the `prepareForReuse` hook |
| 6 | Long-press the Messages tab | Theta settings open | nothing happens |
| 7 | Tap the **eye** button on a story | `StorySeen: mark-current item=IGStoryItem via=item-context` then `mark-current ok=1` | `via=(none)` — no route found the current item; `ok=0` — the viewer rejected the mark. **Passed 2026-08-19** |
| 8 | With **Skip On Seen** on, tap the eye | `StorySkip: advanced via …` naming a route, and the story advances | `StorySkip: no advance route — section=…` — the class it names is the one to add a route for. **Passed 2026-08-19**, and re-confirmed with a capture on 447 on 2026-09-15: the route is `overlay _nextStoryButtonTapped`, five clean fires |
| 9 | Long-press the **eye** button | `StorySeen: long-press fired, presenting menu`, then the menu appears | no line at all = the gesture never fired; line but no menu = the alert failed to present |

If a save reports **"Saved to local folder"** rather than the camera roll, that is not a bug: **Settings → Save Method** is set to `Folder`. Those files land in `AudioNotes` inside Instagram's own Documents container, reachable only from the pink **folder icon in the top bar of Theta's settings** — not from the Files app. Switch Save Method to `Camera Roll` for camera-roll saves.

## Environment

| Component | Value |
|---|---|
| macOS | Darwin 25.6.0 |
| Xcode | 26.6 (build 17F113) |
| Toolchain clang | Apple clang 21.0.0 |
| Theos | `~/theos` — `export THEOS=/Users/nicojan/theos` |
| SDK | `$THEOS/sdks/iPhoneOS14.5.sdk` (from `sdks/iPhoneOS14.5.sdk.tar.xz` in this repo) |
| Python | 3.14.7 |

`THEOS` is not set in the shell profile. Export it per-session, or the build fails immediately.

## Setup performed

```sh
git clone --recursive https://github.com/theos/theos.git ~/theos
export THEOS=/Users/nicojan/theos
mkdir -p "$THEOS/sdks"
tar -xJf sdks/iPhoneOS14.5.sdk.tar.xz -C "$THEOS/sdks"
```

Then the two deviations below, then `cc -O2 -o tools/insert_dylib tools/insert_dylib.c` (build.sh does this itself; it compiles clean).

`dpkg-deb` is **not** installed and is not needed — Theos falls back to its bundled `dm.pl`, which builds the `.deb` fine.

`third_party/CydiaSubstrate.framework` is already tracked in this repo with a working arm64 binary. `scripts/extract-substrate-from-deb.py` does **not** need to be run; it downloads `mobilesubstrate_0.9.6301` from apt.saurik.com and writes byte-identical content. The build's Substrate search finds the committed copy on its own.

## Deviations from README

Both were required to compile at all. Both are untested by the author, and both are the first place to look if the tweak misbehaves at runtime.

### 1. Toolchain is not Xcode 14

`Makefile:9` hard-codes `PREFIX = $(THEOS)/toolchain/Xcode14.xctoolchain/usr/bin/`. Xcode 14 cannot be installed on Darwin 25. Symlinked the current toolchain into that path:

```sh
ln -sfn /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain \
        "$THEOS/toolchain/Xcode14.xctoolchain"
```

So the build runs on **Apple clang 21**, not the Xcode 14 clang the author tested against.

### 2. libc++ headers grafted into the 14.5 SDK

With clang 21, the build failed at `simd/math.h:1403: 'cmath' file not found`. The patched 14.5 SDK ships no C++ headers; Xcode 14's clang tolerated that, clang 21 does not. Copied them in from the current iOS SDK:

```sh
cp -R /Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.5.sdk/usr/include/c++ \
      "$THEOS/sdks/iPhoneOS14.5.sdk/usr/include/c++"
```

Modern libc++ headers against a 14.5 SDK. Only reached via AVFoundation's `simd` module, so the blast radius looks small — but it is a graft, not a fix.

Note this lives in `$THEOS/sdks/`, outside the repo. **Re-unpacking the SDK tarball wipes it** and the build breaks again with the same `cmath` error.

## Build procedure

```sh
export THEOS=/Users/nicojan/theos
# decrypted IPA unpacked so the binary is at input/Payload/Instagram.app/Instagram
./build.sh sideload      # → output/Instagram_patched.ipa
```

The decrypted IPA is supplied by the operator; obtaining one is out of scope for these notes. Verify before building — the app must be genuinely decrypted or the injected tweak will not load:

```sh
otool -l input/Payload/Instagram.app/Instagram | grep -A4 LC_ENCRYPTION_INFO   # cryptid must be 0
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' input/Payload/Instagram.app/Info.plist
```

Source used: `com.burbn.instagram` 441.0.0, arm64, `cryptid 0` — matches the README's tested version.

Install the output with `./sideload` (re-signs with the local Apple Development certificate — see [scripts/sideload/README.md](scripts/sideload/README.md)), or TrollStore directly.

## Packaging for install

`build.sh sideload` produces `output/Instagram_patched.ipa` with all 7 app extensions. `./sideload` strips them during install, so the separate `_noplugins.ipa` copy this file used to describe is obsolete — do not rebuild it (see [App extensions](#app-extensions-are-stripped-at-install)).

Copy the dSYM out on every build you intend to install, or a crash report from that IPA cannot be symbolicated. `.theos` is overwritten by the next build:

```sh
U=$(dwarfdump --uuid output/Payload/Instagram.app/Theta.dylib | awk '{print $2}')
mkdir -p "symbols/$U.dSYM" && cp -R .theos/obj/arm64/Theta.dylib.dSYM/ "symbols/$U.dSYM/"
```

## Verification

A clean exit from `build.sh` is not evidence the injection landed. Checks that were actually run against `output/Payload/Instagram.app`:

```sh
otool -l Instagram | grep -A2 'Theta.dylib'          # → @executable_path/Theta.dylib load command
otool -D Theta.dylib                                  # → @executable_path/Theta.dylib
otool -L Theta.dylib | grep -i substrate              # → @executable_path/CydiaSubstrate.framework/... (weak)
otool -D CydiaSubstrate.framework/CydiaSubstrate      # → @executable_path/... , arm64 present
codesign -dv Instagram                                # → adhoc (original signature stripped)
ls -d ffmpeg.framework ThetaResources.bundle          # → both embedded
```

All passed. The `LC_LOAD_DYLIB` check is the one that matters — everything else can look right while the dylib is never loaded.

## Instagram 457.1.0

Ported on 2026-12-06 from `com.burbn.instagram_v457.1_und3fined.ipa` (`cryptid 0` on the app and every extension, MinimumOSVersion 16.3, same frameworks and extensions as 454). Built and checked statically (`LC_LOAD_DYLIB`, Substrate paths, ad hoc signature, `hookcheck.py`). **Installed 2026-12-06 through the AltStore source** (AltServer signing on the paid team); the install succeeded on the second attempt, after the source began declaring app permissions. The runtime checks below are still pending. dSYM `04314102-C13A-361D-9DEA-838DC3E9B42B`.

**`compat.py` under-reports Swift moves.** 457 rewrote about 194 ObjC classes in Swift. `compat.py` counts a plain name as present whenever *some* Swift class has the same trailing name (its `alias` map), but `objc_getClass("IGStoryViewerItemSeenReporter")` returns nil once the class only exists as `_TtC29…`. So it reported 5 breaks (3 of them false, see below) and missed the Story Ghost gate entirely. It also indexes the app extensions, which carry their own copies of `IGUser`/`IGMedia`. This port used extra checks in `/tmp` scratch scripts: an exact-name class check, a per-class check of every class literal in `Source/` against the selectors Theta uses, both against the main binary only, and an ivar-underscore check for classes that kept their ObjC name but became Swift (ivars lose the leading `_`, so `valueForKey:@"_foo"` throws). Folding those into `compat.py`/`hookcheck.py` is still to do.

| Broke in 457.1 | Theta feature | Fix |
| --- | --- | --- |
| `IGStoryViewerItemSeenReporter` became Swift `_TtC29IGStoryViewerItemSeenReporter29IGStoryViewerItemSeenReporter` | **Story Ghost seen gate** (receipts would leak) | Hook the Swift name first; same selector `reportSeenItem:sectionController:`. The section controller's ivar is `itemSeenReporter`, already handled. |
| `IGStoryFullscreenSectionController` became Swift `_TtC34IGStoryFullscreenSectionController34…` | Disable Auto Advance; `StorySeenLocalOnly` section hooks | Swift name first. Section-controller discovery is by `respondsToSelector:` and still works. |
| Story reply selector lost `replyBarGroupRecipients:` (6 args now) | Story Seen On Reply | 6-arg hook added beside the 7-arg one; logs if neither matches. |
| `IGDirectThreadViewComposerViewControllerDelegateController` became Swift; `messageListDataSource` has no getter | Seen On Send (composer path) | Class check by Swift name; ivar read with the new `ThetaObjectIvar` helper (`THGlobalsAndHooking.m`). |
| `IGDirectThreadViewListAdapterDataSource` became Swift; `thread` → `thread_DEPRECATED` | DM Mark As Seen gate, auto-mark list | Swift name added to the gate list (the class-scan fallback would also have found it); `thread_DEPRECATED` read in `theta_getThreadFromObject`. |
| `IGDirectDisappearingModeSwipeHandler -handleBottomSwipeableScrollUpdate` gone | **Disappearing DM Confirmation — still broken** | Not ported. The handler is now a Swift class whose ObjC init takes two C function pointers (`^?`): `setDisappearingModeActive` at `0x10250978c` takes ≥12 arguments (8 in registers, 4 on the stack, one a `BOOL`), passed from the only call site at `0x107f31388`. Deferring it behind an alert would mean holding Swift-owned arguments unretained. A port needs the gesture-level hook on `IGDirectThreadViewBottomSwipeFeatureController` and a device to test it on. |

Already dead before 457 (the main binary never had these; only the extensions did, which is why `compat.py` called them 457 breaks): `IGUser -followsCurrentUser` (Follow Status Indicator always reads "doesn't follow"), `-itemMediaType` on `IGMedia`/`IGPostItem` (`SavePosts.m` falls through to its other branches), and `isShoppableOrganicMedia:` (`HideAds.m:22`).

To verify after the first launch: `StoryGhost: seen gate didMark=0 reporter=1`, then passive viewing logs `reportSeenItem blocked`. The reporter call site goes through `objc_msgSend` (one selref in 457), but if Swift ever calls the now-Swift reporter directly the hook would install and never fire. Hook Activity is the check for that. **Confirmed on device 2026-12-15** (`logs/theta-20261215-125946.log`): launch line `reporter=1`, then 8 stories watched gave 8 `reportSeenItem blocked item=IGMedia`.

**Fixed and confirmed on device 2026-12-14** (installed directly with `./sideload install` over the AltStore copy, see below; login kept):

- **DM eye mark-as-read** (`fceaab2`). The manual mark reached `markLastMessageAsSeen` and Theta's gate bypass ran, but it returned IG's own `shouldUpdateLastSeenMessage`, which on 457 answers NO (`orig=0` on every call), so nothing was marked behind a "Marked as seen!" toast. Inside the 1.5 s manual window the gate now returns YES (`DMSeen: gate forced YES (manual mark)`). The other person saw it as seen.
- **Reel download** (`4b357f6`). The reel UFI's `delegate` is now the Swift `IGSundialViewerControlsOverlay.IGSundialViewerControlsOverlayMetalLayerView`, whose `media` is a Swift stored property KVC cannot see. The lookup found nothing, so the menu fell back to a bare "Download" whose handler returned silently. `theta_mediaFromHolder` now reads the raw ivar too (route logged as `ReelDL: media via delegate`), and a miss toasts "Couldn't download". The `_mediaViewModel` hop on `IGSundialViewerControlsOverlayController` added at the same time was a wrong guess and is unused fallback. Confirmed: 8 qualities listed, an AV1 pick saved through FFmpeg. The button turning into a black box while its menu is open is iOS 27's menu morph, not a bug.

**DM sticker crash (fixed 2026-12-15, confirmed on device the same day:** installed directly, the sticker thread opens, the sticker renders, and the log names the dropped class `IGDirectAnimatedMediaMessageViewModel`**).** Opening any DM thread that already holds a sticker crashed every time, with Keep Deleted Messages on or off. The `.ips` (pulled over Wi-Fi with `idevicecrashreport -n -k -f Instagram`) showed an `EXC_BREAKPOINT` in Swift `_assertionFailure` with no Theta frame; the assertion string built inline at `0x1077841a8` decodes to `IGListDiffable`, and the `--all` capture (`logs/theta-20261215-123714.log`) carried `Fatal error: NSArray element failed to match the Swift Array Element type`. Path: `-[… _loadPreviousMessagesIfSpinnerIsVisible]` → `[listAdapter visibleObjects]` → `+[_TtC39IGDirectThreadViewListAdapterDataSource… containsLoadingSpinnerFromObjects:]` (the class's only class method, IMP `0x1080539bc`), which bridges the array to `[IGListDiffable]` and traps on the sticker model, which does not formally conform. No Theta hook touches the DM list, so this looks like stock 457.1 behaviour. `StickerCrashGuard.m` hooks that class method and drops non-conforming objects before calling the original, logging each dropped class once as `StickerGuard: dropped non-IGListDiffable <Class>`. To verify: open the sticker thread, it stays open, and that log line names the class. dSYM `04A80602-B29D-3848-8BBC-517899049D79`.

**Follow Confirmation never prompted on 457.1 (fixed 2026-12-15, confirmed on device the same day:** profile header and feed/reel taps each logged one `FollowConfirm: tap user=IGUser status=2`, the alert appeared, "No" left them unfollowed and "Yes" followed**).** Toggle on, taps on the profile header and a feed/reel Follow button: no `FollowConfirm: tap` line at all. The Swift `IGFollowController`'s ObjC entry points `didPressFollowButtonWith:` (`v24@0:8@16`, IMP `0x108e0dbb8`) and `didPressFollowButtonFromControlEvent` (`v16@0:8`, IMP `0x1087f15e4`) both call the native Swift toggle directly, so the old hook on `-tryToggleFriendship` installed and never ran. Both entry points are now gated too, with a pass-through flag so a tap prompts once even if an inner call does reach `tryToggleFriendship` through `objc_msgSend`. To verify: tap Follow on someone you do not follow, the alert appears and `FollowConfirm: tap … status=2` is logged; "No" leaves them unfollowed. dSYM `1B3FB244-56F6-303D-9D8D-DC33CE4EF170`.

**Direct install over the AltStore copy.** AltStore installs the app as `com.burbn.instagram.3CY4DX3K45`. `./sideload install` with the wildcard `3CY4DX3K45.*` profile keeps the IPA's own `com.burbn.instagram`, which would add a second app without the login. So set `CFBundleIdentifier` to `com.burbn.instagram.3CY4DX3K45` in a copy of the published IPA first, and pass `--identity 0E6A0166…` and `--profile ~/Library/Developer/Xcode/UserData/Provisioning Profiles/a14d7841-….mobileprovision` (the defaults in `~/.config/theta-sideload/config.toml` are stale). Never `--uninstall-conflicting`, which wipes the login. The keychain group stays `3CY4DX3K45.com.burbn.instagram.3CY4DX3K45`, so login survives.

## Instagram 454.1.0

Moved to **454.1.0** on 2026-11-05 (`com.burbn.instagram-454.1-Decrypted.ipa`, `cryptid 0`). 448 payload kept at `input/Payload_448/`.

`./scripts/compat.py` 448 → 454.1 (50,443 → 55,445 classes; 393 OK on both) finds five breaks, and `scripts/hookcheck.py` — a per-class check of every resolvable `NullHookMessage*` call (130 pairs) — finds the same five and no more. Run both on every bump; `hookcheck.py` keeps listing fallbacks kept for older versions (the LS keychain hooks, the 447 DM-cell selector) as BROKE, which is expected. The per-class check matters: `compat.py` only asks whether a name exists *anywhere*, which is how `_didPressFollowButton` slipped through on 447.

| Gone in 454.1 | Theta feature | Fix |
| --- | --- | --- |
| `IGStoryViewerViewController fullscreenSectionController:didMarkItemAsSeen:` | Story Ghost gate, eye mark, Skip On Seen | 454 reports seen items through an injected `IGStoryViewerItemSeenReporter -reportSeenItem:sectionController:` (item first), held in the section controller's `_itemSeenReporter` / Swift `itemSeenReporter` ivar. `hook_storyGhost3` gates it with the same `shouldBeSeen` logic, and `thetaStoryMarkItemAsSeen` calls it when the old delegate is absent. The old hook stays for ≤448. |
| `LSKeychainItemController` (3 inits) | sideload keychain shim, second layer | Same remap on the new `FBAppAttestationPendingKeychainController initWithServiceID:accessGroup:(userID:)`. The C-level `SecItem*` rewrite is the primary layer and was untouched; login survived the in-place upgrade. |
| `_TtC12IGShareSheet45IGShareSheetCreateOrSendToGroupFacepileButton` | Hide Create Group | The share-sheet classes moved to module `IGDirectShareSheetUI`; new mangled names added first. The bottom-buttons class still logged `miss: Class is nil for secondaryButtonTappedWithButton:` at launch despite matching the dump; the dotted name added as a fallback missed too (second launch, 21:40:08). Still open; the facepile hook, which removes the visible button, did resolve. |

**Not caught by any static check: `-[IGStoryFullscreenCell mediaView]` is no longer called.** The method exists with an identical class surface, but nothing sends it on the first story, so the overlay never built and the button row was simply absent. The overlay is now also built from a `layoutSubviews` hook, deferred one main-queue turn and coalesced per cell (`StoryOverlay: layoutSubviews hook fired`). `mediaView` does still fire on some later cells, so both triggers stay.

Also fixed in this pass, all dead since 447 or earlier: Follow Confirmation now hooks Swift `IGFollowing.IGFollowController -tryToggleFriendship` (every tap path funnels into it) and reads `_user` off the ivar; the grid-ad overlay hook matches the 10-argument `configureWithAdItem:…showAdControlsButton:`. And the DM manual mark-as-read: `markLastMessageAsSeen` makes IG ask `shouldUpdateLastSeenMessage`, which Theta's own Mark As Seen hook answers NO, so the eye was vetoed by Theta while the toast still said "Marked as seen!" (diagnosed 2026-10-01). A 1.5 s bypass window opened by every manual-mark path now lets the gate through and logs `DMSeen: gate passed (manual mark)`.

**Story buttons are 44×44 pt hit targets** (was 30×30). The row sits in IG's tap-left-for-previous strip, so near misses went back a story. Icon centres are unchanged (x=23, 50 pt pitch); only the frame grew, so `geometry ok` now reports `btnX=1`.

Verified on device 2026-11-05 (`logs/theta-20261105-214047.log.zst`, driven through iPhone Mirroring): launch and login kept, `seen gate didMark=0 reporter=1`, passive viewing logs `reportSeenItem blocked`, a tap ~19 pt right of the eye's centre (outside the old box) landed on the eye and did not go back, mark-all gave `marked via reporter … marked=2 of 2` with `reportSeenItem passed (manual mark)` and the toast, then `StorySkip: advanced via overlay _nextStoryButtonTapped`. A home-feed reel appeared to play in the feed on first launch; not measured.

### Hook Activity: which hooks have ever fired (added 2026-11-05)

Static checks cannot see a hook that installs and then never runs (the 454 `-mediaView` case). Every hook installed through `ThetaInstallMessageHook` now goes in via a counting trampoline (`Source/Runtime/THHookCounterTramp.S`: 1024 fixed 8-byte entries; each bumps an atomic counter and branches to the real hook, touching only x9/x10/x16/x17, so any signature passes through). Counts accumulate across launches in `Theta_HookActivity_Totals` (flushed on background and terminate) and show under **Theta settings → gear → Hook Activity**, never-fired first, with Copy and Reset. Each flush logs `[Theta] HookActivity: N hooks installed this launch, M never fired yet`. First run on 454.1: 127 hooks counted, 0 overflow.

Reading it: a hook at zero after its feature has been used is the bug list. Many will sit at zero for good reasons (toggle off, a surface not visited, a sideload-only fallback class like `FBSDKKeychainStore` that 454 never uses). The totals can also be read without the UI: `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.burbn.instagram --source Library/Preferences/com.burbn.instagram.plist` works on a build signed with our team. That plist holds account data, so pull out the Theta keys and delete the copy.

### Driving the phone from the Mac

iPhone Mirroring works for unattended tests, with the phone **locked** and still on USB: `idevicesyslog` keeps streaming while locked, and `./sideload install` plus `xcrun devicectl device process launch --terminate-existing` both work locked. `screencapture -R` on the Mirroring window's frame (from System Events) gives the screen; `cliclick` taps. Caveats: the first click after activating can be swallowed; long-press is unreliable (a 20 ms click arrived as a long press on the story eye, while 0.9 s and 2.2 s holds on the Messages tab arrived as a tap or nothing); and an in-place reinstall stalls the running capture without killing it, so restart `theta-log.sh` after every install. In the Mirroring window 1 pt ≈ 0.77 px on this iPhone 17 Pro Max.

## Instagram 448.0.0

Moved to **448.0.0** on 2026-09-24 (`com.burbn.instagram_448.0.0_und3fined.ipa`, `cryptid 0`). The 447 payload and the last 447 feature build (`Instagram_447_theta_left.ipa`) were kept until the 2026-11-05 prune.

`./scripts/compat.py` 447 → 448 (50,014 → 50,443 classes; 397 identifiers OK on both) finds one break: `IGDirectMessageCell configureWithViewModel:ringViewSpecFactory:launcherSet:` became `…:mobileConfig:` (same class, same arity; the Keep Deleted Messages hook only passes the argument through). `KeepDeletedMessages.m` now hooks whichever the running version has, so `compat.py` keeps listing the old name as "broke" — that is the 447 fallback, not a regression.

First launch on device (`logs/theta-20260924-201735.log.zst`): logged in and the feed loaded, in-place install kept login and settings. The hook-miss report lists only `_didPressFollowButton`, already dead on 447. Story overlay builds on the left (`btnX=8`), and 19 eye taps gave 19 `mark-current ok=1` and 19 `StorySkip: advanced via overlay _nextStoryButtonTapped`. **Not proven by the log:** that the DM-cell hook installed and works. `NullHookMessageIfPresent` misses are silent and `KeepDeletedMessages.m` logs nothing, so the only evidence is that 448 has the selector and DMs opened without a crash. Test it by having a message unsent.

## Instagram 447.0.0

Moved to **447.0.0** on 2026-09-14 (`com.burbn.instagram_447.0.0_und3fined.ipa`, `cryptid 0`). The 442 payload and `artifacts/Instagram_442_control2.ipa` were kept (until the 2026-11-05 prune) because the existing reel baseline (`logs/theta-20260914-155107.log.zst`) is a 442 capture and nothing from 447 is comparable to it.

`./scripts/compat.py` over 442 → 447 (45,428 → 50,014 classes; 384 of Theta's identifiers OK on both) finds exactly two that 442 had and 447 does not:

| Symbol | Used at | Impact |
| --- | --- | --- |
| `configureWithAdItem:overlayViewStyle:ctaEnabled:delegate:surfaceType:analyticsModule:labelAlignment:` | `Source/Hooks/Behavior/HideAds.m:231` | One of several ad-overlay hooks, installed with `NullHookMessageIfPresent`, so it degrades silently rather than logging a miss. Explore-grid ad overlays only — **not** the home feed, and not the video path. |
| `_viewControllers` (ivar) | `Source/Hooks/UI/HideTabs.m:131` | KVC read with three declared alternates on line 144 (`viewControllers`, `_tabViewControllers`, `tabViewControllers`). Verify Hide Tabs still hides a tab before assuming the fallback covers it. |

Neither touches feed video, so neither can explain the reel bug, and neither affects a `--control=2` build, which installs no hooks at all.

## Instagram 442.0.0

Built against **442.0.0** on 2026-08-15 (`com.burbn.instagram-442.0.0-Decrypted.ipa`). **No source changes were needed.**

The ObjC surface Theta touches was diffed 441 → 442 by parsing `__objc_classlist` in every Mach-O in both bundles (main binary + 8 appex + frameworks; ~45,000 classes, ~217,000 ivars, ~312,000 methods each) and resolving Theta's plain class names against Swift-mangled ObjC names (`_TtC<n><module><n><class>`). Of the 362 classes / selectors / ivars Theta references and that exist in 441, exactly one is gone in 442:

| Symbol | Used at | Impact |
| --- | --- | --- |
| `IGSundialViewerNavigationBarOld` | `Source/Hooks/UI/HideCreateButton.m:93` | None. It is the *second* entry in a `ThetaFirstClass` fallback list; the primary `_TtC33IGSundialViewerNavigationBarSwift28IGSundialViewerNavigationBar` is present in both versions. Instagram simply deleted the legacy class. The dead fallback can be removed whenever. |

Two caveats on the method. Selector and ivar presence was checked **globally** (does this name exist on any class), not per-class, so a member that *moved* between classes would not be flagged. And a class resolving does not prove its internals are unchanged — layout and behaviour can drift without renaming. So this rules out the loud failure mode (hooks silently no-op because a name vanished); it does not substitute for running the thing.

Also worth recording: `_repostView`, `_lazyRepostCountButton`, `IGMedia`, `IGVideo`, `IGBadgeButton` and ~150 other identifiers Theta references **do not exist in 441 either**. Those code paths are already dead and have nothing to do with 442.

To repeat this for the next version bump:

```sh
./scripts/compat.py <old-Instagram.app> <new-Instagram.app>
# e.g. ./scripts/compat.py /tmp/ig442/Payload/Instagram.app input/Payload/Instagram.app
```

It scrapes the identifiers out of `Source/` and `Include/` itself, so it needs no arguments beyond the two bundles, and exits non-zero if anything broke. `scripts/objcdump.py` is the underlying Mach-O parser — it decodes `DYLD_CHAINED_PTR_64` rebases, which is why a naive pointer read returns zero classes on these binaries.

Note that `strings(1)` is **not** a substitute: on this binary its `-a` and whole-file modes disagree with each other, and both miss Swift class names entirely. That route reports `IGSundialViewerVerticalUFI` as a plain class when it is really `_TtC26IGSundialViewerVerticalUFI26IGSundialViewerVerticalUFI`.

## Repost freeze: infinite layout loop in ToastDismiss

Tapping repost froze the entire UI while the reel kept playing. Root cause is `Source/Hooks/Behavior/ToastDismiss.m`, and it is **not** version-specific — 441 is affected identically.

`hook_toastView_layoutSubviews` hooks `IGActionableConfirmationToastView` (present in both 441 and 442) — that class is the *"Reposted · Undo"* confirmation toast. Inside `layoutSubviews` it set `v.transform` from a position measured with `convertPoint:toView:`. That measurement already includes the transform applied on the previous pass, so the value never converges; it oscillates between `50 − T` and `0`, and every assignment dirties layout again:

| Pass | measured top | translation applied |
| --- | --- | --- |
| 1 | `T` | `50 − T` |
| 2 | `50` | `0` |
| 3 | `T` | `50 − T` |

The fix backs the applied offset out of the measurement so the target is stable, and skips the assignment when it moves less than 0.5pt.

Two aggravating factors worth remembering. The hook has **no `ENABLED()` gate**, so it ran for every user on every actionable toast — any confirm-with-Undo action could trigger it, not just repost. And the symptom is easy to misread: the main thread is *spinning*, not blocked, but the loop logs nothing, so syslog goes completely silent and looks like a deadlock.

### How it was found

The device log pinned the onset to 14:27:22.53 (last line, then nothing but `AudioQueueGetCurrentTime` at a metronomic ~82 lines/sec) but could not explain it. What actually cracked it was `crashes_and_spins/Instagram.cpu_resource-*.ips` inside a sysdiagnose — a CPU-limit report carrying microstackshot backtraces, with `Footprint: 9680 KB -> 1969.61 MB`. That memory growth is why the process disappeared mid-investigation: it was jetsammed, not force-quit.

The stack contained an unnamed image whose UUID matched `Theta.dylib` exactly. Symbolicating against the build's own dSYM named the frame:

```sh
# UUID must match between the report, the shipped dylib, and the dSYM
dwarfdump --uuid output/Payload/Instagram.app/Theta.dylib
xcrun atos -o .theos/obj/arm64/Theta.dylib.dSYM/Contents/Resources/DWARF/Theta.dylib \
           -arch arm64 -l <load-address> <frame-address>
# -> hook_toastView_layoutSubviews (ToastDismiss.m)
```

`.theos/obj/arm64/Theta.dylib.dSYM` is generated on every build and the shipped dylib is stripped, so **symbolication only works against the dSYM from the same build**. Keep it if an IPA is handed to someone else to test.

## Related: download button was mispositioned on 442

Separate defect, found while investigating, **fixed but not yet verified on device**. Theta's download button is added with `addSubview:` (so it is topmost and wins hit-testing) and was constrained a fixed distance above the like button. On 442 the slot directly above like is the repost control, so the button overlapped it and, with `showsMenuAsPrimaryAction = YES`, swallowed taps meant for repost.

Anchoring to a different hard-coded neighbour would break again on the next IG release, so `theta_repositionDownloadButtonClearOfSiblings` now detects an actual frame collision after layout and lifts the button clear. It settles in one step (clearing the collision ends the intersection) and carries the same epsilon guard as the toast fix, for the same reason.

## Story overlay buttons vanished on 442

Every Theta control in the story viewer — download, seen, local-seen, mentions — was missing, and every story feature behind them (mark-as-seen, download-all, mentions) was silently dead. **Fixed and confirmed on device** (dylib `FC670962`).

`StoryGhost.m` reached the story's view model positionally: `cell.containerView.delegate` was assumed to *be* the `IGStoryFullscreenSectionController`, and everything hung off that — `viewModel` → `owner` → the buttons, plus `currentStoryItem` for the actions. On 442 that delegate is `IGStoryGestureNuxDismissHandler`, a Swift class with no properties at all, so `setupButtons` returned before reading a single toggle. Both buttons disappearing at once was the tell: they are gated on separate settings, so a shared bail-out was the only explanation.

The fix stops trusting position. `thetaStoryValidatedSectionController` accepts a candidate only if it answers `viewModel` or `currentStoryItem`; `thetaStoryViewModelFromCell` and `thetaStoryCurrentItemFromCell` try 442's `IGStoryItemContext` on the cell first (it carries `storyItem`, `viewModel` and `sectionContext` directly), then the validated section controller, then the viewer's `currentViewModel`. The old delegate paths stay ahead of the new one so older IG builds resolve unchanged, and the four hand-rolled copies of the walk now share these resolvers.

Diagnostics stayed in: `[Theta] StoryOverlay: …` logs one line per reason per 5s, including `building overlay — buttons=N save=… ghost=…` on success. Use `%{public}s` for anything you need to read back — os_log redacts `%@` as `<private>`, which cost a build round-trip here.

## Story video download: VP9 source, three separate faults

Downloading a video story ended in "Could not prepare video for saving", and then killed the app. It was three independent bugs stacked, found over four device captures on 2026-08-17/18. Two are fixed and confirmed; the third is fixed but unverified.

### 1. The source is VP9, not AV1 (fixed, confirmed)

`[Theta] SaveVideo: source codec=vp09` — Instagram serves story video as VP9. `SavePosts.m` had a pre-check that diverted AV1 to FFmpeg before the AVFoundation merge, but it tested only `'av01'`, so VP9 went down the merge path. No `AVAssetExportSession` preset can write VP9, which is why the export and then all nine presets failed with `AVFoundationErrorDomain -11838` (`NSOSStatusErrorDomain -16976` underneath) in well under a millisecond each. Failing that fast and that uniformly was the tell: AVFoundation was refusing the source, not disagreeing about a preset.

`ThetaCodecRequiresFFmpegTranscode()` in `ThetaDashManifest.m` now answers for `av01`, `vp08` and `vp09`, and the three codec-detection sites (`SavePosts.m` ×2, `MediaSelectionViewController.m`) all route through it. The FourCC is logged at detection — it used to be computed and thrown away, which is why this went unseen for so long.

### 2. The crash was `setOutputFileType:`, not the completion handler (fixed, confirmed)

The app died ~70 ms after the last preset failed. The exception, caught in an unfiltered capture 1.5 ms before the corpse:

```
*** Terminating app due to uncaught exception 'NSInvalidArgumentException',
    reason: '*** -[AVAssetExportSession setOutputFileType:] Invalid output file type'
```

`exportPresetsCompatibleWithAsset:` returns presets compatible with the *asset*, and some of those cannot write MP4 at all (`AVAssetExportPresetAppleM4A` is audio-only). `-setOutputFileType:` **raises** for those rather than failing softly, so the tenth preset in the list terminated the app. `ThetaExportSessionSupportsMPEG4()` now asks `determineCompatibleFileTypesWithCompletionHandler:` (falling back to `supportedFileTypes`) and skips any preset that cannot write MP4.

Confirmed on device: six download attempts across two builds, 16 presets skipped per attempt, no corpse. Note that the earlier theory — that the crash came from nesting the recovery inside the `AVAssetExportSession` completion handler — was **wrong**. The crash was one frame earlier, inside `ThetaExportPhotosCompatibleMP4`. The move to a background queue is still in the tree and still worth having, but it fixed nothing on its own.

### 3. ffmpeg bound to Instagram's libavutil (fixed, confirmed 2026-08-19)

With VP9 correctly routed to FFmpeg, the transcode still failed instantly:

```
[Theta] AV1Transcoder: dlopen libavcodec failed: dlopen(…/ffmpeg.framework/libavcodec.framework/libavcodec, 0x0009):
    Symbol not found: _av_image_copy_plane
```

Instagram ships **its own** `libavutil.framework` and `libavcodec.framework` under `Instagram.app/Frameworks`, with the *same* `@rpath` install names as the ffmpeg build Theta embeds at the bundle root. Our `libavcodec` asked dyld for `@rpath/libavutil.framework/libavutil` and got Instagram's copy, which does not export `av_image_copy_plane`:

```sh
nm -gU output/Payload/Instagram.app/Frameworks/libavutil.framework/libavutil | grep -c av_image_copy_plane   # 0
nm -gU output/Payload/Instagram.app/ffmpeg.framework/libavutil.framework/libavutil | grep -c av_image_copy_plane   # 2
```

Load order could not fix a name collision, so `build.sh` now rewrites our copy after embedding it: `rewrite_ffmpeg_install_names` sets each library's id and each inter-library dependency to `@loader_path/../<lib>.framework/<lib>`, which resolves relative to the library's own directory inside `ffmpeg.framework` and cannot reach Instagram's. The build fails loudly if any `@rpath` ffmpeg reference survives. Verify on a fresh build with:

```sh
otool -L output/Payload/Instagram.app/ffmpeg.framework/libavcodec.framework/libavcodec | grep -E 'loader_path|@rpath'
```

Two smaller faults were fixed alongside it. `AV1Transcoder` never loaded **libswresample**, which `libavcodec` links against and which Instagram's `Frameworks` dir does not contain — it is now in the load chain, right after libavutil. And every loader error called `dlerror()` twice, once for the log and once for the `NSError`; the second call returns `NULL`, so the error text was always `(null)`. All five loads now go through one helper that reads it once and logs `%{public}s`.

### Resolved: photo stories were saving all along (2026-08-19)

A photo story logged `StoryOverlay: tap reached download` and then nothing, which read as a dead button. It was in fact saving correctly — into `Documents/AudioNotes`, because **Save Method** was set to `Folder`. Two things hid it. The local-folder branch of `thetaStorySaveURL` logged nothing whatsoever, and its only confirmation toast sits behind `Show Banners`, which was off; `showCompletionToast` in `SavePosts.m` is *not* gated, which is why video saves showed a toast and photo saves did not. That branch now logs the branch taken, the filename and the move result.

It also had a real latent bug: the move error was passed as `nil`, so a *failed* move still showed the success toast. Fixed.

Diagnostic lesson worth keeping: an unlogged success and a silent failure are indistinguishable from the outside, and here the log's *silence* was the whole clue — `StorySave: downloading` followed 75 ms later by a `Save Method_SegmentIndex` read proved the completion handler ran to the branch, without a single line from the branch itself.

Sideloaded-app crash reports are **not** reachable via `idevicecrashreport`; corpse reports land in the osanalytics `DiagnosticReports` directory. Get them from the device: Settings → Privacy & Security → Analytics & Improvements → Analytics Data. In the end none were needed here — an unfiltered `theta-log.sh --all` capture carried the `Terminating app due to uncaught exception` line with the full reason, which was faster than chasing the `.ips`.

## Story seen state: mark and skip on 442

Two separate faults behind one symptom — the eye button "did nothing". Both were found by capturing a tap, not by reading code: every Theta overlay button logs `StoryOverlay: tap reached <name>` unconditionally, so `tap reached seen` with nothing after it localised the bug to the handler immediately.

### 1. Manual mark resolved the story item through a dead delegate path (fixed, confirmed)

`seenButtonPressedCurrent` reached the current story item via `thetaStorySectionControllerFromCell` → `currentStoryItem`, then bailed if the section controller was nil. On 442 `containerView.delegate` is an `IGStoryGestureNuxDismissHandler`, which answers neither `viewModel` nor `currentStoryItem`, so that resolution returned nil and the function returned without logging a word. The download button had already been fixed for this by routing through `currentStoryItemContext`; the seen buttons never got the same treatment.

The mark now goes through `thetaStoryCurrentItemFromCell` first — the item-context route already proven on 442 — falling back to section, then viewer, and logs which one won:

```
[Theta] StorySeen: mark-current item=IGStoryItem via=item-context section=0
[Theta] StorySeen: mark-current ok=1
```

The section controller is only needed for Skip On Seen, so it no longer gates the mark itself.

### 2. `Skip On Seen` called a selector that no longer exists (fixed, confirmed 2026-08-19)

`thetaStorySkipIfEnabled` guarded on `-fullscreenOverlayDidTapNextStoryButton:` and returned when it was absent. It is absent from **all** of 442 — zero implementors across 43,736 classes and 312,772 methods:

```sh
python3 scripts/objcdump.py input/Payload/Instagram.app/Instagram /tmp/ig442.json
python3 -c "import json; c=json.load(open('/tmp/ig442.json')); \
  print([k for k,v in c.items() if 'fullscreenOverlayDidTapNextStoryButton:' in v['methods']])"
# []
```

So Skip On Seen has been dead since the 442 upgrade, independently of the mark bug. `scripts/compat.py` is built to catch exactly this class of breakage and would have flagged it against a 441 bundle — worth running on every IG bump.

What 442 offers instead:

| Route | Owner | Notes |
| --- | --- | --- |
| `_nextStoryButtonTapped` | `IGStoryFullscreenOverlayView` | No argument — IG's own next-story handler, reachable via the cell's `overlayView` |
| `advanceToNextItemWithNavigationAction:` | `IGStoryFullscreenSectionController` | Takes a navigation-action enum whose values are **not** recoverable from the binary's metadata |

`thetaStorySkipIfEnabledForCell` tries the legacy selector, then `_nextStoryButtonTapped`, then `advanceToNextItemWithNavigationAction:` with `0`, and logs which fired. `_nextStoryButtonTapped` is preferred over the section-controller call precisely because it takes no argument and so involves no guessed enum value. If every route misses, the log names the class that was actually there:

```
[Theta] StorySkip: no advance route — section=IGStoryGestureNuxDismissHandler overlay=1
```

The helper also resolves the section controller itself when its caller passes nil — without that, fix 1 (which deliberately stopped gating on the section controller) would leave skip with no target.

Confirmed working on device 2026-08-19: tapping the eye with Skip On Seen enabled marks the story and advances. **Which route fired is not recorded** — no capture was running for that test. This still matters, because route 3 passes `0` for a navigation-action enum whose values are not in 442's metadata: if routes 1 and 2 are what fire, that guess has never actually executed. One `theta-log.sh --all` capture of a single eye tap closes the question, and the `StorySkip: advanced via …` line names the route outright.

### 3. `shouldBeSeen` latched on, silently defeating Story Ghost (fixed, confirmed live)

`shouldBeSeen` is a global in `THGlobalsAndHooking.m` that tells `hook_storyGhost2` to let one real seen receipt through. `seenButtonPressedCurrent` and `seenButtonPressedAll` set it `true` and relied on the hook to reset it — but while fault 1 was live no mark ever reached the hook, so it stayed `true` from the first tap onward and **every passively-viewed story sent a real receipt**, which is the exact opposite of what Story Ghost promises.

Both handlers now save and restore it around the call, as `thetaLocalSeenMarkCurrent` always did. One missing hook produced both a dead-looking button and a privacy leak; the dead button is what got reported.

## Story button row: pinned left on purpose (2026-09-24, 447)

Nico saw the row sometimes on the left edge instead of the right, and sometimes missing on the first story after launch. A post-layout geometry log (`StoryOverlay: geometry …`) showed every build landing at `btnX=8` in a 440-wide cell — LTR, identity transform, in a window, and no Auto Layout conflict — even though the stack was constrained trailing. So the left placement came from something outside the constraints (most likely Instagram's own layout setting the frame), and the stack flipped right whenever the constraints won. RTL and a narrow cell were both ruled out by that capture. Nico prefers the left, so the stack is now pinned `leftAnchor + 8`; both mechanisms agree and it stayed left on every story in `logs/theta-20260924-195608.log.zst`. The geometry log stays in and now reports `geometry RIGHT` as the anomaly. The missing-on-first-story symptom did not reproduce in two cold launches (the overlay built on the first story both times); if it returns, the `StoryOverlay: no viewModel` / `no owner` / `buttons=0` lines will say which link broke. Also closed: the eye long-press fires and presents its menu (`StorySeen: long-press fired, presenting menu`).

## Home-feed reels dead (open 2026-09-06; narrowed 2026-09-14; still present on 447, measured 2026-09-15; level-2 control starved too, 2026-09-24)

> **2026-09-24 — the level-2 control is starved too, so Theta's feature hooks are not the cause.** `logs/theta-20260924-150301.log.zst`, cut at the control2b cold launch (15:09:14, `[Theta] CONTROL BUILD level 2: no feature hooks installed (TestFlight nag shim only)`): 96 running samples, 70 starved (73%), two fully-starved renderers. One created 10 s after launch runs **204 s** at rate 1.00 with zero frames; another runs 168 s. The 447 feature build's longest was 144 s. Same symptom, no feature hooks installed, so it lies upstream of Theta's hooking. **What this does not clear:** the control still has the dylib injected, the sideload keychain/container shims, the TestFlight-nag shim and a re-signed bundle, and a clean stock control is impossible (see below). The honest verdict is "not Theta's feature code". If the reel bug is still worth chasing, the remaining suspect is the re-signed sideload environment itself, and the only way to test that is a build that injects nothing at all but can still log in, which is not currently possible.
>
> Two things changed in the control to get this run. Plain control2 hit Instagram's `TestFlightUpdateNudgeViewController` ("It's time to update Instagram Beta") and could not reach the feed, because level 2 returned before registering `THRegisterHideTestFlightNagHooks()`. Level 2 now keeps that one shim (`artifacts/Instagram_447_control2b.ipa`). And every in-place install failed with `MIInstallerErrorDomain 35`, `Info.plist missing at …/PlugIns/InstagramNotificationExtension.appex` — a `./sideload` bug, not a damaged device install; see "App extensions are stripped at install".

> **2026-09-15, 447.0.0 — measured, and the symptom is NOT gone.** The capture the previous note demanded was taken (`logs/theta-20260915-124528.log.zst`, 219 MB, two launches, dylib present, one hook miss). It falsifies "reels play on 447": starvation is **76% of running samples on 447 against 41% on the 442 baseline** — worse, not fixed. One renderer created 4 s after cold launch runs at rate 1.00 for **150 seconds with zero frames**, is never finalized, and survives the tab switch that used to revive playback; the worst 442 equivalent ran 48 s. The watched-launch observation of 2026-09-14 was wrong, or saw a feed that happened to have no reel in view. **This section stays open, and the level-2 control is now the next run.**
>
> **Two corrections to how this was being measured.** The 442 baseline was recorded here as `0 frames, max PTS 0.000`; it is not. In that log 27 of 46 running samples are fed normally, totalling 3137 frames, and only 3 of 10 renderers are fully starved. So "frames are being enqueued" would have passed 442 as well and is not a test of anything. Nor is max PTS: it reads `nan` whenever a queue is actually being fed, so it can never rise. The discriminator that works is **fully-starved renderers (rate 1.00, zero frames, never torn down) and starvation as a share of running samples** — `scripts/reel-stats.sh <log>` computes both. Queue addresses are recycled within a capture, so per-address totals mix separate playback sessions and only the per-session runs are meaningful.

Home-feed reels render as a static poster and do not expand or play on tap. **The Reels tab plays normally**, the feed scrolls, and photos load — so decoding, MediaToolbox and the CDN are all fine. This is home-feed-specific. Capture: `logs/theta-20260906-130323.log.zst` (~200 MB, unfiltered).

### What the log establishes

Two `AVSampleBufferVideoRenderer`s were created at 13:04:13.36 with host layers, CAContextIDs and control timebase **rate 1.00** — set up and nominally playing — then received **zero samples** for the next 4.5 minutes and were never torn down. Starved renderers, not broken ones: a poster frame with nothing behind it. That is what "static" looks like from the log side.

Instagram opened its last network connection at 13:04:11.66 and cancelled it at 13:05:16.72, then **made no further connection at all**, including across three reel taps at 13:08:32.95, 13:08:34.31 and 13:08:35.70. Each tap was delivered to `<IGWindow: 0x125c18000>` and produced `send gesture actions` ~360 ms later, followed by no work of any kind — no view controller transition, no media load, not one preference read. From ~13:06 the process emits only a perfectly periodic 30-second timer heartbeat.

### Ruled out by evidence — do not re-test

- **Load Banner**, and the off-main-thread UIKit bug behind it — turned off, reels still dead. Real bug, fixed separately (64aa757), unrelated.
- **All seven feed-filter toggles** (Hide Suggested Reels/Posts, People You May Know, Threads Carousel, Home Stories, Disable Ads, Mute Entire Home Feed) — turned off together, no change.
- **Hide Explore Grid** — was already off throughout.
- **ffmpeg / libavutil symbol collision** — ffmpeg is never loaded in a normal session; zero `libav*` lines in 200 MB.
- **The process-wide `strlen` rebind** in `THSideloadFishhook.m` — `safe_strlen_impl` is semantically correct (null→0, else delegates to the real one). A performance cost across every library in the process, not a correctness one.
- **Hook binding** — one miss only, `Class is nil for _didPressFollowButton`. Nothing feed- or video-related fails to install.
- **Network, offline, VPN, iCloud Private Relay** — killed by the Reels tab playing fine.
- **Low Power Mode, thermal throttling** — `lowPowerModeEnabled: false`, `thermalPressure: 0`.
- **The `ENABLED()` cache** (`THGlobalsAndHooking.m:48`) — keyed correctly, flushed on both `NSUserDefaultsDidChangeNotification` and `UIApplicationDidBecomeActiveNotification`.
- **Theta's home-feed item filtering** (`hook_hideAds` → `ThetaApplyHideFeedFiltering`) — measured on device 2026-09-14, `dropped=none` across 24 feed updates with the count never shrinking. See [Former leading suspect](#former-leading-suspect--falsified-2026-09-14).

### Former leading suspect — falsified 2026-09-14

`hook_hideAds` (`HideAds.m:58`) was the candidate: bound to `IGMainFeedListAdapterDataSource objectsForListAdapter:` and ending in `return ThetaApplyHideFeedFiltering(result ?: @[], YES);` **unconditionally**, with no toggle gate, which explained why turning settings off changed nothing. The `FeedFilter` / `MainFeed` logging added in 3b0f5f1 measured it, and it is **not** the cause.

Capture `logs/theta-20260914-155107.log.zst` (503 MB, unfiltered, 4m17s, covers a launch at 15:51:38, PID 2507, dylib `BB6958FC` confirmed by the presence of `MainFeed:` lines at all). Across **24 home-feed updates the object count never once shrank** — 1 → 4 → 6 → 10 → 15 → 21 → 27 — and every line reads `dropped=none`. The single exception is `dropped=IGSpinnerLabelViewModel` on the second update, which is the intended spinner-strip removal.

So Theta removes no home-feed items, the ungated call is harmless in effect, and "the reel I was watching disappeared" is **not** Theta deleting it. The path is still ungated and still worth gating on principle, but that is tidiness, not this bug.

### What the 2026-09-14 capture establishes

Ten video queues were created. Frames delivered over each one's life:

| Queue | Created | Total frames | Shape |
| --- | --- | --- | --- |
| `74ccae4000` | 15:51:40 (launch) | 266 | **0 frames for the first 48 s**, then 140 at 15:52:42 |
| `74ccae4c00` | 15:51:42 (launch) | 473 | healthy 15:52:00–15:52:30, then **0 for the remaining 3 min** |
| `74ccae5400` | 15:52:34 | 1 | 1 frame in 3 minutes — never alive |
| `74ccae4400` | 15:52:05 | 2191 | normal |
| `74cc770000` | 15:55:11 | 0 | dead |

`74ccae4000` is the reported launch symptom exactly: created 2 s after launch at control-timebase `rate 1.00`, fed nothing for 48 seconds, then alive. `74ccae4c00` is its mirror — playing normally, then starving permanently at 15:52:30 while still at rate 1.00. **"Dead until I switch tabs" and "the reel I was watching is gone" are the same defect seen from two sides, not two bugs.**

The starved queues all read `sbuf queue contains 0 frames (0.000 sec), max PTS: 0.000` while the timebase runs at rate 1.00. `max PTS: 0.000` on an empty buffer means nothing was **ever** enqueued into that renderer. Not a decode stall, not drain failure, not the CDN: Instagram's feed video cell creates the renderer, starts its clock, and never hands it a sample. The fault is above MediaToolbox, on the app-side feed video-cell / player path.

One behavioural difference from 2026-09-06, unexplained: taps now produce real downstream work. The tap at 15:52:33 creates an audio session, a `FigAudioSessionClock` and new video queues, where the three taps in the 13:08 capture produced nothing at all. Either the off-main-thread UIKit fix (64aa757) changed it or the older session was in a worse state — do not assume the 13:08 "taps do nothing" observation still holds.

Also clean in this capture: `off the main thread is not allowed` = **0** (the 64aa757 fix holds), hook install misses = **1**, still `_didPressFollowButton`.

### What the 2026-09-15 capture establishes (447.0.0)

`logs/theta-20260915-124528.log.zst` — `--all`, 219 MB, ~2m40s of app time, two cold launches, 150 `FigVideoQueueGMStats` samples. Summarised with `scripts/reel-stats.sh`:

| | 442 baseline (`theta-20260914-155107.log`) | 447 (`theta-20260915-124528.log`) |
|---|---|---|
| Running samples (rate 1.00) | 46 | 59 |
| Starved (0 frames while running) | 19 — 41% | 45 — **76%** |
| Fed | 27 (3137 frames) | 14 (1719 frames) |
| Fully starved renderers | 3 of 10 | 1 of 9 |
| Longest unbroken starved run | 8 samples (~48 s) | **25 samples (~150 s)** |

The single fully-starved renderer on 447 is the whole story: created `VR/DIB` at 12:45:48, four seconds after the Theta hooks install, timebase rate driven to 1.000, given one video target — and then zero frames every 6 seconds until the capture ends, with no `vq_Finalize`. It outlives the tab switch. That is the original launch-time symptom, unchanged and running longer than any 442 instance.

Caveat on comparability: `--all` is a whole-device capture and `mediaplaybackd` is shared, so the queues are not provably all Instagram's. Both captures were taken with nothing else playing video, which is what makes them comparable; the percentages also move with how much the feed was scrolled, so **the fully-starved-renderer count and its run length are the load-bearing numbers, not the percentage.**

**Three side results from the same capture.**

- **`StorySkip` route is settled: `overlay _nextStoryButtonTapped` fires** — five times, cleanly, on 447. The guessed navigation-action enum (route 3) is not involved and the open question from the story thread is closed. `StorySeen: mark-current ok=1` also fires five times.
- **The feed filter now drops items on 447, where on 442 it dropped nothing.** 442: `dropped=none` on 23 of 24 updates (the 24th a spinner). 447: 13 of 24 updates drop something — `IGHScrollAYMFModel` and `IGThreadsInFeedModels.IGThreadsInFeedModel`. Neither is a video cell, so this does not explain the starvation, but the "Theta's feed filter removes nothing" finding below is a 442 fact and no longer describes 447.
- **A third 447 identifier regression, found at runtime rather than by `compat.py`:** `[Theta] miss: Class is nil for _didPressFollowButton`. One miss, reported by the hook-install-miss report at launch.

Not answered by this capture: **Hide Tabs.** `Source/HideTabs.m` emits no `os_log` at all, so the capture cannot say whether the `_viewControllers` fallback path worked — that check needs a visual confirmation on device, not a log.

### The stock control is unusable — re-signed stock 442 cannot log in (falsified 2026-09-14)

The stock-control plan is dead, and not for a tooling reason. A re-signed stock Instagram 442 aborts roughly twelve seconds after sign-in, every time, on thread `com.instagram.burbn.IGDirectMDCoreSyncAccountSessionHolder.serial` — Direct's account-session sync. `SIGABRT`, `abort() called`, no assertion text in the log. Reproduced four times across two independent signers. A control that cannot reach the home feed cannot answer the reel question, so **do not rebuild or re-run `artifacts/Instagram_stock442_control.ipa` expecting it to work.**

| Build | Signer | Extensions | Result |
|---|---|---|---|
| Stock 442 | `./sideload`, paid team `3CY4DX3K45` | removed | crash on account-session sync |
| Stock 442 | Sideloadly, same paid team | kept | crash, identical signature |
| Theta 442 | `./sideload`, same team | kept | logs in fine |

All three on nPhone, iOS 27.0 (24A437), within 45 minutes. That eliminates the obvious suspects: **iOS 27.0 is not the cause** (the Theta build ran logged-in on 27.0 at both 15:51 and 19:56), and neither is the signer, the team, the entitlement set nor extension stripping — Sideloadly granted strictly more (suffixed app groups, `inter-app-audio`) and crashed the same way. The only variable left is stock versus patched.

Mechanism, by correlation rather than proof: a re-signed build cannot reach Meta's shared keychain groups. `securityd` returns `-34018` for `group.com.facebook.family` and for `T84QZS65DQ.platformFamily` — and note that second prefix is **hardcoded in Instagram's own code**, not derived from its entitlements, so no re-signing by any tool can ever satisfy it. Stock 442 retries that path relentlessly and dies; the working Theta build barely touches it.

| Build | `group.com.facebook.family` denials | `T84QZS65DQ.platformFamily` denials |
|---|---|---|
| Stock, `./sideload` | 158 | 8 |
| Stock, Sideloadly | 196 | 8 |
| Theta (works) | 4 | 0 |

Not proven: Instagram logs no assertion text, so the link from denial to abort is strong correlation across four runs, not a demonstrated cause. Proving it needs a debugger attached at the abort (`get-task-allow` is already set). Rejected as a fix: granting the missing groups — app-group and keychain-group identifiers are globally unique and belong to Meta, so they cannot be registered to team `3CY4DX3K45`.

Logs: stock crashes `logs/theta-20260914-191906.log.zst` and `logs/theta-20260914-194338.log.zst`; the working Theta login `logs/theta-20260914-195214.log.zst`.

**Replacement control, built 2026-09-14 (`THETA_CONTROL`, commit `38fb17b`):** a Theta build with its own features disabled, rather than a stock build. Unlike stock it can log in, because the sideload keychain/container shims are kept at every level. Two levels, because one of them is not a control on its own:

| Level | What it does | What a clean capture proves |
|---|---|---|
| `./build.sh sideload --control=1` | `ThetaSettingEnabled()` always returns `NO` | The **toggles** are innocent. Nothing more — every hook is still installed. |
| `./build.sh sideload --control=2` | level 1, plus `InitializeHooks()` installs nothing | The **dylib's hooking** is innocent. This is the real control. |

Level 1 alone is a trap, and the reason is structural: not one `THRegister*Hooks()` call is gated on `ENABLED()` — every hook installs unconditionally and only consults its setting inside the hook body. So "every feature off" still leaves the entire swizzle set in place, and a clean level-1 result would exonerate the settings while saying nothing about Theta. Run level 2 first: starved at level 2 → the fault is upstream in Instagram and the investigation closes. Playing at level 2 → Theta is implicated, and level 1 then splits hook *presence* from hook *behaviour*.

The build names itself in the capture: the launch banner reads `theta Jailed v1.0.0 control2`, and the IPA is written as `Instagram_control<level>.ipa`, so a log can never be attributed to the wrong build. The flag compiles to nothing when unset — confirmed by the hook-miss `os_log` string being absent from a level-2 dylib and present in a normal one. Level 2 also skips Theta's profile-image prefetch so the control adds no network traffic of its own.

Summarise a capture with the same one-liner:

```sh
grep -a "FigVideoQueueGMStats" logs/theta-<newest>.log | sed -E 's/.*\(0x([0-9a-f]+)\) ([0-9]+) frames.*/\1 \2/' | awk '{t[$1]+=$2; n[$1]++} END{for(q in t) print q, "samples="n[q], "frames="t[q]}'
```

Supporting but not conclusive: `Source/` contains **no Theta hook on the home-feed video-cell playback lifecycle** — nothing on `willDisplay`, `didEndDisplaying`, autoplay or visibility for feed cells, and the only `prepareForReuse` hook is the story cell's (`StoryGhost.m:1849`). The nearest video-adjacent hooks, `NoBrainrot.m` (`IGUnifiedVideoCollectionView didMoveToWindow`, gated on Disable Scrolling Reels) and `TapControls.m` (`IGSundialPlaybackControlsTestConfiguration`), are both Sundial/Reels-tab surfaces, and the Reels tab plays fine.

### Method note

Six hypotheses were falsified here by toggling settings, all of them generated by reading code. The project's own lesson applies and was ignored for too long: these get cracked by capturing a tap, not by reading code. Reach for instrumentation earlier — and check that the instrumentation is actually visible in a capture before trusting its silence (see Reading device logs).

## Reading device logs

Anything you need to read back from a device capture must use `os_log` with `%{public}s`. `NSLog`'s `%@` and plain `%s` are redacted to `<private>`, which silently hides exactly the class names and error descriptions worth capturing — it cost two build-install-capture cycles here before it was spotted.

Do not pipe `./build.sh` into `head`: the early pipe close kills the build with SIGPIPE partway through, leaving `output/` empty with no error message. Redirect to a file and grep that.

`build.sh` clears `output/` at the start of a sideload build, and that step loses a race with Finder recreating `.DS_Store` — it fails with `rm: cannot remove '…/output': Directory not empty` after having already deleted most of the tree. It happened twice on 2026-08-18. Re-running the build is enough; `find output -name .DS_Store -delete` first makes it less likely.

Grep captures with `grep -a`. The syslog files contain binary stretches, and without `-a` grep reports "binary file matches" and prints nothing — which reads exactly like the log not containing the line.

`fprintf(stderr, …)` reaches nothing. On a sideloaded app stderr is not wired to the syslog relay, so anything written that way is invisible in a capture — it is not merely unredacted, it is absent. Three diagnostics sat behind it until 2026-09-06, including **the hook-install-miss report**, which is the first thing worth reading when a feature silently does nothing. All four sites now use `os_log` with `%{public}s` (2474ad5). The removed comment claimed "fprintf bypasses os_log privacy redaction" — true, and useless, because it bypasses the log itself.

How to tell the two failure modes apart: a redacted `os_log`/`NSLog` line still *appears*, carrying `<private>` where the value should be. An `fprintf` line does not appear at all. `[Theta] sideload keychain access group: …` is absent from every capture up to 2026-08-19 and present from `theta-20260906-135939.log` onward, while the `NSLog` lines around it appear in both — that contrast is the proof.

**Absence of `[Theta]` lines is not proof the code didn't run.** Check first whether the capture even covered a launch: a launch emits `strlen/SecItem* hooks installed`, `sideload keychain access group: …`, and the miss report within ~3 s of each other. If those are missing, the capture started after launch and every launch-time conclusion drawn from it is unfounded.

## App extensions are stripped at install

The IPA ships 7 app extensions. Re-signed, they fail signature validation on device and crash-loop: `EXC_BAD_ACCESS`, `"namespace":"CODESIGNING","indicator":"Invalid Page"` — 18 crashes of `InstagramWidgetExtensionLockScreenCameraControl` alone in one afternoon, often in pairs seconds apart.

**Theta is injected into the main binary only** — `otool -L` shows zero Theta references in all 7 appex — so nothing in Theta needs them. `./sideload` removes them by default; there is nothing to remember at install time. Pass `--keep-extensions` to override, which is almost never right: they depend on Meta's app groups, and a re-signed build does not hold those.

The old rationale in this file — "required anyway on a free Apple ID, which caps at 3" — no longer applies. Sideloadly signed with a **free** Apple ID (`nicoxjan@gmail.com`, per its cached certificate); `./sideload` signs with the **paid** team `3CY4DX3K45`, which has no 3-app cap and issues year-long profiles instead of 7-day ones. Stripping is still correct, for the app-group reason above rather than the cap.

**Stripping must also prune `SC_Info/Manifest.plist` (fixed 2026-09-24).** The FairPlay manifest's `SinfReplicationPaths` lists a sinf inside each of the seven `PlugIns/*.appex`. On an **upgrade**, installd replicates sinfs to the paths listed in the *installed* app's manifest and aborts when the bundle there is gone: `MIInstallerErrorDomain 35`, `Info.plist missing at …/PlugIns/InstagramNotificationExtension.appex/Info.plist`, surfacing from `./sideload` as a bare "Failed to install the app". A fresh install does not check, so the first install always worked and every later one failed — which read as a damaged install and cost two uninstalls (login and all Theta settings) before the manifest was found. `strip_extensions` now drops those entries. Because the check reads the *old* app's manifest, one fresh install with a pruned manifest was needed to get clear; confirmed by an in-place `./sideload install` over it succeeding. Diagnose a future install failure with `--keep-unpacked` and `xcrun devicectl device install app` on the kept bundle: the wrapper swallows the recovery suggestion that names the path.

## Performance baseline (442, post-toast-fix)

Measured 2026-08-15 after ~4 minutes of normal use, via `spindump-nosymbols.txt` in a sysdiagnose:

| Metric | Value | Read |
| --- | --- | --- |
| CPU time | 0.427s over a 2s window, 77 threads | ~21% of one core — normal for video playback |
| Main thread | 0.179s, blocked in `mach_msg` in all 8 samples | idle in the runloop, healthy |
| Footprint | 517 MB | normal (cf. 1969 MB during the layout loop) |
| Theta frames in spindump | **zero** | not on any thread's stack |
| New `cpu_resource` reports | none | no sustained CPU abuse |

So Theta is not a meaningful CPU cost in steady state. A hot phone here is Instagram's own video decode, networking and `com.facebook.analytics` queues.

One inefficiency was found and since fixed, on principle rather than for heat: `ENABLED()` built a key with `stringWithFormat:` and hit `NSUserDefaults` on **every** call, from render-path predicates. An unfiltered capture logged 997 Theta preference reads in 35 seconds — 42% of all CFPrefs traffic in the process — with `Enable Liquid Glass Surfaces_Enabled` read 637 times (~18/sec). CFPrefs caches, so that was a floor on the real call count. It never showed up in CPU samples, so it was never the heat. `ThetaSettingEnabled()` in `THGlobalsAndHooking.m` now caches the value and flushes on defaults change and on app foreground.

**The cache does not cover every hot key.** An unfiltered capture on 2026-09-06 logged `Date Format_SegmentIndex` read **161 times in 90 seconds**. `ENABLED()` only wraps boolean `…_Enabled` settings; segment-index settings are read straight off `NSUserDefaults` at their call sites (`DateFormat.m`, `TapControls.m`), so they never enter the cache. Open, unmeasured for heat.

Note when re-measuring: the numbers above came from an **unfiltered** capture. `theta-log.sh` without `--all` filters to Instagram/Theta process matches and drops most of the CoreFoundation debug lines, so preference volume is not comparable between the two modes. A filtered capture showing few reads proves nothing.

## Capturing device logs

`./scripts/theta-log.sh` captures iPhone syslog to `logs/theta-<timestamp>.log` while a bug is reproduced. Older captures are zstd-compressed (`.log.zst`): search them with `zstdgrep -a`, or pass one to `scripts/reel-stats.sh` as `<(zstdcat logs/theta-<stamp>.log.zst)`. `--all` for freezes (unfiltered), `--list` to check what the Mac can see.

Requires `brew install libimobiledevice` (installed on this machine 2026-08-15) and the iPhone connected **over USB and unlocked**. Network pairing is not enough — `idevicesyslog -n` fails with `Could not connect to lockdownd: -8` even when `idevice_id -n` lists the device.

**Stopping a capture that was started in the background** (an agent session, `nohup`, `&`): send **TERM**, not INT — `kill -TERM <wrapper pid>`. A script launched with `&` inherits SIGINT as ignored and bash cannot trap a signal ignored on entry, so `kill -INT` on the wrapper is silently a no-op: the script looks stopped while `idevicesyslog` keeps writing. **A log that is still growing reads as a complete capture** — this cost a wrong starvation number on 2026-09-15, measured from a file holding 72 of its eventual 150 stat lines. Interactive Ctrl-C was never affected; the terminal signals the whole process group. The script now reaps the child from its trap either way (`$OUT.pid`), so a clean `--- summary ---` block is the signal that the capture really stopped.

**TERM works; the summary is slow (re-tested 2026-11-05).** On 2026-09-24 the wrapper seemed to outlive `kill -TERM`. A clean test stopped both the wrapper and `idevicesyslog` within 1 s: what outlived TERM was the summary step counting lines in a 650 MB `--all` capture. The script now prints `Capture stopped. Summarising…` and counts bytewise. `pkill -TERM -f scripts/theta-log.sh`, then confirm with `pgrep` after a few seconds.

**Confirm the app is in the stream before the repro starts.** On 2026-09-24 a 12-minute control run produced a 651 MB capture with no Instagram process lines at all: the stream had ended (`[disconnected:…]`) before Nico launched, and nothing flagged it. Now the drill is: ask for a launch, `grep` the live file for the `Hello!` / build banner, and only then start the routine. Keep the phone unlocked with auto-lock off. A whole-device capture also contains queues from before the cold launch, so cut the log at the launch line before running `reel-stats.sh`.

Two dead ends, so they are not retried: `log stream --device` was **removed in macOS 26** (the flag is unrecognised), and `xcrun devicectl` has no console/syslog subcommand. Console.app remains the zero-install fallback and the script prints those steps when it cannot find a device.

## Known issues

- **Navigation settings are broken on sideload** — tab icon order, swipe between tabs, launch tab, hide feed/explore/reels/messages tab, Messenger mode. Upstream issue, documented in `README.md`; not caused by anything here. Jailbreak builds are unaffected.
- **Toolchain deviations are still unproven.** Builds since 2026-08-15 install and run, so the Xcode-14 symlink and the grafted libc++ headers are not obviously harmful — but a launch crash or odd AVFoundation behaviour still points at [those two deviations](#deviations-from-readme) before it points at tweak logic.

## Disk

`input/Payload` and `output/Payload` are ~566 MB each and both gitignored. Safe to delete once an IPA is confirmed installed; `build.sh` recreates `output/` and `input/` is re-staged from the source IPA.

Pruned on 2026-10-21, taking the folder from 11 GB to 3.3 GB:

- `logs/`: every capture is zstd-compressed (5.6 GB down to 288 MB, about 21×), and all 27 passed `zstd -t`. Nothing was deleted. Compress new captures once they are written up: `zstd -T0 -12 --rm logs/theta-<stamp>.log`. Search them with `zstdgrep -a`, and feed one to `reel-stats.sh` as `<(zstdcat …)`.
- `artifacts/`: deleted `Instagram_stock442_control` (dead end), `Instagram_447_control2` (superseded by control2b), and `Instagram_447_theta` and `_447_theta_geo` (both superseded by `_447_theta_left`).
- `output/`: emptied. `build.sh` recreates it.

Pruned again on 2026-11-05, about 2 GB: `input/Payload_442`, `input/Payload_447`, and `artifacts/Instagram_442_control2.ipa`, `_447_control2b.ipa`, `_447_theta_left.ipa`. The reel verdict and its captures stay in `logs/`; re-running the level-2 control means rebuilding it with `THETA_CONTROL=2`. Kept: `input/Payload_448` (the `compat.py` baseline) and `artifacts/Instagram_448_theta.ipa` (rollback). Directory deletes need Nico to run them with `!` (the guard hook blocks `rm -r`).

## Scope note

Several Theta features act on other users' expectations rather than the local client: `StoryGhost` and `StorySeenLocalOnly` (view stories without appearing in the viewer list), `KeepDeletedMessages` (retain DMs the sender deleted), `HideTypingIndicator`, `ScreenshotSuppression` (defeats the screenshot notice on disappearing media), and `ProfileAnalyzer` (tracks follower/following changes on watched accounts). Recorded here so the contents of the build are not a surprise later — they are individually toggleable in Theta's settings.
