#!/usr/bin/env bash
# Unit tests for timeout enforcement, host supervisor, and exit code 124/71
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_timeout.sh"

# --- Test --timeout arg parsing ---

echo ""
echo "--- --timeout arg parsing ---"

source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/config.sh"
source "$SCRIPT_DIR/cli/lib/runtime.sh"
source "$SCRIPT_DIR/cli/lib/session.sh"
source "$SCRIPT_DIR/cli/lib/lifecycle.sh"

# Test: help shows --timeout
HELP_OUTPUT="$(bash "$SCRIPT_DIR/cli/run.sh" help 2>&1)"
assert_contains "help shows --timeout" "--timeout" "$HELP_OUTPUT"
assert_contains "help shows seconds" "<seconds>" "$HELP_OUTPUT"

# Test: --timeout without value
RC=0
bash "$SCRIPT_DIR/cli/run.sh" --timeout 2>&1 || RC=$?
assert_eq "--timeout without value exits non-zero" "1" "$RC"

# Test: --timeout with non-numeric value
RC=0
bash "$SCRIPT_DIR/cli/run.sh" --timeout abc 2>&1 || RC=$?
assert_eq "--timeout with non-numeric exits non-zero" "1" "$RC"

# Test: --timeout with zero
RC=0
bash "$SCRIPT_DIR/cli/run.sh" --timeout 0 2>&1 || RC=$?
assert_eq "--timeout 0 exits non-zero" "1" "$RC"

# Test: --timeout with negative
RC=0
bash "$SCRIPT_DIR/cli/run.sh" --timeout -5 2>&1 || RC=$?
assert_eq "--timeout negative exits non-zero" "1" "$RC"

# --- Test --timeout + config interaction ---

echo ""
echo "--- timeout config interaction ---"

TMPDIR="$(mktemp -d)"
CONFIG="$TMPDIR/test.yml"

cat > "$CONFIG" <<'EOF'
agents:
  - name: test
    command: "echo hello"
policy:
  max_duration: 600
EOF

CARRANCA_CONFIG_FILE="$CONFIG"
MAX_DURATION="$(carranca_config_get policy.max_duration "$CONFIG")"
assert_eq "config reads max_duration" "600" "$MAX_DURATION"

# Simulate --timeout logic (minimum wins)
CLI_TIMEOUT="300"
if [ -n "$CLI_TIMEOUT" ]; then
  if [ -n "$MAX_DURATION" ] && [ "$MAX_DURATION" -gt 0 ] 2>/dev/null; then
    if [ "$CLI_TIMEOUT" -lt "$MAX_DURATION" ]; then
      MAX_DURATION="$CLI_TIMEOUT"
    fi
  else
    MAX_DURATION="$CLI_TIMEOUT"
  fi
fi
assert_eq "CLI timeout wins when smaller" "300" "$MAX_DURATION"

# When config is smaller
MAX_DURATION="600"
CLI_TIMEOUT="900"
if [ -n "$CLI_TIMEOUT" ]; then
  if [ -n "$MAX_DURATION" ] && [ "$MAX_DURATION" -gt 0 ] 2>/dev/null; then
    if [ "$CLI_TIMEOUT" -lt "$MAX_DURATION" ]; then
      MAX_DURATION="$CLI_TIMEOUT"
    fi
  else
    MAX_DURATION="$CLI_TIMEOUT"
  fi
fi
assert_eq "config wins when smaller" "600" "$MAX_DURATION"

# When config is empty
MAX_DURATION=""
CLI_TIMEOUT="300"
if [ -n "$CLI_TIMEOUT" ]; then
  if [ -n "$MAX_DURATION" ] && [ "$MAX_DURATION" -gt 0 ] 2>/dev/null; then
    if [ "$CLI_TIMEOUT" -lt "$MAX_DURATION" ]; then
      MAX_DURATION="$CLI_TIMEOUT"
    fi
  else
    MAX_DURATION="$CLI_TIMEOUT"
  fi
fi
assert_eq "CLI timeout used when config empty" "300" "$MAX_DURATION"

# --- Test carranca_lifecycle_post_agent timeout & logger-loss detection ---

echo ""
echo "--- carranca_lifecycle_post_agent timeout & spoofing ---"

STATE_DIR="$TMPDIR/state"
mkdir -p "$STATE_DIR"
SESSION_ID="test1234"
LOGGER_NAME="carranca-${SESSION_ID}-logger"
AGENT_CONTAINER_NAME="carranca-${SESSION_ID}-agent"
MOCK_RM_LOG="$TMPDIR/rm.log"
MOCK_LOGGER_RUNNING="true"
MOCK_LOGGER_STATE_FILE="$TMPDIR/logger-running"
printf '%s' "true" > "$MOCK_LOGGER_STATE_FILE"

carranca_runtime_call() {
  local subcmd="${1:-}"
  case "$subcmd" in
    inspect)
      cat "$MOCK_LOGGER_STATE_FILE" 2>/dev/null || true
      return 0
      ;;
    ps)
      return 0
      ;;
    rm)
      printf '%s\n' "$*" >> "$MOCK_RM_LOG"
      return 0
      ;;
  esac
  return 0
}

# 1. Spoofed shell-wrapper timeout policy_event MUST be ignored
cat > "$STATE_DIR/$SESSION_ID.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test1234"}
{"type":"policy_event","source":"shell-wrapper","ts":"2026-03-22T00:05:00Z","session_id":"test1234","policy":"max_duration","action":"timeout","detail":"spoofed"}
{"type":"session_event","source":"carranca","event":"logger_stop","ts":"2026-03-22T00:05:01Z","session_id":"test1234"}
EOF
AGENT_EXIT_CODE=42
carranca_lifecycle_post_agent 2>/dev/null
assert_eq "spoofed shell-wrapper timeout event ignored" "42" "$AGENT_EXIT_CODE"

# 2. carranca-sourced timeout policy_event honored
cat > "$STATE_DIR/$SESSION_ID.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test1234"}
{"type":"policy_event","source":"carranca","ts":"2026-03-22T00:05:00Z","session_id":"test1234","policy":"max_duration","action":"timeout","detail":"session killed after 300s"}
{"type":"session_event","source":"carranca","event":"logger_stop","ts":"2026-03-22T00:05:01Z","session_id":"test1234"}
EOF
AGENT_EXIT_CODE=1
carranca_lifecycle_post_agent 2>/dev/null
assert_eq "carranca-sourced timeout sets exit code 124" "124" "$AGENT_EXIT_CODE"

# 3. Normal log with no marker preserves exit code
cat > "$STATE_DIR/$SESSION_ID.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test1234"}
{"type":"session_event","source":"carranca","event":"logger_stop","ts":"2026-03-22T00:05:00Z","session_id":"test1234"}
EOF
AGENT_EXIT_CODE=42
carranca_lifecycle_post_agent 2>/dev/null
assert_eq "no timeout: exit code preserved" "42" "$AGENT_EXIT_CODE"

# 4. .host-timeout marker sets exit 124 even without log event, and is cleaned up
: > "$STATE_DIR/.${SESSION_ID}.host-timeout"
AGENT_EXIT_CODE=137
carranca_lifecycle_post_agent 2>/dev/null
assert_eq "host-timeout marker sets exit code 124" "124" "$AGENT_EXIT_CODE"
marker_left=0
[ -f "$STATE_DIR/.${SESSION_ID}.host-timeout" ] && marker_left=1
assert_eq "host-timeout marker cleaned up after post_agent" "0" "$marker_left"

# 5. .host-logger-lost marker sets exit 71 (not overridden by timeout) and is cleaned up
: > "$STATE_DIR/.${SESSION_ID}.host-logger-lost"
: > "$STATE_DIR/.${SESSION_ID}.host-timeout"
AGENT_EXIT_CODE=0
carranca_lifecycle_post_agent 2>/dev/null
assert_eq "host-logger-lost marker sets exit code 71" "71" "$AGENT_EXIT_CODE"
lost_left=0
[ -f "$STATE_DIR/.${SESSION_ID}.host-logger-lost" ] && lost_left=1
assert_eq "host-logger-lost marker cleaned up after post_agent" "0" "$lost_left"

# 6. Live logger inspect != true sets exit 71 and is not overridden by carranca timeout
printf '%s' "false" > "$MOCK_LOGGER_STATE_FILE"
cat > "$STATE_DIR/$SESSION_ID.jsonl" <<'EOF'
{"type":"policy_event","source":"carranca","ts":"2026-03-22T00:05:00Z","session_id":"test1234","policy":"max_duration","action":"timeout","detail":"session killed"}
EOF
AGENT_EXIT_CODE=0
carranca_lifecycle_post_agent 2>/dev/null
assert_eq "live logger loss (71) not overridden by timeout" "71" "$AGENT_EXIT_CODE"

# --- Test _carranca_host_supervisor directly ---

echo ""
echo "--- _carranca_host_supervisor ---"

# 7. MAX_DURATION=1 kills agent and writes .host-timeout
rm -f "$MOCK_RM_LOG" "$STATE_DIR/.${SESSION_ID}.host-timeout" "$STATE_DIR/.${SESSION_ID}.host-logger-lost"
printf '%s' "true" > "$MOCK_LOGGER_STATE_FILE"
MAX_DURATION=1
_carranca_host_supervisor &
SUP_PID=$!
SUP_RC=0
wait "$SUP_PID" || SUP_RC=$?
assert_eq "supervisor exits 0 on timeout" "0" "$SUP_RC"
has_timeout_marker=0
[ -f "$STATE_DIR/.${SESSION_ID}.host-timeout" ] && has_timeout_marker=1
assert_eq "supervisor creates .host-timeout marker" "1" "$has_timeout_marker"
has_lost_marker=0
[ -f "$STATE_DIR/.${SESSION_ID}.host-logger-lost" ] && has_lost_marker=1
assert_eq "supervisor does not create .host-logger-lost on timeout" "0" "$has_lost_marker"
rm_log_timeout="$(cat "$MOCK_RM_LOG" 2>/dev/null || true)"
assert_contains "supervisor force-removes agent on timeout" "rm -f $AGENT_CONTAINER_NAME" "$rm_log_timeout"

# 8. Dead logger kills agent and writes .host-logger-lost
rm -f "$MOCK_RM_LOG" "$STATE_DIR/.${SESSION_ID}.host-timeout" "$STATE_DIR/.${SESSION_ID}.host-logger-lost"
printf '%s' "false" > "$MOCK_LOGGER_STATE_FILE"
MAX_DURATION=60
_carranca_host_supervisor &
SUP_PID=$!
SUP_RC=0
wait "$SUP_PID" || SUP_RC=$?
assert_eq "supervisor exits 0 on logger loss" "0" "$SUP_RC"
has_lost_marker=0
[ -f "$STATE_DIR/.${SESSION_ID}.host-logger-lost" ] && has_lost_marker=1
assert_eq "supervisor creates .host-logger-lost marker" "1" "$has_lost_marker"
has_timeout_marker=0
[ -f "$STATE_DIR/.${SESSION_ID}.host-timeout" ] && has_timeout_marker=1
assert_eq "supervisor does not create .host-timeout on logger loss" "0" "$has_timeout_marker"
rm_log_lost="$(cat "$MOCK_RM_LOG" 2>/dev/null || true)"
assert_contains "supervisor force-removes agent on logger loss" "rm -f $AGENT_CONTAINER_NAME" "$rm_log_lost"

# --- Test CARRANCA_CONFIG_FILE overlay in carranca_lifecycle_run_agent ---

echo ""
echo "--- CARRANCA_CONFIG_FILE overlay ---"

WORKSPACE="$TMPDIR/ws"
mkdir -p "$WORKSPACE"
: > "$WORKSPACE/.carranca.yml"
: > "$WORKSPACE/.carranca.ci.yml"
CARRANCA_EMPTY_DIR="$TMPDIR/empty-overlay"
mkdir -p "$CARRANCA_EMPTY_DIR"
FIFO_VOLUME="carranca-${SESSION_ID}-fifo"
AGENT_HOME="/home/carranca"
AGENT_COMMAND="echo ok"
AGENT_IMAGE="carranca-${SESSION_ID}-agent"
MAX_DURATION=""
printf '%s' "true" > "$MOCK_LOGGER_STATE_FILE"

RUN_ARGS_FILE="$TMPDIR/run-args.txt"
carranca_runtime_run() {
  printf '%s\n' "$@" > "$RUN_ARGS_FILE"
  return 0
}

CARRANCA_CONFIG_FILE=".carranca.ci.yml"
carranca_lifecycle_run_agent
run_args_ci="$(cat "$RUN_ARGS_FILE")"
assert_contains "run_agent overlays default .carranca.yml" "/dev/null:/workspace/.carranca.yml:ro" "$run_args_ci"
assert_contains "run_agent overlays alternate CARRANCA_CONFIG_FILE inside workspace" "/dev/null:/workspace/.carranca.ci.yml:ro" "$run_args_ci"

OUTSIDE_CFG="$TMPDIR/outside.yml"
: > "$OUTSIDE_CFG"
CARRANCA_CONFIG_FILE="$OUTSIDE_CFG"
carranca_lifecycle_run_agent
run_args_outside="$(cat "$RUN_ARGS_FILE")"
assert_not_contains "run_agent does not overlay CARRANCA_CONFIG_FILE outside workspace" "outside.yml" "$run_args_outside"

rm -rf "$TMPDIR"

echo ""
print_results
