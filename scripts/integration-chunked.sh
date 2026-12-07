#!/usr/bin/env bash
# scripts/integration-chunked.sh — the device tier's integration suite, in short leases (#1313).
#
# One lease for the whole 80-minute suite overran EMU_LEASE_MAXHOLD on 2026-12-07 and
# kept driving the shared emulator inside another project's lease. This runs the same
# BASELINE.manifest tests in CHUNKS, each under its OWN scripts/with-fleet-emulator.sh
# call (lease released between chunks), and merges the per-chunk results into the SAME
# verdict as native-integration-suite.sh (scripts/lib/integration-manifest.sh):
# expect-pass fails -> FAIL; known-red passes -> FAIL; unclassified -> FAIL.
#
# Order: validate manifest, build with NO lease (scripts/integration-prebuild.sh), then
# one lease per chunk. If a chunk's lease cannot be acquired, or the chunk is killed at
# its timeout or loses the device, it STOPS: NOT VALIDATED, exit 3. It never presses on.
#
# Chunk sizing: INTEGRATION_CHUNK_SIZE tests per chunk (default 15; a test averages
# ~1 min, so a chunk is ~15-25 min including cold boot, well under the ~45 min budget).
# Fixed count rather than per-test durations: there is no recorded duration source.
#
# Usage: scripts/integration-chunked.sh [--plan] [--skip-prebuild]
#   --plan   print the chunks (one line each, space-separated test paths) and exit
# Env (tests override): INTEGRATION_MANIFEST, INTEGRATION_CHUNK_SIZE,
#   INTEGRATION_PREBUILD (default scripts/integration-prebuild.sh),
#   INTEGRATION_LEASE_WRAPPER (default scripts/with-fleet-emulator.sh),
#   INTEGRATION_SUBSET (default scripts/integration-subset.sh)
# Exit: 0 matches baseline, 1 drift or build failure, 3 NOT VALIDATED, 2 usage.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
MOBISSH_LOGDIR="${MOBISSH_LOGDIR:-/tmp/mobissh/logs}"
mkdir -p "$MOBISSH_TMPDIR" "$MOBISSH_LOGDIR"

PLAN_ONLY=0
SKIP_PREBUILD=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --plan) PLAN_ONLY=1; shift ;;
    --skip-prebuild) SKIP_PREBUILD=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "! unknown option: $1" >&2; exit 2 ;;
  esac
done

CHUNK_SIZE="${INTEGRATION_CHUNK_SIZE:-15}"
PREBUILD="${INTEGRATION_PREBUILD:-${REPO_ROOT}/scripts/integration-prebuild.sh}"
LEASE_WRAPPER="${INTEGRATION_LEASE_WRAPPER:-${REPO_ROOT}/scripts/with-fleet-emulator.sh}"
SUBSET="${INTEGRATION_SUBSET:-${REPO_ROOT}/scripts/integration-subset.sh}"

log() { echo "> [chunked] $*"; }
err() { echo "! [chunked] $*" >&2; }

if ! [[ "$CHUNK_SIZE" =~ ^[1-9][0-9]*$ ]]; then
  err "INTEGRATION_CHUNK_SIZE must be a positive integer (got '${CHUNK_SIZE}')"
  exit 2
fi

INTEGRATION_REPO_ROOT="$REPO_ROOT"
source "${REPO_ROOT}/scripts/lib/integration-fixtures.sh"
source "${REPO_ROOT}/scripts/lib/integration-manifest.sh"

# Every test the single suite would run on the device: expect + known-red, each once.
# `elsewhere` tests declare their own runner and are not this suite's to run.
mapfile -t ALL < <({ manifest_list expect; manifest_list known-red; } | grep . | sort -u)

plan_chunks() {
  local i=0 line=""
  local t
  for t in "${ALL[@]}"; do
    line+="${line:+ }integration_test/${t}"
    i=$((i + 1))
    if (( i % CHUNK_SIZE == 0 )); then echo "$line"; line=""; fi
  done
  [[ -z "$line" ]] || echo "$line"
}

if [[ "$PLAN_ONLY" -eq 1 ]]; then
  plan_chunks
  exit 0
fi

if ! manifest_validate; then
  err "BASELINE MANIFEST INVALID — see native/integration_test/BASELINE.manifest"
  exit 1
fi

# Build BEFORE any lease: the device is not needed for this.
if [[ "$SKIP_PREBUILD" -eq 0 ]]; then
  log "build step (no lease held): ${PREBUILD}"
  if ! "$PREBUILD"; then
    err "build step FAILED before any lease was taken"
    exit 1
  fi
fi

mapfile -t CHUNKS < <(plan_chunks)
log "${#ALL[@]} tests in ${#CHUNKS[@]} chunks of <= ${CHUNK_SIZE}, one lease each"

PASSFILE="${MOBISSH_TMPDIR}/chunked-pass.$$"
FAILFILE="${MOBISSH_TMPDIR}/chunked-fail.$$"
: > "$PASSFILE"
: > "$FAILFILE"

# grep exits 1 on no match, which is a normal empty roster here, not an error.
roster() { grep -F "  $1 " "$2" | sed -e "s/^  $1 //" || true; }

n=0
for chunk in "${CHUNKS[@]}"; do
  n=$((n + 1))
  read -r -a tests <<< "$chunk"
  out="${MOBISSH_LOGDIR}/integration-chunk-${n}.log"
  log "chunk ${n}/${#CHUNKS[@]}: ${#tests[@]} tests, taking its own lease"
  set +e
  "$LEASE_WRAPPER" -- "$SUBSET" "${tests[@]}" 2>&1 | tee "$out"
  rc=${PIPESTATUS[0]}
  set -e
  # Per-test roster lines from integration-subset.sh: `  + test` / `  ! test`.
  roster '+' "$out" >> "$PASSFILE"
  roster '!' "$out" >> "$FAILFILE"
  # No roster = the run never finished (lease not acquired, killed at timeout, device
  # lost, crash). Subset exit 1 with a roster is just failing tests, judged below.
  if ! grep -q 'SUBSET RESULT' "$out" || (( rc != 0 && rc != 1 )); then
    err "NOT VALIDATED: chunk ${n} did not complete (rc=${rc}: no lease, timeout, or device lost); stopping, chunks ${n}..${#CHUNKS[@]} need a rerun"
    rm -f "$PASSFILE" "$FAILFILE"
    exit 3
  fi
done

VERDICT=0
manifest_verdict "$PASSFILE" "$FAILFILE" || VERDICT=1
rm -f "$PASSFILE" "$FAILFILE"

if [[ "$VERDICT" -ne 0 ]]; then
  echo "! NATIVE INTEGRATION SUITE FAILED — the run does not match the accepted baseline"
  exit 1
fi
echo "+ NATIVE INTEGRATION SUITE PASSED (matches the accepted baseline, ${#CHUNKS[@]} chunks)"
