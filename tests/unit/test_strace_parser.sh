#!/usr/bin/env bash
# Unit tests for shared strace parser (runtime/lib/strace-parser.sh)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_strace_parser.sh"

# Setup: mock environment for the parser
TMPDIR="$(mktemp -d)"
SESSION_ID="test1234"
LOG_FILE="$TMPDIR/test.jsonl"

timestamp() {
  date -u +%Y-%m-%dT%H:%M:%S.%3NZ
}

write_log() {
  printf '%s\n' "$1" >> "$LOG_FILE"
}

# Source the parser
STRACE_EVENT_SOURCE="strace"
STRACE_WRITE_FIFO=""
source "$SCRIPT_DIR/runtime/lib/strace-parser.sh"

# --- Test: basic execve parsing ---
echo "--- basic execve ---"
> "$LOG_FILE"
strace_line_to_event 'execve("/usr/bin/ls", ["ls", "-la"], 0x7ffe8b6c1e60 /* 50 vars */) = 0'
LINE="$(cat "$LOG_FILE")"
assert_contains "type is execve_event" '"type":"execve_event"' "$LINE"
assert_contains "source is strace" '"source":"strace"' "$LINE"
assert_contains "binary is /usr/bin/ls" '"binary":"/usr/bin/ls"' "$LINE"
assert_contains "argv contains ls" '[\"ls\", \"-la\"]' "$LINE"

# --- Test: pid extraction ---
echo "--- pid extraction ---"
> "$LOG_FILE"
strace_line_to_event '[pid 42] execve("/usr/bin/cat", ["cat", "file.txt"], 0x7ffe8b6c1e60 /* 50 vars */) = 0'
LINE="$(cat "$LOG_FILE")"
assert_contains "pid extracted" '"pid":42' "$LINE"
assert_contains "binary is /usr/bin/cat" '"binary":"/usr/bin/cat"' "$LINE"

# --- Test: non-execve lines skipped ---
echo "--- non-execve lines ---"
> "$LOG_FILE"
strace_line_to_event '--- SIGCHLD {si_signo=SIGCHLD} ---'
strace_line_to_event '+++ exited with 0 +++'
strace_line_to_event 'write(1, "hello", 5) = 5'
COUNT="$(wc -l < "$LOG_FILE")"
assert_eq "non-execve lines produce no output" "0" "$COUNT"

# --- Test: custom source ---
echo "--- custom source ---"
> "$LOG_FILE"
STRACE_EVENT_SOURCE="observer"
strace_line_to_event 'execve("/bin/echo", ["echo", "hi"], 0) = 0'
LINE="$(cat "$LOG_FILE")"
assert_contains "custom source is observer" '"source":"observer"' "$LINE"

# --- Test: empty binary skipped ---
echo "--- empty binary skipped ---"
STRACE_EVENT_SOURCE="strace"
> "$LOG_FILE"
strace_line_to_event 'execve("", [], 0) = -1 ENOENT'
COUNT="$(wc -l < "$LOG_FILE")"
assert_eq "empty binary produces no output" "0" "$COUNT"

# --- Test: execveat parsing ---
echo "--- execveat parsing ---"
> "$LOG_FILE"
strace_line_to_event '[pid 77] execveat(AT_FDCWD, "/usr/bin/id", ["id"], 0x7ffd1234 /* 12 vars */, 0) = 0'
LINE="$(cat "$LOG_FILE")"
assert_contains "execveat pid extracted" '"pid":77' "$LINE"
assert_contains "execveat binary is /usr/bin/id" '"binary":"/usr/bin/id"' "$LINE"
assert_contains "execveat argv is id" '[\"id\"]' "$LINE"

# --- Test: argv containing ] inside a quoted argument ---
echo "--- argv with bracket inside string ---"
> "$LOG_FILE"
strace_line_to_event 'execve("/usr/bin/grep", ["grep", "[a-z]", "file"], 0x7ffe1234 /* 20 vars */) = 0'
LINE="$(cat "$LOG_FILE")"
assert_contains "argv preserves bracketed arg and trailing args" '[\"grep\", \"[a-z]\", \"file\"]' "$LINE"

> "$LOG_FILE"
strace_line_to_event 'execveat(3, "/usr/bin/grep", ["grep", "[0-9]", "a"], /* 12 vars */, 0) = 0'
LINE="$(cat "$LOG_FILE")"
assert_contains "execveat argv preserves bracketed arg with /* vars */" '[\"grep\", \"[0-9]\", \"a\"]' "$LINE"

# --- Test: bounded FIFO write when STRACE_WRITE_FIFO=true ---
echo "--- bounded FIFO write ---"
DEAD_FIFO="$TMPDIR/dead-fifo"
mkfifo "$DEAD_FIFO"
rc=0
STRACE_WRITE_FIFO="true" FIFO_PATH="$DEAD_FIFO" FIFO_WRITE_TIMEOUT=1 \
  strace_line_to_event 'execve("/usr/bin/id", ["id"], 0) = 0' || rc=$?
assert_eq "bounded FIFO write times out on readerless FIFO" "124" "$rc"
STRACE_WRITE_FIFO=""

# Cleanup
rm -rf "$TMPDIR"

echo ""
print_results
