#!/usr/bin/env bash
# scripts/port-forward-1047-teardown.sh - stop the PF_OK_1047 marker server that
# port_forward_1047_test starts on test-sshd. Honours SSHD_HOST.
#
# Runs as the test's declared Teardown, always (scripts/lib/integration-fixtures.sh).
# The loop is nohup'd so it survives the test's deliberate session drop; without
# this every run left one behind, and once one held port 8088 the next loops'
# nc failed at once and spun (624% CPU on test-sshd, homelab 2026-12-27).
set -euo pipefail

MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
WORK="${MOBISSH_TMPDIR}/port-forward-1047"
mkdir -p "$WORK"
exec > >(tee -a "${WORK}/teardown.log") 2>&1

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEY="${WORK}/testuser_key"
cp "${REPO_ROOT}/docker/test-sshd/testuser_id_ed25519" "$KEY"
chmod 600 "$KEY"
HOST="${SSHD_HOST:-test-sshd}"

echo "> stopping PF_OK_1047 marker loops on ${HOST}"
# [P] keeps pkill from matching the remote shell running this command line.
ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "testuser@${HOST}" \
  'pkill -f "[P]F_OK_1047"; pkill -f "[n]c -l -p 8088"; if pgrep -f "[P]F_OK_1047" >/dev/null; then echo "! still running"; exit 1; fi; echo "+ none left"'
