#!/usr/bin/env bash
# Unit tests for Phase 5.2 — FIFO forgery detection
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_fifo_validation.sh"

# --- Setup: extract functions from logger.sh for testing ---

source "$SCRIPT_DIR/runtime/lib/json.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

LOG_FILE="$TMPDIR/test.jsonl"
SEQ_FILE="$TMPDIR/seq"
SEQ_LOCK="$TMPDIR/seq.lock"
CHECKSUM_FILE="$TMPDIR/test.checksums"
PREV_HMAC_FILE="$TMPDIR/prev-hmac"
PREV_CHECKSUM_FILE="$TMPDIR/prev-checksum"
PREV_FIFO_TS_FILE="$TMPDIR/prev-fifo-ts"
HMAC_KEY="01234567890abcdef01234567890abcdef01234567890abcdef01234567890abcdef"
echo "0" > "$SEQ_FILE"
echo "0" > "$PREV_HMAC_FILE"
: > "$PREV_CHECKSUM_FILE"
: > "$PREV_FIFO_TS_FILE"
SESSION_ID="test1234"

eval "$(sed -n '/^timestamp()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
eval "$(sed -n '/^_ts_to_epoch()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
eval "$(sed -n '/^compute_hmac()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
eval "$(sed -n '/^write_checksum()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
eval "$(sed -n '/^_strip_fifo_injected_fields()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
eval "$(sed -n '/^_constant_time_compare()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
eval "$(sed -n '/^write_log()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

# Set session start to "now"
SESSION_START_TS="$(timestamp)"

eval "$(sed -n '/^_validate_fifo_event()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

reset_state() {
  : > "$LOG_FILE"
  : > "$CHECKSUM_FILE"
  echo "0" > "$SEQ_FILE"
  echo "0" > "$PREV_HMAC_FILE"
  : > "$PREV_CHECKSUM_FILE"
  : > "$PREV_FIFO_TS_FILE"
}

# --- Test: valid event passes without integrity_event ---
echo "--- valid event ---"
reset_state

VALID="{\"type\":\"shell_command\",\"source\":\"shell-wrapper\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"command\":\"ls\"}"
result="$(_validate_fifo_event "$VALID")"
assert_eq "valid event passes through unchanged" "$VALID" "$result"

INTEGRITY_COUNT="$(grep -c 'integrity_event' "$LOG_FILE" 2>/dev/null)" || true
assert_eq "no integrity_event for valid event" "0" "$INTEGRITY_COUNT"

# --- Test: missing required fields ---
echo "--- missing required fields ---"
reset_state

MISSING="{\"command\":\"ls\"}"
_validate_fifo_event "$MISSING" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "missing fields flagged" "missing_required_fields" "$LOG_CONTENT"

# --- Test: future timestamp ---
echo "--- future timestamp ---"
reset_state

FUTURE_TS="2099-01-01T00:00:00Z"
FUTURE="{\"type\":\"shell_command\",\"source\":\"shell-wrapper\",\"ts\":\"$FUTURE_TS\",\"session_id\":\"$SESSION_ID\"}"
_validate_fifo_event "$FUTURE" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "future timestamp flagged" "timestamp_future" "$LOG_CONTENT"

# --- Test: timestamp before session ---
echo "--- timestamp before session ---"
reset_state

PAST_TS="2020-01-01T00:00:00Z"
PAST="{\"type\":\"shell_command\",\"source\":\"shell-wrapper\",\"ts\":\"$PAST_TS\",\"session_id\":\"$SESSION_ID\"}"
_validate_fifo_event "$PAST" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "before-session timestamp flagged" "timestamp_before_session" "$LOG_CONTENT"

# --- Test: seq injection stripped and flagged ---
echo "--- seq injection ---"
reset_state

INJECTED="{\"type\":\"shell_command\",\"source\":\"shell-wrapper\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"seq\":999,\"hmac\":\"fake\"}"
result="$(_validate_fifo_event "$INJECTED")"
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "seq injection flagged" "seq_injection_attempt" "$LOG_CONTENT"
assert_not_contains "seq stripped from result" "\"seq\"" "$result"
assert_not_contains "hmac stripped from result" "\"hmac\"" "$result"

# --- Test: source impersonation ---
echo "--- source impersonation ---"
reset_state

IMPERSONATION="{\"type\":\"execve_event\",\"source\":\"strace\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
_validate_fifo_event "$IMPERSONATION" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "source impersonation flagged" "source_impersonation" "$LOG_CONTENT"

# --- Test: carranca source impersonation ---
echo "--- carranca source impersonation ---"
reset_state

CARRANCA_IMPERSONATION="{\"type\":\"session_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
_validate_fifo_event "$CARRANCA_IMPERSONATION" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "carranca source impersonation flagged" "source_impersonation" "$LOG_CONTENT"

# --- Test: _strip_fifo_injected_fields ---
echo "--- field stripping ---"
INJECTED_LINE="{\"type\":\"shell_command\",\"seq\":42,\"hmac\":\"abc123\",\"data\":\"ok\"}"
STRIPPED="$(_strip_fifo_injected_fields "$INJECTED_LINE")"
assert_not_contains "seq removed" "\"seq\"" "$STRIPPED"
assert_not_contains "hmac removed" "\"hmac\"" "$STRIPPED"
assert_contains "data preserved" "\"data\":\"ok\"" "$STRIPPED"

# --- Test: observer with valid token accepted ---
echo "--- observer with valid token ---"
reset_state
INDEPENDENT_OBSERVER="true"
OBSERVER_TOKEN="secret123"

VALID_OBS="{\"type\":\"execve_event\",\"source\":\"observer\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"_observer_token\":\"secret123\"}"
result="$(_validate_fifo_event "$VALID_OBS")"
INTEGRITY_COUNT="$(grep -c 'integrity_event' "$LOG_FILE" 2>/dev/null)" || true
assert_eq "valid observer token produces no integrity_event" "0" "$INTEGRITY_COUNT"
assert_not_contains "token stripped from output" "_observer_token" "$result"

# --- Test: observer with invalid token flagged ---
echo "--- observer with invalid token ---"
reset_state

FAKE_OBS="{\"type\":\"execve_event\",\"source\":\"observer\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"_observer_token\":\"wrong\"}"
_validate_fifo_event "$FAKE_OBS" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "invalid observer token flagged" "observer_token_invalid" "$LOG_CONTENT"

# --- Test: observer with missing token flagged ---
echo "--- observer with missing token ---"
reset_state

NO_TOK_OBS="{\"type\":\"execve_event\",\"source\":\"observer\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
_validate_fifo_event "$NO_TOK_OBS" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "missing observer token flagged" "observer_token_invalid" "$LOG_CONTENT"

# Reset
INDEPENDENT_OBSERVER=""
OBSERVER_TOKEN=""

# --- Test: timestamp_regression persists across subshell calls ---
echo "--- timestamp regression across subshell calls ---"
reset_state
ORIG_START_TS="$SESSION_START_TS"
SESSION_START_TS="$(date -u -d '120 seconds ago' +%Y-%m-%dT%H:%M:%SZ)"
TS_RECENT="$(date -u -d '10 seconds ago' +%Y-%m-%dT%H:%M:%SZ)"
TS_OLDER="$(date -u -d '60 seconds ago' +%Y-%m-%dT%H:%M:%SZ)"

EV1="{\"type\":\"shell_command\",\"source\":\"shell-wrapper\",\"ts\":\"$TS_RECENT\",\"session_id\":\"$SESSION_ID\",\"command\":\"first\"}"
EV2="{\"type\":\"shell_command\",\"source\":\"shell-wrapper\",\"ts\":\"$TS_OLDER\",\"session_id\":\"$SESSION_ID\",\"command\":\"second\"}"
_validate_fifo_event "$EV1" > /dev/null
_validate_fifo_event "$EV2" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "timestamp regression detected across subshell calls" "timestamp_regression" "$LOG_CONTENT"
SESSION_START_TS="$ORIG_START_TS"

# --- Test: arbitrary unknown source triggers source_impersonation ---
echo "--- arbitrary unknown source ---"
reset_state
UNKNOWN_SRC="{\"type\":\"execve_event\",\"source\":\"kernel\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
_validate_fifo_event "$UNKNOWN_SRC" > /dev/null
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "unknown source kernel flagged as source_impersonation" "source_impersonation" "$LOG_CONTENT"

# --- Test: pre-commit-hook and network-setup allowed on FIFO ---
echo "--- pre-commit-hook and network-setup allowed ---"
reset_state
HOOK_EV="{\"type\":\"policy_event\",\"source\":\"pre-commit-hook\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
NET_EV="{\"type\":\"policy_event\",\"source\":\"network-setup\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
res_hook="$(_validate_fifo_event "$HOOK_EV")"
res_net="$(_validate_fifo_event "$NET_EV")"
assert_eq "pre-commit-hook passes unchanged" "$HOOK_EV" "$res_hook"
assert_eq "network-setup passes unchanged" "$NET_EV" "$res_net"
INTEGRITY_COUNT="$(grep -c 'integrity_event' "$LOG_FILE" 2>/dev/null)" || true
assert_eq "no integrity_event for pre-commit-hook or network-setup" "0" "$INTEGRITY_COUNT"

# --- Test: whitespace-padded seq/hmac stripped cleanly ---
echo "--- whitespace-padded seq/hmac injection ---"
reset_state
WS_INJECT="{\"type\":\"shell_command\",\"source\": \"shell-wrapper\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"seq\": 999,\"hmac\" : \"fake\"}"
res_ws="$(_validate_fifo_event "$WS_INJECT")"
LOG_CONTENT="$(cat "$LOG_FILE")"
assert_contains "whitespace seq injection flagged" "seq_injection_attempt" "$LOG_CONTENT"
assert_not_contains "whitespace seq stripped" "\"seq\"" "$res_ws"
assert_not_contains "whitespace hmac stripped" "\"hmac\"" "$res_ws"
assert_not_contains "whitespace source allowed without impersonation" "source_impersonation" "$LOG_CONTENT"

# --- Cleanup ---
rm -rf "$TMPDIR"

echo ""
print_results
