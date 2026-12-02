#!/usr/bin/env bash
# Unit tests for cli/lib/session.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_session.sh"

FAKEBIN="$(mktemp -d)"
SESSION_ID="a1b2c3d4"

cat > "$FAKEBIN/docker" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "info" ]; then
  exit 0
fi
if [ "$1" = "ps" ] && [ "$2" = "-a" ]; then
  printf '%s\n' "carranca-a1b2c3d4-logger" "carranca-deadbeef-agent"
  exit 0
fi
if [ "$1" = "ps" ]; then
  printf '%s\n' "carranca-a1b2c3d4-logger" "carranca-a1b2c3d4-agent" "carranca-deadbeef-agent" "unrelated"
  exit 0
fi
printf '%s\n' "$*" >> "${TEST_DOCKER_LOG:?}"
exit 0
EOF
chmod +x "$FAKEBIN/docker"

export TEST_DOCKER_LOG="$(mktemp)"
export CARRANCA_CONTAINER_RUNTIME="docker"
export PATH="$FAKEBIN:$PATH"

source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/session.sh"

assert_eq "session prefix uses carranca namespace" "carranca-$SESSION_ID" "$(carranca_session_prefix "$SESSION_ID")"
assert_eq "logger name uses session id" "carranca-$SESSION_ID-logger" "$(carranca_session_logger_name "$SESSION_ID")"
assert_eq "agent name uses session id" "carranca-$SESSION_ID-agent" "$(carranca_session_agent_name "$SESSION_ID")"
assert_eq "fifo volume uses session id" "carranca-$SESSION_ID-fifo" "$(carranca_session_fifo_volume "$SESSION_ID")"
assert_eq "logger image uses session id" "carranca-$SESSION_ID-logger" "$(carranca_session_logger_image "$SESSION_ID")"
assert_eq "agent image uses session id" "carranca-$SESSION_ID-agent" "$(carranca_session_agent_image "$SESSION_ID")"

SESSION_EXISTS_RC=0
carranca_session_exists "$SESSION_ID" || SESSION_EXISTS_RC=$?
assert_eq "session exists checks all containers" "0" "$SESSION_EXISTS_RC"

SESSION_ACTIVE_RC=0
carranca_session_is_active "$SESSION_ID" || SESSION_ACTIVE_RC=$?
assert_eq "session is active when matching running containers exist" "0" "$SESSION_ACTIVE_RC"

GLOBAL_ACTIVE_IDS="$(carranca_session_global_active_ids)"
assert_eq "global active ids are unique and sorted" "$(printf '%s\n' a1b2c3d4 deadbeef)" "$GLOBAL_ACTIVE_IDS"

carranca_session_stop "$SESSION_ID"
STOP_LOG="$(cat "$TEST_DOCKER_LOG")"
# New session_stop enumerates containers by prefix — verify key operations occur
assert_contains "session stop gracefully stops logger" "stop -t 5 carranca-a1b2c3d4-logger" "$STOP_LOG"
assert_contains "session stop force-removes remaining containers" "rm -f carranca-a1b2c3d4-logger" "$STOP_LOG"

# Verify session_stop cleans up temporary session state artifacts when state_dir is passed
TMPSTATE="$(mktemp -d)"
mkdir -p "$TMPSTATE/${SESSION_ID}.carranca-overlay" "$TMPSTATE/${SESSION_ID}-agent1.carranca-overlay"
mkdir -p "$TMPSTATE/deadbeef.carranca-overlay"
: > "$TMPSTATE/${SESSION_ID}.carranca-overlay/stale"
: > "$TMPSTATE/${SESSION_ID}.observer-token"
: > "$TMPSTATE/.${SESSION_ID}.host-timeout"
: > "$TMPSTATE/.${SESSION_ID}.host-logger-lost"
: > "$TMPSTATE/agent-container-id"
: > "$TMPSTATE/agent-host-pid"
: > "$TMPSTATE/${SESSION_ID}.jsonl"
: > "$TMPSTATE/deadbeef.observer-token"
: > "$TMPSTATE/.deadbeef.host-timeout"

carranca_session_stop "$SESSION_ID" "$TMPSTATE"

assert_eq "session_stop removes single-agent overlay dir" "0" "$([ -e "$TMPSTATE/${SESSION_ID}.carranca-overlay" ] && echo 1 || echo 0)"
assert_eq "session_stop removes multi-agent overlay dir" "0" "$([ -e "$TMPSTATE/${SESSION_ID}-agent1.carranca-overlay" ] && echo 1 || echo 0)"
assert_eq "session_stop removes observer token" "0" "$([ -e "$TMPSTATE/${SESSION_ID}.observer-token" ] && echo 1 || echo 0)"
assert_eq "session_stop removes host-timeout marker" "0" "$([ -e "$TMPSTATE/.${SESSION_ID}.host-timeout" ] && echo 1 || echo 0)"
assert_eq "session_stop removes host-logger-lost marker" "0" "$([ -e "$TMPSTATE/.${SESSION_ID}.host-logger-lost" ] && echo 1 || echo 0)"
assert_eq "session_stop removes agent-container-id" "0" "$([ -e "$TMPSTATE/agent-container-id" ] && echo 1 || echo 0)"
assert_eq "session_stop removes agent-host-pid" "0" "$([ -e "$TMPSTATE/agent-host-pid" ] && echo 1 || echo 0)"
assert_eq "session_stop preserves session log jsonl" "1" "$([ -e "$TMPSTATE/${SESSION_ID}.jsonl" ] && echo 1 || echo 0)"
assert_eq "session_stop preserves other session overlay" "1" "$([ -e "$TMPSTATE/deadbeef.carranca-overlay" ] && echo 1 || echo 0)"
assert_eq "session_stop preserves other session observer token" "1" "$([ -e "$TMPSTATE/deadbeef.observer-token" ] && echo 1 || echo 0)"
assert_eq "session_stop preserves other session host-timeout" "1" "$([ -e "$TMPSTATE/.deadbeef.host-timeout" ] && echo 1 || echo 0)"

rm -rf "$TMPSTATE"
rm -rf "$FAKEBIN"
rm -f "$TEST_DOCKER_LOG"

echo ""
print_results
