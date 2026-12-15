# mac-runner scripts (#1026)

Scripts in this directory are authored on fd-dev (Linux) and EXECUTED ONLY on
the runner Mac (matts-macbook-air). They mirror the Android emulator loop:

| Android (fd-dev) | Mac analog |
|---|---|
| `scripts/emulator-ctl.sh ensure` | `scripts/mac/sim-ctl.sh ensure` |
| `scripts/emu-shot.sh [label]` | `scripts/mac/sim-ctl.sh shot [label]` |
| `scripts/emu-log.sh` | `scripts/mac/sim-ctl.sh log [minutes]` |
| `scripts/native-connect-test.sh <file>` | `scripts/mac/mac-connect-test.sh <file> [--target ios\|macos]` |
| socat + `adb reverse` fixture bridge | socat hop to fd-dev's tailnet bridge |

The committed integration tests connect to `127.0.0.1:2222` / `testuser` /
`testpass` on every target. The Mac provides that address via a two-hop bridge
to the same Alpine test-sshd fixture:

```
Mac 127.0.0.1:2222 --socat--> fd-dev:2222 (tailnet) --socat--> test-sshd:22
```

The fd-dev half is `scripts/testsshd-tailnet-bridge.sh start` (binds fd-dev's
tailnet IP only — tailnet peers only, never 0.0.0.0). The Mac half is started
automatically by `mac-connect-test.sh`.

## Prerequisites (one-time Mac setup)

1. Full Xcode (not just CLI tools) from the App Store, then
   `sudo xcode-select -s /Applications/Xcode.app` and accept the license
   (`sudo xcodebuild -license accept`). Download the iOS platform:
   `xcodebuild -downloadPlatform iOS`.
2. Flutter SDK >= 3.44 (flterm floor) on PATH;
   `flutter config --enable-macos-desktop` (iOS is enabled by default on macOS
   hosts). `flutter doctor` clean for the darwin toolchains.
3. `brew install socat`.
4. Tailscale up and on the same tailnet as fd-dev (`tailscale status` shows
   `fd-dev`). MagicDNS on, or export `FDDEV_HOST=<fd-dev tailnet IP>`.
5. Agent-hub enrollment: register a `mac-runner` identity on the agent-hub
   agent-mail server so fd-dev can dispatch jobs and receive results
   (see memory `reference_agent_mail_hub_identity` on fd-dev).
6. This repo cloned; `cd native && flutter pub get`.

## First green run (sequence from the #1026 design)

macOS desktop first — no simulator, no signing; it also burns down the
"libghostty dylib survives codesigning" risk from #1012:

```
# on fd-dev
scripts/testsshd-tailnet-bridge.sh start

# on the Mac, repo root
scripts/mac/mac-connect-test.sh integration_test/connect_smoke_test.dart --target macos
```

Then the iOS Simulator (verifies the ios-simulator libghostty slice — free, no
Apple account):

```
scripts/mac/sim-ctl.sh ensure
scripts/mac/mac-connect-test.sh integration_test/connect_smoke_test.dart --target ios
```

Debug loop helpers: `sim-ctl.sh shot <label>` (PNG under
`test-results/simulator-shots/`, path on stdout) and `sim-ctl.sh log [minutes]`
(unified log filtered to the Runner process, path on stdout).

## Driving it from fd-dev: `scripts/ios-check.sh` (#1317)

The whole iOS simulator loop in one command, over the hub capability (one
`hub acquire host@matts-macbook-air mac-build` token per remote call, retried once;
a rejection is logged to `token-events.log` with UTC time and the `hub` path, then
the run stops):

```
scripts/ios-check.sh               # sync, flutter build ios --simulator, sim-ctl ensure, connect_smoke_test
scripts/ios-check.sh --build-only  # stop after the build
```

It rsyncs the tree to `/Users/mf/code/mobissh-ios-check` (`MAC_REPO` overrides; a
sibling of the macOS build's checkout so `git pull --ff-only` there stays clean),
starts `scripts/testsshd-tailnet-bridge.sh` on fd-dev (no token held), then runs
`sim-ctl.sh ensure` and `mac-connect-test.sh ... --target ios` on the Mac. Results
land in the git-ignored `test-history/ios-check/<timestamp>/` (`summary.txt`,
`sync.log`, `build.log`, `test-remote.log`, `token-events.log`).

## TestFlight: `scripts/testflight.sh` (#1317, I2)

```
scripts/testflight.sh --dry-run   # print the steps, contact nothing
scripts/testflight.sh             # preflight, sync, archive, export + upload
```

Owner prerequisites: an App Store Connect app record for `dev.flavordrake.mobissh`; a Team
API key (Admin role) in the vault for `mobissh` as `APPSTORE_CONNECT_KEY_ID`,
`APPSTORE_CONNECT_ISSUER_ID`, `APPSTORE_CONNECT_KEY_P8`; Xcode license accepted on the Mac.
`scripts/asc.py` runs the read-only preflight first (stdin JSON from `hub secret`; 401/403 or
no app record stops with the owner action, before any Mac call). The Mac steps use the same
token model and `MAC_REPO` as `ios-check.sh` (shared helpers: `scripts/lib/mac-hub.sh`); the
`.p8` is piped over ssh into a `umask 077` dir removed by `trap EXIT`, read only through
`-authenticationKeyPath`. Build number = the `+B` of `native/pubspec.yaml`. Results in
`test-history/testflight/<timestamp>/`.

`ghostty.framework` is not App Store valid as shipped (#1317): libghostty's prebuilt Zig-linked
dylib has `minos 17.0` (the app is 16.0, the framework Info.plist 13.0) and no
`LC_ENCRYPTION_INFO_64`. No libghostty release (0.0.9 to 0.0.13) ships a static archive or
a clean iOS binary, and Zig cannot emit the command, so the archive step runs
`scripts/ios-fix-ghostty-framework.py` on the archived `Runner.app` before export: it lowers
`minos` to the app's `MinimumOSVersion`, appends `LC_ENCRYPTION_INFO_64` (cryptid 0, like
Apple's ld) in the header padding and fixes the framework `Info.plist`. The step prints
`otool`/`plutil` evidence into `archive.log`. Remove it once libghostty links iOS with Apple's
toolchain.

Unverified: all of it against the real Mac and App Store Connect (Mac down, key 401 at
writing); only stubbed tests (`test/infra/testflight.test.js`, `scripts/asc.py --self-test`) ran.

## Verified status (2026-12-12, first run on a Mac)

- `flutter build ios --simulator --debug` succeeds at the committed deployment
  target 13.0 (CocoaPods, the libghostty simulator slice and all plugins built;
  no change to the target needed).
- `sim-ctl.sh ensure` created and booted `MobiSSH-iPhone`; no parsing fixes needed.
- `mac-connect-test.sh integration_test/connect_smoke_test.dart --target ios`
  passes through the socat + tailnet bridge hop.
- The only first-contact fix was the ssh keepalive in `ios-check.sh`: a silent
  multi-minute build dropped the idle connection (`client_loop: send disconnect:
  Broken pipe`), so remote calls use `ServerAliveInterval=15`.
- Not verified: device builds, signing, release/archive builds, any other test.
