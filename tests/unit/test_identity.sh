#!/usr/bin/env bash
# Unit tests for cli/lib/identity.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/identity.sh"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_identity.sh"

# Test repo_id produces 12 hex chars
TMPDIR_A="$(mktemp -d)"
cd "$TMPDIR_A"
git init --quiet
id_a="$(carranca_repo_id)"
assert_eq "repo_id length is 12" "12" "${#id_a}"
assert_match "repo_id is hex chars" "^[0-9a-f]{12}$" "$id_a"

# Test different paths produce different IDs (no remote, uses path hash)
TMPDIR_B="$(mktemp -d)"
cd "$TMPDIR_B"
git init --quiet
id_b="$(carranca_repo_id)"
ids_differ=0; [ "$id_a" != "$id_b" ] && ids_differ=1
assert_eq "different paths produce different repo_ids" "1" "$ids_differ"

# Test repo_id with git remote uses remote URL
cd "$TMPDIR_A"
git remote add origin "https://github.com/test/my-repo.git" 2>/dev/null || true
id_with_remote="$(carranca_repo_id)"
assert_eq "repo_id with remote is 12 chars" "12" "${#id_with_remote}"

# Verify same remote URL in different dir gives same ID
cd "$TMPDIR_B"
git remote add origin "https://github.com/test/my-repo.git" 2>/dev/null || true
id_same_remote="$(carranca_repo_id)"
assert_eq "same remote URL gives same repo_id" "$id_with_remote" "$id_same_remote"

# Test repo_name
cd "$TMPDIR_A"
name="$(carranca_repo_name)"
expected_name="$(basename "$TMPDIR_A")"
assert_eq "repo_name matches directory basename" "$expected_name" "$name"

# Test local-only git repo returns same repo_id from root and nested subdirectory
TMPDIR_LOCAL="$(mktemp -d)"
cd "$TMPDIR_LOCAL"
git init --quiet
mkdir -p nested/deep/dir
id_root="$(carranca_repo_id)"
cd "$TMPDIR_LOCAL/nested/deep/dir"
id_nested="$(carranca_repo_id)"
assert_eq "local-only git repo returns same repo_id from nested subdirectory" "$id_root" "$id_nested"

# Cleanup
rm -rf "$TMPDIR_A" "$TMPDIR_B" "$TMPDIR_LOCAL"

echo ""
print_results
