#!/usr/bin/env bash
# scripts/download-main-thread-1340-setup.sh - seed /home/testuser/big_1340.bin (100 MiB of
# random bytes) on test-sshd for download_main_thread_1340_test.dart (#1340: "app isn't
# responding" during a large download). The test downloads it through the app and
# measures how much CPU Android's main thread spends meanwhile. Honours SSHD_HOST.
#
# Runs as the test's declared Setup (scripts/lib/integration-fixtures.sh).
set -euo pipefail

MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
WORK="${MOBISSH_TMPDIR}/download-main-thread-1340"
mkdir -p "$WORK"
exec > >(tee -a "${WORK}/setup.log") 2>&1

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEY="${WORK}/testuser_key"
cp "${REPO_ROOT}/docker/test-sshd/testuser_id_ed25519" "$KEY"
chmod 600 "$KEY"
HOST="${SSHD_HOST:-test-sshd}"

echo "> seeding /home/testuser/big_1340.bin on ${HOST} ($(date +%Y%m%dT%H%M%S%z))"
ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "testuser@${HOST}" \
  'head -c 104857600 /dev/urandom > /home/testuser/big_1340.bin && ls -l /home/testuser/big_1340.bin'
