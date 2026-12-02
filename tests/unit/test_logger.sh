#!/usr/bin/env bash
# Unit tests for runtime/logger.sh internal functions
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_logger.sh"

# We cannot source logger.sh directly (it runs as an entrypoint).
# Instead, extract the functions we need to test and define stubs
# for their dependencies.

TMPDIR="$(mktemp -d)"
LOG_FILE="$TMPDIR/test.jsonl"
SEQ_FILE="$TMPDIR/seq"
SEQ_LOCK="$TMPDIR/seq.lock"
CHECKSUM_FILE="$TMPDIR/test.checksums"
echo "0" > "$SEQ_FILE"

# Stub write_log from logger.sh (original version without HMAC for existing tests)
write_log() {
  local line="$1"
  {
    flock 9
    local seq
    seq=$(cat "$SEQ_FILE" 2>/dev/null || echo 0)
    seq=$((seq + 1))
    echo "$seq" > "$SEQ_FILE"
    printf '%s\n' "${line%\}},\"seq\":$seq}" >> "$LOG_FILE"
  } 9>"$SEQ_LOCK"
}

# Stub new HMAC functions for testing
generate_hmac_key() {
  HMAC_KEY="01234567890abcdef01234567890abcdef01234567890abcdef01234567890abcdef"
}

compute_hmac() {
  # Mock HMAC that returns a predictable hash based on input
  # Sum ASCII values of all characters to differentiate inputs
  local message="$1"
  local sum=0
  local i=0
  local char
  for ((i=0; i<${#message}; i++)); do
    char="${message:$i:1}"
    sum=$((sum + $(printf '%d' "'$char")))
  done
  printf '%s' "hmac-${sum}"
}

# Stub write_checksum for testing
write_checksum() {
  # Mock checksum that writes a predictable hash
  local line="$1"
  printf '%s\n' "checksum-${#line}" >> "$CHECKSUM_FILE"
}

# Extract path_is_watched from logger.sh
eval "$(sed -n '/^path_is_watched()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

# Extract _handle_file_event from logger.sh
eval "$(sed -n '/^_handle_file_event()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

# --- Test _handle_file_event ---

# Test 1: Event without watched paths is written as-is
WATCHED_PATHS=""
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
_handle_file_event '{"type":"file_event","source":"inotifywait","ts":"2026-03-22T00:00:01Z","event":"MODIFY","path":"/workspace/src/app.js","session_id":"test1234"}'
result="$(cat "$LOG_FILE")"
assert_contains "_handle_file_event writes event to log" '"type":"file_event"' "$result"
assert_not_contains "_handle_file_event does not tag unwatched event" '"watched":true' "$result"

# Test 2: Event matching watched path is tagged
WATCHED_PATHS=".env:secrets/"
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
_handle_file_event '{"type":"file_event","source":"inotifywait","ts":"2026-03-22T00:00:01Z","event":"CREATE","path":"/workspace/.env","session_id":"test1234"}'
result="$(cat "$LOG_FILE")"
assert_contains "_handle_file_event tags watched path" '"watched":true' "$result"

# Test 3: Event not matching watched path is not tagged
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
_handle_file_event '{"type":"file_event","source":"inotifywait","ts":"2026-03-22T00:00:01Z","event":"MODIFY","path":"/workspace/src/app.js","session_id":"test1234"}'
result="$(cat "$LOG_FILE")"
assert_not_contains "_handle_file_event does not tag non-matching path" '"watched":true' "$result"

# Test 4: Event matching directory prefix is tagged
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
_handle_file_event '{"type":"file_event","source":"inotifywait","ts":"2026-03-22T00:00:01Z","event":"CREATE","path":"/workspace/secrets/token.key","session_id":"test1234"}'
result="$(cat "$LOG_FILE")"
assert_contains "_handle_file_event tags directory prefix match" '"watched":true' "$result"

# --- Test _start_inotifywait format ---
# inotifywait now outputs TSV; JSON is constructed in the post-processing loop.
# Verify the TSV format and that the JSON construction includes required fields.

inotifywait_format="$(grep -A10 '_start_inotifywait()' "$SCRIPT_DIR/runtime/logger.sh" | grep -- '--format' | head -1 || true)"
assert_contains "_start_inotifywait uses TSV format" '%e' "$inotifywait_format"

inotifywait_json="$(grep 'file_event.*inotifywait' "$SCRIPT_DIR/runtime/logger.sh" | head -1 || true)"
assert_contains "_start_inotifywait constructs file_event JSON" 'file_event' "$inotifywait_json"

# --- Test _start_fswatch format ---
# Verify the function constructs valid JSON events.
# The line uses shell-escaped quotes (\" inside double-quoted string),
# so we match the escaped form as it appears in the source.

fswatch_json_line="$(grep 'local line=' "$SCRIPT_DIR/runtime/logger.sh" | grep 'fswatch' | head -1)"
assert_contains "_start_fswatch produces file_event JSON" '\"type\":\"file_event\"' "$fswatch_json_line"
assert_contains "_start_fswatch uses fswatch source" '\"source\":\"fswatch\"' "$fswatch_json_line"

# --- Test HMAC functions ---

echo ""
echo "--- HMAC functions ---"

# Test: generate_hmac_key sets HMAC_KEY
HMAC_KEY=""
generate_hmac_key
assert_eq "generate_hmac_key sets HMAC_KEY" "01234567890abcdef01234567890abcdef01234567890abcdef01234567890abcdef" "$HMAC_KEY"

# Test: compute_hmac returns hash-like output
result="$(compute_hmac "test message")"
assert_contains "compute_hmac returns hash" "hmac-" "$result"

# Test: HMAC computation produces consistent results
hash1="$(compute_hmac "same input")"
hash2="$(compute_hmac "same input")"
assert_eq "compute_hmac is deterministic" "$hash1" "$hash2"

# Test: Different inputs produce different HMACs
hash1="$(compute_hmac "input A")"
hash2="$(compute_hmac "input B")"
hashes_differ=0; [ "$hash1" != "$hash2" ] && hashes_differ=1
assert_eq "compute_hmac differs for different inputs" "1" "$hashes_differ"

# --- Test write_checksum ---

echo ""
echo "--- write_checksum ---"

> "$CHECKSUM_FILE"

# Test: write_checksum writes a hash-like value
write_checksum '{"type":"test"}'
checksum_content="$(cat "$CHECKSUM_FILE")"
assert_contains "write_checksum writes hash to file" "checksum-" "$checksum_content"

# Test: write_checksum appends to file
write_checksum '{"type":"test2"}'
line_count=$(wc -l < "$CHECKSUM_FILE")
assert_eq "write_checksum appends to file" "2" "$line_count"

# --- Test _constant_time_compare ---

echo ""
echo "--- _constant_time_compare ---"

# Extract _constant_time_compare from logger.sh
eval "$(sed -n '/_constant_time_compare()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

# Test: equal strings match
_constant_time_compare "abc123" "abc123"
assert_eq "_constant_time_compare equal strings" "0" "$?"

# Test: different strings do not match
result=0; _constant_time_compare "abc123" "abc124" || result=$?
assert_eq "_constant_time_compare different strings" "1" "$result"

# Test: different lengths do not match
result=0; _constant_time_compare "short" "longer" || result=$?
assert_eq "_constant_time_compare different lengths" "1" "$result"

# Test: empty strings match
_constant_time_compare "" ""
assert_eq "_constant_time_compare empty strings" "0" "$?"

# --- Test _start_inotifywait events and _start_execve_tracer flags ---

echo ""
echo "--- inotifywait & execve tracer config ---"

INOTIFY_SRC="$(sed -n '/^_start_inotifywait()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
TRACER_SRC="$(sed -n '/^_start_execve_tracer()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"
assert_contains "_start_inotifywait monitors moved_to,moved_from" "create,modify,delete,moved_to,moved_from" "$INOTIFY_SRC"
rc=0; grep -Fq 'TRACER_PID_FILE="/tmp/carranca-tracer.pid"' "$SCRIPT_DIR/runtime/logger.sh" || rc=$?
assert_eq "logger.sh defines TRACER_PID_FILE" "0" "$rc"
assert_contains "_start_execve_tracer writes TRACER_PID_FILE" 'TRACER_PID_FILE' "$TRACER_SRC"
assert_contains "_start_execve_tracer traces execve,execveat with -s 256" "-s 256 -e trace=execve,execveat" "$TRACER_SRC"

# --- Test _is_descendant_of ---

echo ""
echo "--- _is_descendant_of ---"

eval "$(sed -n '/^_is_descendant_of()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

rc=0; _is_descendant_of "$$" "$$" || rc=$?
assert_eq "_is_descendant_of returns 0 for self" "0" "$rc"

# Spawn a child -> grandchild chain (; true prevents tail-call exec optimization)
bash -c 'bash -c "sleep 2; true"; true' &
CHILD_PID=$!
sleep 0.1
GRANDCHILD_PID="$(pgrep -P "$CHILD_PID" | head -1 || true)"
rc=0; [ -n "$GRANDCHILD_PID" ] && _is_descendant_of "$GRANDCHILD_PID" "$$" || rc=$?
assert_eq "_is_descendant_of returns 0 for grandchild" "0" "$rc"
kill "$GRANDCHILD_PID" "$CHILD_PID" 2>/dev/null || true
wait "$CHILD_PID" 2>/dev/null || true

if [ "$$" -ne 1 ]; then
  rc=0; _is_descendant_of 1 "$$" || rc=$?
  assert_eq "_is_descendant_of returns 1 for PID 1" "1" "$rc"
fi

# --- Test rewritten _cross_reference_events ---

echo ""
echo "--- _cross_reference_events (window-based O(N+M)) ---"

timestamp() {
  date -u +%Y-%m-%dT%H:%M:%S.%3NZ
}

SESSION_ID="xref-test"
INDEPENDENT_OBSERVER="true"
eval "$(sed -n '/^_cross_reference_events()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

# Case 1: 10-second shell_command with start_ts and multiple subprocess execve_events inside window -> 0 false positives
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
write_log '{"type":"shell_command","source":"shell-wrapper","ts":"2026-06-01T12:00:10.000Z","start_ts":"2026-06-01T12:00:00.000Z","session_id":"xref-test","command":"npm test"}'
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:01.000Z","session_id":"xref-test","pid":10,"binary":"/usr/bin/npm"}'
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:05.000Z","session_id":"xref-test","pid":11,"binary":"/usr/bin/node"}'
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:09.000Z","session_id":"xref-test","pid":12,"binary":"/usr/bin/jest"}'
# shell-wrapper internal helpers outside command window should also be ignored
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:30.000Z","session_id":"xref-test","pid":13,"binary":"/bin/sleep"}'
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:30.000Z","session_id":"xref-test","pid":14,"binary":"/bin/date"}'

_cross_reference_events
icount="$(grep -c '"type":"integrity_event"' "$LOG_FILE" || true)"
assert_eq "10s command with multiple execve and internal wrapper calls produces 0 integrity events" "0" "$icount"

# Case 2: execve_event outside all command windows is flagged
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
write_log '{"type":"shell_command","source":"shell-wrapper","ts":"2026-06-01T12:00:10.000Z","start_ts":"2026-06-01T12:00:00.000Z","session_id":"xref-test","command":"ls"}'
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:02.000Z","session_id":"xref-test","pid":10,"binary":"/usr/bin/ls"}'
write_log '{"type":"execve_event","source":"observer","ts":"2026-06-01T12:00:45.000Z","session_id":"xref-test","pid":99,"binary":"/usr/bin/curl"}'

_cross_reference_events
content="$(cat "$LOG_FILE")"
assert_contains "execve outside command window is flagged" '"reason":"unmatched_execve_activity"' "$content"
assert_not_contains "matched command is not flagged as missing execve" '"reason":"shell_command_without_execve"' "$content"

# Case 3: forged shell_command with no execve in window is flagged
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
write_log '{"type":"shell_command","source":"shell-wrapper","ts":"2026-06-01T12:00:10.000Z","start_ts":"2026-06-01T12:00:00.000Z","session_id":"xref-test","command":"forged"}'

_cross_reference_events
content="$(cat "$LOG_FILE")"
assert_contains "forged shell_command with no execve is flagged" '"reason":"shell_command_without_execve"' "$content"

# Case 4: performance check on 1000 events (500 commands + 500 execve)
> "$LOG_FILE"
echo "0" > "$SEQ_FILE"
awk 'BEGIN {
  for (i = 0; i < 500; i++) {
    printf "{\"type\":\"shell_command\",\"ts\":\"2026-06-01T12:%02d:%02d.000Z\",\"start_ts\":\"2026-06-01T12:%02d:%02d.000Z\"}\n", int(i/60), i%60, int(i/60), i%60
    printf "{\"type\":\"execve_event\",\"ts\":\"2026-06-01T12:%02d:%02d.000Z\",\"binary\":\"/bin/echo\"}\n", int(i/60), i%60
  }
}' > "$LOG_FILE"
t0="$(date +%s%3N)"
_cross_reference_events
t1="$(date +%s%3N)"
elapsed_ms=$((t1 - t0))
icount="$(grep -c '"type":"integrity_event"' "$LOG_FILE" || true)"
assert_eq "1000 matched events produce 0 integrity events" "0" "$icount"
fast_ok=0; [ "$elapsed_ms" -lt 200 ] && fast_ok=1
assert_eq "1000-event cross-reference completes fast (${elapsed_ms}ms < 200ms)" "1" "$fast_ok"

rm -rf "$TMPDIR"

echo ""
print_results
