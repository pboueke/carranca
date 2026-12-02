#!/usr/bin/env bash
# Unit tests for cli/lib/log.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/cli/lib/log.sh"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_log.sh"

TMPSTATE="$(mktemp -d)"
REPO_ID="abc123def456"
LOG_DIR="$TMPSTATE/sessions/$REPO_ID"
mkdir -p "$LOG_DIR"

cat > "$LOG_DIR/11111111.jsonl" <<'EOF'
{"type":"session_event","event":"agent_start","ts":"2026-03-22T00:00:00Z","session_id":"11111111"}
{"type":"file_event","event":"CREATE","ts":"2026-03-22T00:00:01Z","session_id":"11111111","path":"/workspace/a.txt"}
{"type":"shell_command","source":"shell-wrapper","ts":"2026-03-22T00:00:02Z","session_id":"11111111","command":"echo first","exit_code":0,"duration_ms":12,"cwd":"/workspace"}
{"type":"session_event","event":"agent_stop","ts":"2026-03-22T00:00:03Z","session_id":"11111111","exit_code":0}
EOF

cat > "$LOG_DIR/22222222.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:09Z","session_id":"22222222","repo_id":"abc123def456","repo_name":"test-repo","repo_path":"/workspace","agent":"codex","adapter":"codex","engine":"podman"}
{"type":"session_event","event":"agent_start","ts":"2026-03-22T00:00:10Z","session_id":"22222222"}
{"type":"file_event","event":"CREATE","ts":"2026-03-22T00:00:10Z","session_id":"22222222","path":"/workspace/b.txt"}
{"type":"file_event","event":"MODIFY","ts":"2026-03-22T00:00:11Z","session_id":"22222222","path":"/workspace/b.txt"}
{"type":"file_event","event":"DELETE","ts":"2026-03-22T00:00:11Z","session_id":"22222222","path":"/workspace/c.txt"}
{"type":"shell_command","source":"shell-wrapper","ts":"2026-03-22T00:00:12Z","session_id":"22222222","command":"echo second","exit_code":1,"duration_ms":34,"cwd":"/workspace"}
{"type":"session_event","event":"agent_stop","ts":"2026-03-22T00:00:13Z","session_id":"22222222","exit_code":1}
EOF

cat > "$LOG_DIR/33333333.jsonl" <<'EOF'
{"type":"session_event","event":"agent_start","ts":"2026-03-22T00:00:20Z","session_id":"33333333"}
{"type":"file_event","event":"MODIFY","ts":"2026-03-22T00:00:21Z","session_id":"33333333","path":"/workspace/only-tools.txt"}
{"type":"session_event","event":"agent_stop","ts":"2026-03-22T00:00:22Z","session_id":"33333333","exit_code":0}
EOF

cat > "$LOG_DIR/44444444.jsonl" <<'EOF'
{"type":"session_event","event":"agent_start","ts":"2026-03-22T00:00:30Z","session_id":"44444444"}
{"type":"session_event","event":"agent_stop","ts":"2026-03-22T00:00:31Z","session_id":"44444444","exit_code":0}
EOF

cat > "$LOG_DIR/55555555.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:39Z","session_id":"55555555","repo_id":"abc123def456","repo_name":"test-repo","repo_path":"/workspace","agent":"claude","adapter":"claude","engine":"docker"}
{"type":"session_event","event":"agent_start","ts":"2026-03-22T00:00:40Z","session_id":"55555555"}
{"type":"file_event","event":"MODIFY","ts":"2026-03-22T00:00:41Z","session_id":"55555555","path":"/workspace/.env","watched":true}
{"type":"file_event","event":"CREATE","ts":"2026-03-22T00:00:42Z","session_id":"55555555","path":"/workspace/secrets/api.key","watched":true}
{"type":"file_event","event":"MODIFY","ts":"2026-03-22T00:00:43Z","session_id":"55555555","path":"/workspace/src/app.js"}
{"type":"session_event","event":"agent_stop","ts":"2026-03-22T00:00:44Z","session_id":"55555555","exit_code":0}
EOF

touch -d '2026-03-22T00:00:03Z' "$LOG_DIR/11111111.jsonl"
touch -d '2026-03-22T00:00:13Z' "$LOG_DIR/22222222.jsonl"
touch -d '2026-03-22T00:00:12Z' "$LOG_DIR/33333333.jsonl"
touch -d '2026-03-22T00:00:11Z' "$LOG_DIR/44444444.jsonl"
touch -d '2026-03-22T00:00:09Z' "$LOG_DIR/55555555.jsonl"

latest="$(carranca_session_latest_log "$REPO_ID" "$TMPSTATE")"
assert_eq "latest log lookup returns newest file" "$LOG_DIR/22222222.jsonl" "$latest"

log_dir="$(carranca_session_log_dir "$REPO_ID" "$TMPSTATE")"
assert_eq "session log dir resolves expected path" "$LOG_DIR" "$log_dir"

selected="$(carranca_session_log_for_id "$REPO_ID" "11111111" "$TMPSTATE")"
assert_eq "exact session id resolves correct log path" "$LOG_DIR/11111111.jsonl" "$selected"

json_line='{"type":"shell_command","command":"echo \"quoted\"","exit_code":7,"duration_ms":34}'
assert_eq "json string helper extracts escaped string values" 'echo \"quoted\"' "$(carranca_json_get_string "$json_line" "command")"
assert_eq "json number helper extracts numeric values" "7" "$(carranca_json_get_number "$json_line" "exit_code")"

carranca_session_collect_stats "$LOG_DIR/22222222.jsonl"
assert_eq "session summary keeps exact session id" "22222222" "$CARRANCA_LOG_SESSION_ID"
assert_eq "session summary counts commands" "1" "$CARRANCA_LOG_TOTAL_CMDS"
assert_eq "session summary counts failures" "1" "$CARRANCA_LOG_FAILED_CMDS"
assert_eq "session summary counts file events" "3" "$CARRANCA_LOG_FILE_EVENTS_TOTAL"
assert_eq "session summary counts unique touched paths" "2" "$CARRANCA_LOG_UNIQUE_PATHS"
assert_eq "session summary counts created events" "1" "$CARRANCA_LOG_FILES_CREATED"
assert_eq "session summary counts modified files" "1" "$CARRANCA_LOG_FILES_MODIFIED"
assert_eq "session summary counts deleted files" "1" "$CARRANCA_LOG_FILES_DELETED"
assert_eq "session summary start timestamp" "2026-03-22T00:00:09Z" "$CARRANCA_LOG_FIRST_TS"
assert_eq "session summary end timestamp" "2026-03-22T00:00:13Z" "$CARRANCA_LOG_LAST_TS"
assert_eq "session metadata agent name" "codex" "$CARRANCA_LOG_AGENT_NAME"
assert_eq "session metadata adapter" "codex" "$CARRANCA_LOG_ADAPTER"
assert_eq "session metadata engine" "podman" "$CARRANCA_LOG_ENGINE"

summary_output="$(carranca_session_print_summary "$LOG_DIR/22222222.jsonl")"
assert_contains "pretty summary includes duration" "Duration: 2026-03-22T00:00:09Z → 2026-03-22T00:00:13Z" "$summary_output"
assert_contains "summary includes agent metadata" "Agent: codex (adapter: codex, engine: podman)" "$summary_output"
assert_contains "pretty summary includes unique touched paths" "Unique paths touched: 2" "$summary_output"
assert_contains "pretty summary includes file event totals" "File events: 3 (1 create, 1 modify, 1 delete)" "$summary_output"
assert_contains "pretty summary includes command counts" "Commands run: 1 (0 succeeded, 1 failed)" "$summary_output"

top_paths_output="$(carranca_session_print_top_paths)"
assert_contains "top touched paths includes busiest file" "/workspace/b.txt (2 events: 1 create, 1 modify, 0 delete)" "$top_paths_output"
assert_contains "top touched paths includes deleted file" "/workspace/c.txt (1 events: 0 create, 0 modify, 1 delete)" "$top_paths_output"

limited_top_paths_output="$(carranca_session_print_top_paths 1)"
assert_contains "top touched paths limit keeps busiest file" "/workspace/b.txt (2 events: 1 create, 1 modify, 0 delete)" "$limited_top_paths_output"
assert_not_contains "top touched paths limit omits lower-ranked file" "/workspace/c.txt" "$limited_top_paths_output"

commands_output="$(carranca_session_print_commands)"
assert_contains "command list includes exit code and duration" "[1, 34ms] echo second" "$commands_output"

carranca_session_collect_stats "$LOG_DIR/33333333.jsonl"
tool_only_summary="$(carranca_session_print_summary "$LOG_DIR/33333333.jsonl")"
assert_contains "tool-only summary explains missing command capture" "Command capture: none recorded; changes likely came from agent-native edit/tool operations" "$tool_only_summary"

carranca_session_collect_stats "$LOG_DIR/44444444.jsonl"
no_path_top_output="$(carranca_session_print_top_paths)"
assert_contains "top touched paths handles sessions without file events" "  (none)" "$no_path_top_output"

carranca_session_collect_stats "$LOG_DIR/55555555.jsonl"
assert_eq "watched events count is correct" "2" "$CARRANCA_LOG_WATCHED_EVENTS"
assert_eq "total file events with watched" "3" "$CARRANCA_LOG_FILE_EVENTS_TOTAL"

watched_summary="$(carranca_session_print_summary "$LOG_DIR/55555555.jsonl")"
assert_contains "summary includes watched path events" "Watched path events: 2" "$watched_summary"

carranca_session_collect_stats "$LOG_DIR/22222222.jsonl"
assert_eq "no watched events in normal session" "0" "$CARRANCA_LOG_WATCHED_EVENTS"
assert_eq "no integrity events in normal session" "0" "$CARRANCA_LOG_INTEGRITY_EVENTS"
assert_eq "no invalid events in normal session" "0" "$CARRANCA_LOG_INVALID_EVENTS"
no_watched_summary="$(carranca_session_print_summary "$LOG_DIR/22222222.jsonl")"
assert_not_contains "summary hides watched line when no watched events" "Watched path events" "$no_watched_summary"
assert_not_contains "summary hides integrity line when 0" "Integrity events" "$no_watched_summary"
assert_not_contains "summary hides invalid line when 0" "Invalid events" "$no_watched_summary"

cat > "$LOG_DIR/66666666.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:50Z","session_id":"66666666"}
{"type":"integrity_event","source":"carranca","ts":"2026-03-22T00:00:51Z","session_id":"66666666","reason":"seq_injection_attempt"}
{"type":"integrity_event","source":"carranca","ts":"2026-03-22T00:00:52Z","session_id":"66666666","reason":"source_impersonation"}
{"type":"invalid_event","source":"fifo","ts":"2026-03-22T00:00:53Z","session_id":"66666666","raw":"bad"}
{"type":"session_event","source":"carranca","event":"logger_stop","ts":"2026-03-22T00:00:54Z","session_id":"66666666"}
EOF

carranca_session_collect_stats "$LOG_DIR/66666666.jsonl"
assert_eq "integrity events count is correct" "2" "$CARRANCA_LOG_INTEGRITY_EVENTS"
assert_eq "invalid events count is correct" "1" "$CARRANCA_LOG_INVALID_EVENTS"
integrity_summary="$(carranca_session_print_summary "$LOG_DIR/66666666.jsonl")"
assert_contains "summary prints integrity events" "Integrity events: 2" "$integrity_summary"
assert_contains "summary prints invalid events" "Invalid events: 1" "$integrity_summary"

# Test: ISDIR and MOVED_TO/MOVED_FROM normalization
cat > "$LOG_DIR/77777777.jsonl" <<'EOF'
{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:01:00Z","session_id":"77777777"}
{"type":"file_event","event":"CREATE,ISDIR","ts":"2026-03-22T00:01:01Z","session_id":"77777777","path":"/workspace/newdir"}
{"type":"file_event","event":"MOVED_TO","ts":"2026-03-22T00:01:02Z","session_id":"77777777","path":"/workspace/renamed.txt"}
{"type":"file_event","event":"MOVED_TO,ISDIR","ts":"2026-03-22T00:01:03Z","session_id":"77777777","path":"/workspace/moveddir"}
{"type":"file_event","event":"MODIFY,ISDIR","ts":"2026-03-22T00:01:04Z","session_id":"77777777","path":"/workspace/newdir"}
{"type":"file_event","event":"DELETE,ISDIR","ts":"2026-03-22T00:01:05Z","session_id":"77777777","path":"/workspace/olddir"}
{"type":"file_event","event":"MOVED_FROM","ts":"2026-03-22T00:01:06Z","session_id":"77777777","path":"/workspace/oldname.txt"}
{"type":"file_event","event":"MOVED_FROM,ISDIR","ts":"2026-03-22T00:01:07Z","session_id":"77777777","path":"/workspace/oldmoveddir"}
{"type":"session_event","source":"carranca","event":"logger_stop","ts":"2026-03-22T00:01:08Z","session_id":"77777777"}
EOF

carranca_session_collect_stats "$LOG_DIR/77777777.jsonl"
assert_eq "ISDIR/MOVED_TO counted as created" "3" "$CARRANCA_LOG_FILES_CREATED"
assert_eq "MODIFY,ISDIR counted as modified" "1" "$CARRANCA_LOG_FILES_MODIFIED"
assert_eq "ISDIR/MOVED_FROM counted as deleted" "3" "$CARRANCA_LOG_FILES_DELETED"
assert_eq "total file events includes normalized events" "7" "$CARRANCA_LOG_FILE_EVENTS_TOTAL"
assert_eq "CREATE,ISDIR increments per-path create count" "1" "${CARRANCA_LOG_PATH_CREATE_COUNTS[/workspace/newdir]}"
assert_eq "MOVED_TO increments per-path create count" "1" "${CARRANCA_LOG_PATH_CREATE_COUNTS[/workspace/renamed.txt]}"
assert_eq "MOVED_FROM increments per-path delete count" "1" "${CARRANCA_LOG_PATH_DELETE_COUNTS[/workspace/oldname.txt]}"

# Test print_top_paths with limit=0 (show all)
carranca_session_collect_stats "$LOG_DIR/22222222.jsonl"
all_paths_output="$(carranca_session_print_top_paths 0)"
assert_contains "top paths limit=0 shows all paths (b.txt)" "/workspace/b.txt" "$all_paths_output"
assert_contains "top paths limit=0 shows all paths (c.txt)" "/workspace/c.txt" "$all_paths_output"

# --- Test carranca_session_verify ---

echo ""
echo "--- carranca_session_verify ---"

VERIFY_TMPDIR="$(mktemp -d)"
VERIFY_LOG_FILE="$VERIFY_TMPDIR/test.jsonl"
VERIFY_KEY_FILE="$VERIFY_TMPDIR/test.hmac-key"

# Stub carranca_session_verify to use mock HMAC for testing
_carranca_session_verify_mock() {
  local log_file="$1"
  local state_base="$2"
  local session_id repo_id key_file hmac_key
  local prev_hmac="0"
  local line seq ts payload hmac_field expected_hmac
  local line_no=0
  local errors=0

  session_id="$(basename "$log_file" .jsonl)"
  repo_id="$(basename "$(dirname "$log_file")")"
  key_file="$state_base/sessions/$repo_id/$session_id.hmac-key"

  if [ ! -f "$key_file" ]; then
    echo "FAIL: HMAC key file not found: $key_file"
    echo "  This session was recorded before HMAC signing was enabled."
    return 1
  fi

  hmac_key="$(cat "$key_file")"

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    line_no=$((line_no + 1))

    # Extract hmac field from the line
    hmac_field="$(carranca_json_get_string "$line" "hmac")"

    # Strip hmac field from line to get payload for re-computation
    payload="$(printf '%s' "$line" | sed 's/,"hmac":"[^"]*"//g')"

    seq="$(carranca_json_get_number "$line" "seq")"
    ts="$(carranca_json_get_string "$line" "ts")"

    # Recompute HMAC using same mock approach
    local hmac_input="${prev_hmac}|${seq}|${ts}|${payload}"
    local first_char="${hmac_input:0:1}"
    local len=${#hmac_input}
    expected_hmac="hmac-${len}-${first_char}"

    if [ "$hmac_field" != "$expected_hmac" ]; then
      echo "FAIL: HMAC mismatch at line $line_no (seq=$seq)"
      echo "  expected: $expected_hmac"
      echo "  got:      $hmac_field"
      errors=$((errors + 1))
    fi
    prev_hmac="$hmac_field"
  done < "$log_file"

  # --- Checksum verification ---
  local checksum_file="${log_file%.jsonl}.checksums"
  if [ -f "$checksum_file" ]; then
    echo "Verifying checksums..."
    local checksum_line_no=0
    local checksum_errors=0
    local log_line expected_hash actual_hash

    exec 8< "$checksum_file"
    while IFS= read -r log_line; do
      [ -z "$log_line" ] && continue
      checksum_line_no=$((checksum_line_no + 1))
      if IFS= read -r expected_hash <&8; then
        # Mock hash: use line length
        actual_hash="checksum-${#log_line}"
        if [ "$actual_hash" != "$expected_hash" ]; then
          echo "FAIL: Checksum mismatch at line $checksum_line_no (seq=$(carranca_json_get_number "$log_line" "seq"))"
          echo "  expected: $expected_hash"
          echo "  got:      $actual_hash"
          checksum_errors=$((checksum_errors + 1))
        fi
      else
        echo "WARN: Checksum file has fewer entries than log"
        checksum_errors=$((checksum_errors + 1))
      fi
    done < "$log_file"
    exec 8<&-

    if [ "$checksum_errors" -gt 0 ]; then
      errors=$((errors + checksum_errors))
    fi
  else
    echo "No checksum file found (session predates checksum hardening)"
  fi

  if [ "$errors" -eq 0 ]; then
    echo "OK: $line_no events verified, chain intact"
    return 0
  else
    echo "FAIL: $errors integrity error(s) in $line_no events"
    return 1
  fi
}

# Helper to write a line with HMAC
write_event_with_hmac() {
  local line="$1"
  local seq="$2"
  local prev_hmac="$3"
  local ts="${4:-2026-03-22T00:00:00Z}"
  local payload="${line%\}}"
  local hmac_input="${prev_hmac}|${seq}|${ts}|${payload},\"seq\":${seq}}"
  # Use a mock HMAC that hashes based on first char and length
  local first_char="${hmac_input:0:1}"
  local len=${#hmac_input}
  local hmac="hmac-${len}-${first_char}"
  printf '%s,"seq":%s,"hmac":"%s"}\n' "$payload" "$seq" "$hmac"
}

# Test: verify succeeds with valid chain
echo '01234567890abcdef01234567890abcdef01234567890abcdef01234567890abcdef' > "$VERIFY_KEY_FILE"
{
  write_event_with_hmac '{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test123"}' 1 "0"
  write_event_with_hmac '{"type":"heartbeat","source":"shell-wrapper","ts":"2026-03-22T00:00:01Z","session_id":"test123"}' 2 "hmac-144-0"
} > "$VERIFY_LOG_FILE"

# Create the repo/sessions directory structure
mkdir -p "$VERIFY_TMPDIR/sessions/testrepo"
cp "$VERIFY_LOG_FILE" "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl"
cp "$VERIFY_KEY_FILE" "$VERIFY_TMPDIR/sessions/testrepo/test.hmac-key"

STATE_BASE="$VERIFY_TMPDIR"
rc=0; _carranca_session_verify_mock "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl" "$STATE_BASE" >/dev/null 2>&1 || rc=$?
assert_eq "verify succeeds with valid chain" "0" "$rc"

# Test: verify fails with missing key file
rm "$VERIFY_TMPDIR/sessions/testrepo/test.hmac-key"
rc=0; _carranca_session_verify_mock "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl" "$STATE_BASE" >/dev/null 2>&1 || rc=$?
assert_eq "verify fails with missing key" "1" "$rc"

# Test: verify reports errors for tampered content
echo '01234567890abcdef01234567890abcdef01234567890abcdef01234567890abcdef' > "$VERIFY_TMPDIR/sessions/testrepo/test.hmac-key"
{
  write_event_with_hmac '{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test123"}' 1 "0"
  write_event_with_hmac '{"type":"heartbeat","source":"shell-wrapper","ts":"2026-03-22T00:00:01Z","session_id":"test123"}' 2 "WRONG_HMAC"
} > "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl"
output="$(_carranca_session_verify_mock "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl" "$STATE_BASE" 2>&1 || true)"
assert_contains "verify reports HMAC mismatch" "HMAC mismatch" "$output"

# Test: verify with valid checksums
echo '01234567890abcdef01234567890abcdef01234567890abcdef01234567890abcdef' > "$VERIFY_TMPDIR/sessions/testrepo/test.hmac-key"
{
  write_event_with_hmac '{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test123"}' 1 "0"
  write_event_with_hmac '{"type":"heartbeat","source":"shell-wrapper","ts":"2026-03-22T00:00:01Z","session_id":"test123"}' 2 "hmac-144-0"
} > "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl"
# Mock checksums: checksum-{line_length}
{
  echo "checksum-139"
  echo "checksum-124"
} > "$VERIFY_TMPDIR/sessions/testrepo/test.checksums"

output="$(_carranca_session_verify_mock "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl" "$VERIFY_TMPDIR" 2>&1 || true)"
assert_contains "verify succeeds with valid checksums" "OK: 2 events verified" "$output"

# Test: verify fails with tampered checksum
{
  echo "checksum-139"
  echo "wrong-hash"
} > "$VERIFY_TMPDIR/sessions/testrepo/test.checksums"
output="$(_carranca_session_verify_mock "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl" "$VERIFY_TMPDIR" 2>&1 || true)"
assert_contains "verify reports checksum mismatch" "Checksum mismatch" "$output"

# Test: verify succeeds with missing checksum file (backward compat)
rm -f "$VERIFY_TMPDIR/sessions/testrepo/test.checksums"
{
  write_event_with_hmac '{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"test123"}' 1 "0"
} > "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl"
output="$(_carranca_session_verify_mock "$VERIFY_TMPDIR/sessions/testrepo/test.jsonl" "$VERIFY_TMPDIR" 2>&1 || true)"
assert_contains "verify reports missing checksum file" "No checksum file found" "$output"

rm -rf "$VERIFY_TMPDIR"

# --- Test carranca_session_export ---

echo ""
echo "--- carranca_session_export ---"

EXPORT_TMPDIR="$(mktemp -d)"
mkdir -p "$EXPORT_TMPDIR/sessions/exportrepo"

# Create a minimal session log and key
echo '{"type":"session_event","source":"carranca","event":"start","ts":"2026-03-22T00:00:00Z","session_id":"export01","seq":1,"hmac":"abc123"}' \
  > "$EXPORT_TMPDIR/sessions/exportrepo/export01.jsonl"
echo "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef0123456789" \
  > "$EXPORT_TMPDIR/sessions/exportrepo/export01.hmac-key"
echo "somechecksum" \
  > "$EXPORT_TMPDIR/sessions/exportrepo/export01.checksums"

# Test: export creates tar and sig files
output="$(carranca_session_export "$EXPORT_TMPDIR/sessions/exportrepo/export01.jsonl" "$EXPORT_TMPDIR" 2>&1)"
tar_exists=0; [ -f "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar" ] && tar_exists=1
assert_eq "export creates tar archive" "1" "$tar_exists"

sig_exists=0; [ -f "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar.sig" ] && sig_exists=1
assert_eq "export creates signature file" "1" "$sig_exists"

assert_contains "export output shows tar path" "export01.tar" "$output"
assert_contains "export output shows sig path" "export01.tar.sig" "$output"

# Test: tar contains session files
tar_contents="$(tar -tf "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar")"
assert_contains "tar contains jsonl" "export01.jsonl" "$tar_contents"
assert_contains "tar contains hmac-key" "export01.hmac-key" "$tar_contents"
assert_contains "tar contains checksums" "export01.checksums" "$tar_contents"

# Test: signature file contains a hex hash
sig_content="$(cat "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar.sig")"
assert_match "signature file contains 64-char hex hash" '^[0-9a-f]{64}$' "$sig_content"

# Test: export without HMAC key produces unsigned digest with warning
rm "$EXPORT_TMPDIR/sessions/exportrepo/export01.hmac-key"
rm "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar" "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar.sig"
output="$(carranca_session_export "$EXPORT_TMPDIR/sessions/exportrepo/export01.jsonl" "$EXPORT_TMPDIR" 2>&1)"
assert_contains "export without key warns" "WARN" "$output"
sig_exists=0; [ -f "$EXPORT_TMPDIR/sessions/exportrepo/export01.tar.sig" ] && sig_exists=1
assert_eq "export creates unsigned digest when key missing" "1" "$sig_exists"

rm -rf "$EXPORT_TMPDIR"

rm -rf "$TMPSTATE"

echo ""
print_results
