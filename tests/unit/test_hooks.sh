#!/usr/bin/env bash
# Unit tests for git hooks and badge update logic
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_hooks.sh"

# --- Verify hook files exist and are executable ---

is_exec=0; [ -x "$SCRIPT_DIR/.githooks/pre-commit" ] && is_exec=1
assert_eq "pre-commit hook exists and is executable" "1" "$is_exec"

is_exec=0; [ -x "$SCRIPT_DIR/.githooks/update-badges.sh" ] && is_exec=1
assert_eq "update-badges.sh exists and is executable" "1" "$is_exec"

# --- Verify pre-commit hook calls make check ---

PRECOMMIT_SRC="$(cat "$SCRIPT_DIR/.githooks/pre-commit")"
assert_contains "pre-commit runs make check" "make check" "$PRECOMMIT_SRC"

# --- Verify pre-commit calls update-badges.sh ---

assert_contains "pre-commit calls update-badges.sh" "update-badges.sh" "$PRECOMMIT_SRC"

# --- Verify pre-commit stages README on badge change ---

assert_contains "pre-commit stages README.md" "git add README.md" "$PRECOMMIT_SRC"

# --- Test update-badges.sh with synthetic data ---

TMPDIR="$(mktemp -d)"

# Create a mock project structure
mkdir -p "$TMPDIR/tests"
cat > "$TMPDIR/README.md" <<'EOF'
# Test Project

![tests: 0/0 passed](https://img.shields.io/badge/tests-0%2F0_passed-red)

Content here.
EOF

# All tests passing
cat > "$TMPDIR/tests/.results.json" <<'EOF'
{"tests_passed":52,"tests_total":52,"tests_failed":0,"suites_passed":5,"suites_failed":0,"suites_skipped":0}
EOF

mkdir -p "$TMPDIR/.githooks"
cp "$SCRIPT_DIR/.githooks/update-badges.sh" "$TMPDIR/.githooks/update-badges.sh"
chmod +x "$TMPDIR/.githooks/update-badges.sh"

bash "$TMPDIR/.githooks/update-badges.sh" >/dev/null 2>&1

UPDATED_README="$(cat "$TMPDIR/README.md")"

# Verify badge was updated
assert_contains "badge shows 52/52" "52/52 passed" "$UPDATED_README"
assert_contains "badge shows brightgreen for tests" "tests-52%2F52_passed-brightgreen" "$UPDATED_README"

# Verify non-badge content preserved
assert_contains "non-badge content preserved" "Content here." "$UPDATED_README"
assert_contains "title preserved" "# Test Project" "$UPDATED_README"

# --- Test badge color logic: failing tests ---

cat > "$TMPDIR/tests/.results.json" <<'EOF'
{"tests_passed":48,"tests_total":52,"tests_failed":4,"suites_passed":4,"suites_failed":1,"suites_skipped":0}
EOF

bash "$TMPDIR/.githooks/update-badges.sh" >/dev/null 2>&1

FAIL_README="$(cat "$TMPDIR/README.md")"
assert_contains "failing tests badge is red" "tests-48%2F52_passed-red" "$FAIL_README"

# --- Test version badge with HTML format ---

cat > "$TMPDIR/README.md" <<'EOF'
<div align="center">
  <p>
    <img src="https://img.shields.io/badge/version-0.1.0-blue" alt="version: 0.1.0" />
    <img src="https://img.shields.io/badge/tests-0%2F0_passed-red" alt="tests: 0/0 passed" />
  </p>
</div>
EOF

mkdir -p "$TMPDIR/doc"
cat > "$TMPDIR/doc/CHANGELOG.md" <<'EOF'
# Changelog

## 2.5.0

- feat: something new
EOF

cat > "$TMPDIR/tests/.results.json" <<'EOF'
{"tests_passed":30,"tests_total":30,"tests_failed":0,"suites_passed":3,"suites_failed":0,"suites_skipped":0}
EOF

HTML_OUT="$(bash "$TMPDIR/.githooks/update-badges.sh" 2>&1)"
HTML_README="$(cat "$TMPDIR/README.md")"
assert_contains "html: version badge updated to 2.5.0" "version-2.5.0-blue" "$HTML_README"
assert_contains "html: version alt text updated" 'alt="version: 2.5.0"' "$HTML_README"
assert_contains "html: test badge updated" "tests-30%2F30_passed-brightgreen" "$HTML_README"
assert_contains "html: badges updated message" "badges updated" "$HTML_OUT"

# Run again — should report already up to date
HTML_OUT2="$(bash "$TMPDIR/.githooks/update-badges.sh" 2>&1)"
assert_contains "html: badges already up to date on re-run" "already up to date" "$HTML_OUT2"

# --- Test version badge with markdown format ---

cat > "$TMPDIR/README.md" <<'EOF'
# Test

![version: 0.1.0](https://img.shields.io/badge/version-0.1.0-blue)
![tests: 0/0 passed](https://img.shields.io/badge/tests-0%2F0_passed-red)

Content here.
EOF

MD_OUT="$(bash "$TMPDIR/.githooks/update-badges.sh" 2>&1)"
MD_README="$(cat "$TMPDIR/README.md")"
assert_contains "md: version badge updated to 2.5.0" "version-2.5.0-blue" "$MD_README"
assert_contains "md: test badge updated" "tests-30%2F30_passed-brightgreen" "$MD_README"
assert_contains "md: non-badge content preserved" "Content here." "$MD_README"

# --- Test version-only update (no .results.json) ---

rm -f "$TMPDIR/tests/.results.json"
cat > "$TMPDIR/README.md" <<'EOF'
<div align="center">
  <p>
    <img src="https://img.shields.io/badge/version-0.1.0-blue" alt="version: 0.1.0" />
  </p>
</div>
EOF

VONLY_OUT="$(bash "$TMPDIR/.githooks/update-badges.sh" 2>&1)"
VONLY_README="$(cat "$TMPDIR/README.md")"
assert_contains "version-only: badge updated" "version-2.5.0-blue" "$VONLY_README"
assert_contains "version-only: badges updated message" "badges updated" "$VONLY_OUT"

# --- Test version extracted from different changelog versions ---

cat > "$TMPDIR/doc/CHANGELOG.md" <<'EOF'
# Changelog

## 1.0.0

- first stable release

## 0.9.0

- beta
EOF

cat > "$TMPDIR/README.md" <<'EOF'
<div align="center">
  <p>
    <img src="https://img.shields.io/badge/version-0.9.0-blue" alt="version: 0.9.0" />
  </p>
</div>
EOF

bash "$TMPDIR/.githooks/update-badges.sh" >/dev/null 2>&1
MULTI_README="$(cat "$TMPDIR/README.md")"
assert_contains "multi-version: picks first (latest) version" "version-1.0.0-blue" "$MULTI_README"

# --- Test no changelog — skips version, still updates test badges ---

rm -f "$TMPDIR/doc/CHANGELOG.md"
cat > "$TMPDIR/tests/.results.json" <<'EOF'
{"tests_passed":10,"tests_total":10,"tests_failed":0,"suites_passed":1,"suites_failed":0,"suites_skipped":0}
EOF

cat > "$TMPDIR/README.md" <<'EOF'
# Test

![tests: 0/0 passed](https://img.shields.io/badge/tests-0%2F0_passed-red)
EOF

NOCL_OUT="$(bash "$TMPDIR/.githooks/update-badges.sh" 2>&1)"
NOCL_README="$(cat "$TMPDIR/README.md")"
assert_contains "no-changelog: test badge still updated" "10/10 passed" "$NOCL_README"

# --- Test no results and no changelog — skips entirely ---

rm -f "$TMPDIR/tests/.results.json"
rm -f "$TMPDIR/doc/CHANGELOG.md"
SKIP_OUT="$(bash "$TMPDIR/.githooks/update-badges.sh" 2>&1)"
assert_contains "no-data: skipping message" "skipping" "$SKIP_OUT"

# Cleanup
rm -rf "$TMPDIR"

# --- Verify run_tests.sh records suite/test counts cleanly without fake grep coverage ---

RUNNER_SRC="$(cat "$SCRIPT_DIR/tests/run_tests.sh")"
assert_contains "test runner writes suite counts to .results.json" '\"suites_passed\":$SUITES_PASS' "$RUNNER_SRC"
no_fake_cov=1; grep -q 'COVERAGE_PCT' "$SCRIPT_DIR/tests/run_tests.sh" && no_fake_cov=0
assert_eq "test runner does not use fake COVERAGE_PCT" "1" "$no_fake_cov"

# --- Test runtime/hooks/pre-commit behavior ---

echo ""
echo "--- runtime/hooks/pre-commit ---"

HOOK_SCRIPT="$SCRIPT_DIR/runtime/hooks/pre-commit"
HOOK_TMP="$(mktemp -d)"
REPO_DIR="$HOOK_TMP/repo"
mkdir -p "$REPO_DIR"
git -C "$REPO_DIR" init -q
git -C "$REPO_DIR" config user.email "test@example.com"
git -C "$REPO_DIR" config user.name "Test"

# Test 1: filenames with quotes & spaces emit valid JSON + comma-space list
HOOK_FIFO="$HOOK_TMP/fifo1"
mkfifo "$HOOK_FIFO"
HOOK_OUT="$HOOK_TMP/out1.jsonl"
cat "$HOOK_FIFO" > "$HOOK_OUT" &
CAT_PID=$!

touch "$REPO_DIR/bad\"name.py" "$REPO_DIR/second file.py"
git -C "$REPO_DIR" add "bad\"name.py" "second file.py"

rc=0
(
  cd "$REPO_DIR"
  FIFO_PATH="$HOOK_FIFO" SESSION_ID="hook-test" POLICY_DOCS_BEFORE_CODE="enforce" bash "$HOOK_SCRIPT" >/dev/null 2>&1
) || rc=$?
sleep 0.1
kill "$CAT_PID" 2>/dev/null || true
wait "$CAT_PID" 2>/dev/null || true

assert_eq "pre-commit blocks code with quotes/spaces without docs" "1" "$rc"
EVENT_LINE="$(cat "$HOOK_OUT")"
assert_contains "pre-commit escapes double quotes in JSON detail" 'bad\"name.py' "$EVENT_LINE"
assert_contains "pre-commit formats list with comma and space" 'bad\"name.py, second file.py' "$EVENT_LINE"
if command -v python3 >/dev/null 2>&1; then
  json_ok=0
  printf '%s' "$EVENT_LINE" | python3 -m json.tool >/dev/null 2>&1 || json_ok=$?
  assert_eq "pre-commit emits valid JSON for quoted filename" "0" "$json_ok"
fi

# Test 2: nested docs path (src/docs/guide.md) satisfies docs_before_code
git -C "$REPO_DIR" reset -q
mkdir -p "$REPO_DIR/src/docs"
touch "$REPO_DIR/src/docs/guide.md"
git -C "$REPO_DIR" add "bad\"name.py" "src/docs/guide.md"
rc=0
(
  cd "$REPO_DIR"
  FIFO_PATH="/nonexistent" POLICY_DOCS_BEFORE_CODE="enforce" bash "$HOOK_SCRIPT" >/dev/null 2>&1
) || rc=$?
assert_eq "pre-commit matches nested src/docs/ path" "0" "$rc"

# Test 3: nested test path (src/tests/foo.py) satisfies tests_before_impl
git -C "$REPO_DIR" reset -q
mkdir -p "$REPO_DIR/src/tests"
touch "$REPO_DIR/src/app.py" "$REPO_DIR/src/tests/foo.py"
git -C "$REPO_DIR" add "src/app.py" "src/tests/foo.py"
rc=0
(
  cd "$REPO_DIR"
  FIFO_PATH="/nonexistent" POLICY_TESTS_BEFORE_IMPL="enforce" bash "$HOOK_SCRIPT" >/dev/null 2>&1
) || rc=$?
assert_eq "pre-commit matches nested src/tests/ path" "0" "$rc"

# Test 4: nested src/test_foo.py satisfies tests_before_impl
git -C "$REPO_DIR" reset -q
touch "$REPO_DIR/src/test_foo.py"
git -C "$REPO_DIR" add "src/app.py" "src/test_foo.py"
rc=0
(
  cd "$REPO_DIR"
  FIFO_PATH="/nonexistent" POLICY_TESTS_BEFORE_IMPL="enforce" bash "$HOOK_SCRIPT" >/dev/null 2>&1
) || rc=$?
assert_eq "pre-commit matches nested src/test_foo.py path" "0" "$rc"

# Test 5: tests_before_impl blocks multiple impl files with comma-space formatting
git -C "$REPO_DIR" reset -q
touch "$REPO_DIR/src/impl_a.py" "$REPO_DIR/src/impl_b.py"
git -C "$REPO_DIR" add "src/impl_a.py" "src/impl_b.py"
HOOK_FIFO2="$HOOK_TMP/fifo2"
mkfifo "$HOOK_FIFO2"
HOOK_OUT2="$HOOK_TMP/out2.jsonl"
cat "$HOOK_FIFO2" > "$HOOK_OUT2" &
CAT_PID2=$!
rc=0
(
  cd "$REPO_DIR"
  FIFO_PATH="$HOOK_FIFO2" SESSION_ID="hook-test" POLICY_TESTS_BEFORE_IMPL="enforce" bash "$HOOK_SCRIPT" >/dev/null 2>&1
) || rc=$?
sleep 0.1
kill "$CAT_PID2" 2>/dev/null || true
wait "$CAT_PID2" 2>/dev/null || true
assert_eq "pre-commit blocks impl files without tests" "1" "$rc"
assert_contains "tests_before_impl uses comma-space formatting" 'src/impl_a.py, src/impl_b.py' "$(cat "$HOOK_OUT2")"

rm -rf "$HOOK_TMP"

echo ""
print_results
