#!/usr/bin/env bash
# scripts/download-main-thread-1340-teardown.sh - remove the 100 MiB fixture that
# download-main-thread-1340-setup.sh seeded on test-sshd. Honours SSHD_HOST.
#
# Runs as the test's declared Teardown, always (scripts/lib/integration-fixtures.sh).
set -euo pipefail

MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
WORK="${MOBISSH_TMPDIR}/download-main-thread-1340"
mkdir -p "$WORK"
exec > >(tee -a "${WORK}/teardown.log") 2>&1

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEY="${WORK}/testuser_key"
cp "${REPO_ROOT}/docker/test-sshd/testuser_id_ed25519" "$KEY"
chmod 600 "$KEY"
HOST="${SSHD_HOST:-test-sshd}"

echo "> removing /home/testuser/big_1340.bin on ${HOST}"
ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "testuser@${HOST}" \
  'rm -f /home/testuser/big_1340.bin'
