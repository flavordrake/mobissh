#!/usr/bin/env bash
# Claude Code hook: MobiSSH approval bridge.
# NOTE: the server routes were removed in #1307, so this hook now always emits nothing.
#
# For PermissionRequest:
#   1. Check server for user's default mode (allow/deny)
#   2. If server unreachable, emit nothing (fail closed, #1251)
#   3. If server reachable and clients connected, register gate and poll
#   4. If server reachable but no clients, use the server's explicit decision
#   5. On timeout or any missing/unknown decision, emit nothing
#
# Only an explicit `allow` or `deny` is ever emitted; Claude Code asks the user
# otherwise.
#
# For other events: fire-and-forget notification.
#
# Install: scripts/install-remote-hooks.sh
# Requires: curl, jq, Tailscale access to mobissh.tailbe5094.ts.net
set -euo pipefail

# #1251: OFF unless explicitly enabled. With no phone client subscribed (the
# PWA that answered prompts was retired in #1205) every path below emits
# `allow`, which silently auto-approved every Claude Code permission prompt.
# Off = drain stdin and print nothing, so Claude Code falls back to its normal
# permission flow. Enable with MOBISSH_APPROVAL_BRIDGE=1 or by creating
# ~/.claude/mobissh-approval-bridge.enabled.
if [[ "${MOBISSH_APPROVAL_BRIDGE:-}" != "1" && ! -e "${HOME}/.claude/mobissh-approval-bridge.enabled" ]]; then
  cat >/dev/null
  exit 0
fi

BRIDGE_URL="${MOBISSH_BRIDGE_URL:-https://mobissh.tailbe5094.ts.net}"
INPUT=$(cat)
EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // empty' 2>/dev/null)
if [[ -z "$EVENT" ]]; then
  exit 0
fi

# Include the bare hostname so the client can route notification taps back to
# the matching SSH session (profile.host startsWith hookHost).
HOOK_HOST=$(hostname 2>/dev/null || echo "")
BRIDGE_JSON=$(echo "$INPUT" | jq -c --arg event "$EVENT" --arg host "$HOOK_HOST" '. + {event: $event, hookHost: $host}' 2>/dev/null)
if [[ -z "$BRIDGE_JSON" ]]; then
  exit 0
fi

# Helper: output a hook decision. Fail closed (#1251): only an explicit
# `allow` or `deny` is emitted; anything else prints nothing so Claude Code
# asks the user.
emit_decision() {
  local decision="$1"
  if [[ "$decision" != "allow" && "$decision" != "deny" ]]; then
    return 0
  fi
  jq -nc --arg decision "$decision" '{
    hookSpecificOutput: {
      hookEventName: "PermissionRequest",
      decision: { behavior: $decision }
    }
  }'
}

if [[ "$EVENT" == "PermissionRequest" ]]; then
  # Step 1: Register gate and get server response.
  # `hookVersion=2` selects the poll-based protocol; servers without
  # version detection will ignore the query param and respond with the
  # legacy synchronous shape, which the v2 hook also handles correctly
  # in step 2.
  REG=$(curl -sS --max-time 10 -X POST -H 'Content-Type: application/json' \
    -d "$BRIDGE_JSON" \
    "${BRIDGE_URL}/api/approval-gate?hookVersion=2" 2>/dev/null) || {
    # Server unreachable: no decision, Claude Code asks the user.
    exit 0
  }

  # Step 2: Check if server auto-decided (no clients, or immediate decision)
  AUTO=$(echo "$REG" | jq -r '.decision // empty' 2>/dev/null)
  if [[ -n "$AUTO" ]]; then
    emit_decision "$AUTO"
    exit 0
  fi

  # Step 3: Got a requestId — poll for user's decision
  REQUEST_ID=$(echo "$REG" | jq -r '.requestId // empty' 2>/dev/null)
  if [[ -z "$REQUEST_ID" ]]; then
    exit 0
  fi

  # Step 4: Poll (2s interval, 115s — shorter than server's 120s to avoid race).
  # MOBISSH_BRIDGE_POLL_SECS is a test-only override of the 115s window.
  DEADLINE=$((SECONDS + ${MOBISSH_BRIDGE_POLL_SECS:-115}))
  while [[ $SECONDS -lt $DEADLINE ]]; do
    sleep 2
    POLL=$(curl -sS --max-time 5 \
      "${BRIDGE_URL}/api/approval-poll?id=${REQUEST_ID}" 2>/dev/null) || continue
    STATUS=$(echo "$POLL" | jq -r '.status // "pending"' 2>/dev/null)
    if [[ "$STATUS" != "pending" ]]; then
      DECISION=$(echo "$POLL" | jq -r '.decision // empty' 2>/dev/null)
      emit_decision "$DECISION"
      exit 0
    fi
  done

  # Step 5: Timeout: no decision, Claude Code asks the user.
else
  # Fire-and-forget for non-approval events
  curl -sS --max-time 3 -X POST -H 'Content-Type: application/json' \
    -d "$BRIDGE_JSON" \
    "${BRIDGE_URL}/api/hook" 2>/dev/null || true
fi
