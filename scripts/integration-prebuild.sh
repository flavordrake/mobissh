#!/usr/bin/env bash
# scripts/integration-prebuild.sh — build step that runs BEFORE any emulator lease (#1313).
#
# The 2026-12-07 incident held the shared fleet emulator through buildbox work while
# the device sat idle. Everything that does not need the device (the Gradle/pub
# warm-up, the debug APK build) happens here, outside the lease; the lease then covers
# adb and device steps only. Each integration test still compiles its own entrypoint
# (`flutter test <file> -d <device>` builds a driver APK per test target), but with
# dependencies and the Gradle cache warm that is the short incremental part.
#
# Usage: scripts/integration-prebuild.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [[ -n "${EMU_ADBD_ENDPOINT:-}" && "${EMU_ENSURE:-1}" == "0" ]]; then
  echo "! integration-prebuild: running inside an emulator lease — build BEFORE the lease (#1313)" >&2
  exit 2
fi

echo "> integration-prebuild: debug APK build (outside any lease)"
exec "${REPO_ROOT}/scripts/flutter-cmd.sh" --in "${REPO_ROOT}/native" build apk --debug
