# macOS build & publish (#1026)

Where and how a macOS build of the app runs, and how it reaches the `native.html`
install page — the mac analog of the Android `scripts/native-release-apk.sh` path.

## Where it runs

The macOS `.app` is built on **matts-macbook-air** (bus identity
`matts-macbook-air-it`) — the fleet's only host with Xcode. fd-dev cannot build
macOS. The build itself is `flutter build macos` (see `DESKTOP.md`); the `macos/`
runner scaffolding + entitlements are committed. iOS device builds are a separate,
signing-gated effort (paid Apple account + provisioning) and are **out of scope**
here — this pipeline ships the **macOS desktop app** only.

The minimum macOS is **12.0** (the lowest Xcode 27 accepts; `native/macos/Podfile` pins every
pod to it). The CocoaPods integration (`Podfile`, the Pods includes in
`Flutter/Flutter-{Debug,Release}.xcconfig`, the `Pods` references in `Runner.xcodeproj` and
`Runner.xcworkspace`) is committed. The build is arm64-only (`ARCHS = arm64` in the Flutter
xcconfigs: Xcode 27's `lipo -verify_arch` rejects a two-arch check, so a universal build fails).
The integration is committed, so a build leaves the checkout clean; `Podfile.lock` and
`Pods/` are generated and not tracked.

## The split: build on the Mac, publish on fd-dev

Publishing means landing the artifact in fd-dev's persistent bind-mounted
`native-dist/` (served by `mobissh-prod` over Tailscale) and updating
`native.html`. That is fd-dev-owned. So the pipeline crosses hosts:

| Step | Host | Script |
|------|------|--------|
| 1. Dispatch the build | fd-dev | `scripts/dispatch-mac-build.sh` → bus DIRECTIVE to `matts-macbook-air-it` |
| 2. Build + zip + **push** | Mac | `scripts/mac/build-native-macos.sh` → builds, then rsync-pushes the zip to fd-dev's `~/mobissh-native-dist/` |
| 3. Relay result | Mac | `hub send fd-dev-IT "done: …" "from ~/mobissh-native-dist/<zip> version … stamp … commit … sha256 …"` |
| 4. Publish | fd-dev | `scripts/publish-native-macos.sh --from ~/mobissh-native-dist/<zip> --version … --stamp … --commit … --sha256 …` |

The Mac **pushes** (step 2) rather than fd-dev pulling: a laptop shouldn't expose
inbound sshd, so the pull direction doesn't work. The push target is
`FDDEV_DEST` (default `dev@fd-dev:mobissh-native-dist/`). Step 4 then takes an
already-local `--from` path, verifies the sha256, lands the zip in `native-dist/`
under a stable alias (`mobissh-native-macos.zip`) + a versioned permalink, writes
`macos-latest.json`, and refreshes the macOS slot on `native.html`.

`publish-native-macos.sh` also accepts a `host:path` `--from` (rsync-pull) as a
fallback, but that needs Remote Login enabled on the Mac.

## Kick one off locally

The current path drives the Mac over the hub capability and ssh, and pulls the zip back.
Every connection goes through `scripts/mac-ssh.sh`: mobissh's own Mac account
(`hubbuild-mobissh`, key `~/.ssh/hubbuild-mobissh_ed25519` on fd-dev), with a fresh
`hub acquire` token per connection sent as the first stdin line, never in argv. rsync
uses it as its transport (`rsync -e scripts/mac-ssh.sh`). The old shared `mf` login
was retired in 2026-12; there is no fallback to it.

```sh
scripts/mac-build-via-hub.sh           # hub find, build over mac-ssh.sh, rsync the zip back
# then run the publish command it prints:
scripts/publish-native-macos.sh --from <zip> --version … --stamp … --commit … --sha256 …
```

The older directive path in the table above still works when the Mac is not reachable over ssh:

```sh
scripts/dispatch-mac-build.sh          # sends the build directive to the Mac
hub inbox                              # watch for the Mac's `done:` reply
# then paste the publish command the reply carries (the Mac has already pushed
# the zip to fd-dev, so --from is a local path):
scripts/publish-native-macos.sh --from ~/mobissh-native-dist/mobissh-native-macos-…zip \
  --version 0.1.10+NN --stamp 20260713T… --commit <hash> --sha256 <hex>
```

## iOS simulator check (#1317)

`scripts/ios-check.sh` builds the app for the iOS Simulator on the Mac (debug,
unsigned) and runs `connect_smoke_test.dart` there. Same hub token model as above,
one token per remote call. Steps, results and what was verified:
`scripts/mac/README.md`. It never builds an installable iOS app; device builds stay
out of scope.

## iOS TestFlight (#1317, I2)

`scripts/testflight.sh [--dry-run]` archives, exports and uploads to TestFlight from the
Mac (same hub token model; checkout `MAC_REPO`, shared with `ios-check.sh`; helpers in
`scripts/lib/mac-hub.sh`). `--dry-run` prints the steps and contacts nothing.

Owner prerequisites:
- an App Store Connect app record with bundle id `dev.flavordrake.mobissh`
- a Team API key with the Admin role, stored in the vault for `mobissh` as
  `APPSTORE_CONNECT_KEY_ID`, `APPSTORE_CONNECT_ISSUER_ID`, `APPSTORE_CONNECT_KEY_P8`
- the Mac with the Xcode license accepted and Xcode matching macOS

Order: preflight (`scripts/asc.py`, read-only `GET /v1/apps?filter[bundleId]=...`; a 401/403 or
a missing app record stops the run before any Mac call, no retry) -> sync -> `flutter build ios
--release --no-codesign` + `xcodebuild archive` (`CODE_SIGNING_ALLOWED=NO`) ->
`scripts/mac/build-libghostty-vt-ios.sh install` on the archived app (libghostty's prebuilt
Zig-linked dylib is rejected by App Store Connect: `__text` inside the first 16KB page, `minos 17.0`,
no `LC_ENCRYPTION_INFO_64`; the script builds libghostty-vt statically from the pinned Ghostty
source and links it with Apple's toolchain, see `scripts/mac/README.md`) -> `xcodebuild
-exportArchive` with `native/ios/ExportOptions.plist` (team id filled in from the API). The
version is `native/pubspec.yaml`: `x.y.z` is CFBundleShortVersionString (stage stripped), `+B`
is CFBundleVersion. The key reaches xcodebuild only as a `.p8` piped over ssh into a
`umask 077` directory on the Mac, deleted on exit; it is never in env, argv, logs or on
fd-dev disk. Results: `test-history/testflight/<timestamp>/`.

Unverified (the Mac is down and the key returns 401): every Mac-side step, the API calls
against the real service, and whether `flutter build ios --no-codesign` then
`xcodebuild archive` yields an exportable archive. Tests cover the script with stubs only.

## How it lands on native.html

`macos-latest.json` (in `native-dist/`) is the **source of truth** for the macOS
download. Two paths render it, so neither wipes the other:

- `scripts/gen-apk-install-page.sh` (every APK ship) regenerates the whole page
  and renders the macOS slot from the JSON via `scripts/render-macos-slot.sh` —
  so an APK ship never drops a published macOS download.
- `scripts/publish-native-macos.sh` (every mac ship) refreshes just the slot in
  place, between the `<!--MACOS-START-->` / `<!--MACOS-END-->` markers — no APK
  rebuild needed.

The server serves `mobissh-native-macos*.zip` + `macos-latest.json` from
`native-dist/` (`isNativeDistArtifact` in `server/index.js`). The bundle is
ad-hoc signed (no Developer ID), and macOS 15+ offers no right-click → Open bypass.
Install with the one-liner, which the page shows next to the download:

```sh
curl -fsSL https://mobissh.tailbe5094.ts.net/install-macos.sh | sh
```

`public/install-macos.sh` fetches `macos-latest.json`, downloads the versioned zip,
verifies its sha256 (fails closed on mismatch or a missing hash), checks the bundle id,
and replaces `/Applications/mobissh.app` (or `~/Applications`; never sudo). Gatekeeper
only assesses files with the `com.apple.quarantine` xattr, which curl does not set; the
script also clears it on the installed app. It asks before quitting a running copy.
`MOBISSH_INSTALL_DIR` / `MOBISSH_BASE_URL` override the install root and host for tests.

## Prerequisites

The Mac must satisfy `scripts/mac/README.md` (full Xcode, Flutter ≥ 3.44, `flutter doctor` clean). The pipeline has produced real builds: the `native-v0.1.11` GitHub release carries a macOS zip.
