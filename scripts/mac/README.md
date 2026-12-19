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

It rsyncs the tree (over `scripts/mac-ssh.sh`, see `native/MAC-BUILD.md`) to
`/Users/hubbuild-mobissh/code/mobissh-ios-check` (`MAC_REPO` overrides; a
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

`ghostty.framework` is not App Store valid as shipped (#1317, #1331): libghostty 0.0.9's
prebuilt iOS dylib is linked by Zig, which puts `__text` at file offset 3824 inside the first 16KB
page ("Mismatched Encryption Extents"; Apple's ld pads so `__text` and `cryptoff` are both 16384),
has `minos 17.0` (the app is 16.0) and no `LC_ENCRYPTION_INFO_64`. A header patch cannot move
code, so the archive step runs `scripts/mac/build-libghostty-vt-ios.sh install <Runner.app>` on
the archived app before export. The script (idempotent, work dir `~/code/mobissh-libghostty`,
override `LIBGHOSTTY_WORK`):

- fetches pinned, checksum-verified Zig 0.15.2 (user-local, no brew) and the Ghostty source at
  the commit libghostty 0.0.9 builds from (`ghostty.version`, `10c6121458c8`);
- builds `libghostty-vt.a` for `aarch64-ios.16.0` (`zig build -Demit-lib-vt=true`; the Zig-linked
  shared lib step is dropped, see below) and links it with
  `clang -dynamiclib -target arm64-apple-ios16.0 -Wl,-all_load` into the framework binary,
  exporting `_ghostty_*` only; it depends on libSystem alone, like the prebuilt;
- fails unless every `ghostty_*` symbol of the binary being replaced is still exported (135 of
  135), then swaps the binary in, keeps its install name, sets the framework `Info.plist`
  `MinimumOSVersion` to the app's, re-signs ad hoc (export re-signs for real) and prints the
  `otool` evidence: `__text` at 16384, `LC_ENCRYPTION_INFO_64` cryptoff 16384 cryptid 0,
  `LC_BUILD_VERSION` minos 16.0.

Two build workarounds, both in the script: Zig 0.15.2 cannot link its own build runner on this
Mac (every installed macOS SDK, 26.x and 27.x, lists libSystem for arm64e only), so an `xcrun`
shim on PATH for the zig build fails the macOS `--show-sdk-path` query and Zig uses its bundled
libSystem stub; and the pinned `build.zig` always also builds the shared lib, whose libcxx
compile fails against the iOS 27 SDK headers (`INFINITY` undeclared), so the one install line for
it is replaced by `_ = libghostty_vt_shared;` (the script fails if that line is not exactly
there, so a pin bump cannot skip it silently). Simulator builds keep libghostty's prebuilt
simulator slice. Integration is in the archive step, not the libghostty build hook: the hook has
no user-define for a local prebuilt (`source: compile` only rebuilds with Zig's linker).

Verified on the Mac 2026-12-15 against a fresh archive: layout and symbols as above,
`codesign --verify --strict` passes, `flutter build ios --release --no-codesign` and
`xcodebuild archive` pass, `scripts/ios-check.sh --build-only` passes. Not yet verified: the
export/upload to App Store Connect (`scripts/testflight.sh` end to end); stubbed tests
(`test/infra/testflight.test.js`, `test/infra/libghostty-ios.test.js`, `scripts/asc.py --self-test`)
cover the scripts.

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
