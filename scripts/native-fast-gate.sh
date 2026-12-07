#!/usr/bin/env bash
# scripts/native-fast-gate.sh — Pre-commit gate for the native rewrite (#501)
#
# The repo gate. Runs the bash rule tests, the node:test infrastructure tests
# (scripts/test-infra.sh), the analyzer and the unit tests. Does NOT build an
# APK — that is a slower gate that ship-native.sh runs.
#
# Usage: scripts/native-fast-gate.sh [--with-acceptance] [--with-integration]
#   --with-acceptance    tail an install + first-run smoke against the APK at
#                        public/mobissh-native.apk on an online emulator. Opt-in
#                        because it needs a running AVD; not safe to require on
#                        every commit.
#   --with-integration   run the FULL on-emulator integration suite
#                        (native-integration-suite.sh) — the byte-flow /
#                        state-transition / lifecycle tests the unit gate
#                        EXCLUDES (`--exclude-tags integration`). This is the
#                        merge/release gate for any change touching the session
#                        state machine, connect/auth, reconnect, SFTP, or IPC
#                        (#589). Needs a booted emulator; fails LOUDLY if absent
#                        (never a silent skip).
#
# NOTE: the fast unit gate (gate 2) runs `--exclude-tags integration` because it
# cannot boot an emulator. The integration suite is the SEPARATE tier that runs
# those tests for real. Headless transition tests that CAN run without a device
# (e.g. via InMemoryGatewayPair — reconnect_shell_revive, sftp_download_
# reassembly) live in native/test/ and DO run in gate 2 on every commit.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOBISSH_LOGDIR="${MOBISSH_LOGDIR:-/tmp/mobissh/logs}"
mkdir -p "$MOBISSH_LOGDIR"
LOGFILE="${MOBISSH_LOGDIR}/native-fast-gate.log"
exec > >(tee -a "$LOGFILE") 2>&1

WITH_ACCEPTANCE=0
WITH_INTEGRATION=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-acceptance) WITH_ACCEPTANCE=1; shift ;;
    --with-integration) WITH_INTEGRATION=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "! unknown option: $1" >&2; exit 2 ;;
  esac
done

# #1313: the fast gate (buildbox queue, analyze, unit tests) must never run INSIDE the
# shared emulator lease: the device sits idle and the hold overruns MAXHOLD.
if [[ "$WITH_INTEGRATION" -eq 1 || "$WITH_ACCEPTANCE" -eq 1 ]] \
   && [[ -n "${EMU_ADBD_ENDPOINT:-}" && "${EMU_ENSURE:-1}" == "0" ]]; then
  echo "! native-fast-gate: refusing to run inside an emulator lease (#1313)." >&2
  echo "  Run the fast gate and scripts/integration-prebuild.sh FIRST, then lease only the" >&2
  echo "  device steps: scripts/integration-chunked.sh (see AGENTS.md device tier)." >&2
  exit 2
fi

NATIVE_DIR="${REPO_ROOT}/native"
TOTAL_GATES=$(( 2 + WITH_ACCEPTANCE + WITH_INTEGRATION ))

# Gate 0 (sub-second, pure bash): the version-bump rules that decide a published
# Android versionCode (docs/VERSIONING.md). Previously ran in NO gate, so a
# versioning regression had zero CI backstop.
echo "> Gate 0/${TOTAL_GATES}: next-build-version rules..."
if "${REPO_ROOT}/scripts/test-next-build-version.sh"; then
  echo "+ version rules: pass"
else
  echo "! version rules: FAIL"
  exit 1
fi
# Same gate, same reason: disk-reclaim.sh deletes build output by age/merge
# rules; a regression there could eat live work or stop freeing the disk.
if "${REPO_ROOT}/scripts/test-disk-reclaim.sh"; then
  echo "+ disk-reclaim rules: pass"
else
  echo "! disk-reclaim rules: FAIL"
  exit 1
fi
# Same gate, same reason (#1101): the integration runner derives each test's
# wiring — second bridge, jump target, setup/teardown, platform — from the test's
# own header. If that derivation silently stops matching what a test declares,
# the test fails on the emulator for a HARNESS reason that reads exactly like a
# product regression. That drift had no CI backstop and it bit twice in one day.
if "${REPO_ROOT}/scripts/test-integration-wiring.sh"; then
  echo "+ integration wiring: pass"
else
  echo "! integration wiring: FAIL"
  exit 1
fi
# Same gate (#1205): the non-Flutter infrastructure that outlived the PWA —
# the feedback-ingestion guard and service, notify-parse, the TRACE scripts
# and the other infra listed in scripts/test-infra.sh. Their only coverage used to live
# in src/modules/__tests__ under vitest; it moved to test/infra on node:test so
# it runs here (agent worktrees have no node_modules) and in CI.
if "${REPO_ROOT}/scripts/test-infra.sh"; then
  echo "+ infra tests: pass"
else
  echo "! infra tests: FAIL"
  exit 1
fi

# Fleet doc-drift standard (#1240, from opsurface #229): warn here, never fail;
# ship-native.sh runs it with --block.
"${REPO_ROOT}/scripts/doc-drift.sh" --warn

echo "> Gate 1/${TOTAL_GATES}: flutter analyze..."
if "${REPO_ROOT}/scripts/flutter-cmd.sh" --in "$NATIVE_DIR" analyze; then
  echo "+ analyze: pass"
else
  echo "! analyze: FAIL"
  exit 1
fi

echo "> Gate 2/${TOTAL_GATES}: flutter test (excluding integration tag)..."
if "${REPO_ROOT}/scripts/flutter-cmd.sh" --in "$NATIVE_DIR" test \
    --exclude-tags integration; then
  echo "+ test: pass"
else
  echo "! test: FAIL"
  exit 1
fi

if [[ "$WITH_ACCEPTANCE" -eq 1 ]]; then
  echo "> Gate 3/3: native acceptance (install + first-run on emulator)..."
  if "${REPO_ROOT}/scripts/native-acceptance.sh"; then
    echo "+ acceptance: pass"
  else
    echo "! acceptance: FAIL"
    exit 1
  fi
else
  echo "  (acceptance gate skipped — rerun with --with-acceptance to include it)"
fi

if [[ "$WITH_INTEGRATION" -eq 1 ]]; then
  echo "> Integration suite: full on-emulator byte-flow/lifecycle tests (#589)..."
  if "${REPO_ROOT}/scripts/native-integration-suite.sh"; then
    echo "+ integration suite: pass"
  else
    echo "! integration suite: FAIL"
    exit 1
  fi
else
  echo "  (integration suite skipped — rerun with --with-integration; REQUIRED"
  echo "   before merging changes to session state machine / connect / reconnect"
  echo "   / SFTP / IPC — see .claude/rules/testing.md #589)"
fi

echo "+ NATIVE FAST GATE PASSED"
