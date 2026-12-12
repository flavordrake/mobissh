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

The current path drives the Mac over the hub capability and ssh, and pulls the zip back:

```sh
scripts/mac-build-via-hub.sh           # hub find + acquire, ssh build, scp the zip back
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
