#!/usr/bin/env bash
# Unit tests for watched_paths matching logic
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_watched_paths.sh"

# Extract path_is_watched directly from logger.sh
eval "$(sed -n '/^path_is_watched()/,/^}/p' "$SCRIPT_DIR/runtime/logger.sh")"

# Test: exact basename match
WATCHED_PATHS=".env"
if path_is_watched "/workspace/.env"; then
  assert_eq "exact basename .env matches" "0" "0"
else
  assert_eq "exact basename .env matches" "0" "1"
fi

# Test: nested basename match
WATCHED_PATHS=".env"
if path_is_watched "/workspace/subdir/.env"; then
  assert_eq "nested basename .env matches" "0" "0"
else
  assert_eq "nested basename .env matches" "0" "1"
fi

# Test: directory prefix match
WATCHED_PATHS="secrets/"
if path_is_watched "/workspace/secrets/api.key"; then
  assert_eq "directory prefix secrets/ matches" "0" "0"
else
  assert_eq "directory prefix secrets/ matches" "0" "1"
fi

# Test: extension glob match
WATCHED_PATHS="*.key"
if path_is_watched "/workspace/certs/server.key"; then
  assert_eq "extension glob *.key matches" "0" "0"
else
  assert_eq "extension glob *.key matches" "0" "1"
fi

# Test: no match
WATCHED_PATHS=".env:secrets/:*.key"
if path_is_watched "/workspace/src/app.js"; then
  assert_eq "non-matching path returns 1" "0" "1"
else
  assert_eq "non-matching path returns 1" "0" "0"
fi

# Test: multiple patterns, one matches
WATCHED_PATHS=".env:secrets/:*.key"
if path_is_watched "/workspace/secrets/token.txt"; then
  assert_eq "multi-pattern with directory match" "0" "0"
else
  assert_eq "multi-pattern with directory match" "0" "1"
fi

# Test: empty WATCHED_PATHS
WATCHED_PATHS=""
if path_is_watched "/workspace/.env"; then
  assert_eq "empty watched_paths never matches" "0" "1"
else
  assert_eq "empty watched_paths never matches" "0" "0"
fi

# Test: unset WATCHED_PATHS
unset WATCHED_PATHS
if path_is_watched "/workspace/.env"; then
  assert_eq "unset watched_paths never matches" "0" "1"
else
  assert_eq "unset watched_paths never matches" "0" "0"
fi

# Test: *.key does NOT glob-expand against a .key file in CWD
GLOB_TMP="$(mktemp -d)"
touch "$GLOB_TMP/unrelated.key"
WATCHED_PATHS=".env:secrets/:*.key"
glob_rc=1
(
  cd "$GLOB_TMP"
  path_is_watched "/workspace/certs/server.key"
) && glob_rc=0 || glob_rc=$?
assert_eq "*.key does not glob-expand against .key file in CWD" "0" "$glob_rc"
rm -rf "$GLOB_TMP"

echo ""
print_results
