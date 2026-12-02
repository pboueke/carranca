#!/usr/bin/env bash
# Unit tests for cli/lib/common.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/cli/lib/common.sh"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_common.sh"

# Test carranca_random_hex produces 16 hex chars
hex="$(carranca_random_hex)"
assert_eq "random_hex length is 16" "16" "${#hex}"
assert_match "random_hex is hex chars" "^[0-9a-f]{16}$" "$hex"

# Test two calls produce different values
hex2="$(carranca_random_hex)"
hex_differ=0; [ "$hex" != "$hex2" ] && hex_differ=1
assert_eq "random_hex produces different values" "1" "$hex_differ"

# Test carranca_require_cmd with existing command
rc=0; carranca_require_cmd bash 2>/dev/null || rc=$?
assert_eq "require_cmd accepts existing command (bash)" "0" "$rc"

# Test carranca_require_cmd with missing command (run in subshell since die calls exit)
rc=0; (carranca_require_cmd nonexistent_cmd_xyz 2>/dev/null) || rc=$?
assert_eq "require_cmd rejects missing command" "1" "$rc"

# Test carranca_log outputs to stdout for info/ok, stderr for warn/error
info_out="$(carranca_log info "test message" 2>/dev/null)"
assert_match "carranca_log info writes to stdout" "test message" "$info_out"

ok_out="$(carranca_log ok "success" 2>/dev/null)"
assert_match "carranca_log ok writes to stdout" "success" "$ok_out"

warn_out="$(carranca_log warn "warning" 2>/dev/null 2>&1)"
assert_match "carranca_log warn contains message" "warning" "$warn_out"

error_out="$(carranca_log error "failure" 2>&1)"
assert_match "carranca_log error contains message" "failure" "$error_out"

# Test carranca_die exits with code 1 and prints error (run in subshell to catch exit)
die_out="$(carranca_die "fatal error" 2>&1)" && die_rc=0 || die_rc=$?
assert_match "carranca_die outputs error message" "fatal error" "$die_out"
assert_eq "carranca_die exits with code 1" "1" "$die_rc"

# --- Test carranca_validate_extra_flags ---

# Safe flags pass
rc=0; carranca_validate_extra_flags "test" "--env FOO=bar --label x=y" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags allows safe flags" "0" "$rc"

rc=0; carranca_validate_extra_flags "test" "--label foo=bar --workdir /workspace -e MY_APP=1" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags allows --label, --workdir, -e MY_APP=1" "0" "$rc"

rc=0; carranca_validate_extra_flags "test" "--annotation key=val --hostname agent-box" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags allows --annotation and --hostname" "0" "$rc"

# Denied flag --privileged
rc=0; carranca_validate_extra_flags "test" "--privileged" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags denies --privileged" "1" "$rc"

# Denied flag --cap-add
rc=0; carranca_validate_extra_flags "test" "--cap-add SYS_ADMIN" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags denies --cap-add" "1" "$rc"

# Denied flag --user and --user=0:0
user_err="$(carranca_validate_extra_flags "test" "--user 0:0" 2>&1)" && rc=0 || rc=$?
assert_eq "validate_extra_flags denies --user 0:0" "1" "$rc"
assert_contains "validate_extra_flags --user has clear error" "denied flag '--user'" "$user_err"

rc=0; carranca_validate_extra_flags "test" "--user=0:0" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags denies --user=0:0" "1" "$rc"

# Rejected flag --tmpfs
rc=0; carranca_validate_extra_flags "test" "--tmpfs /workspace/.env" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects --tmpfs" "1" "$rc"

# Rejected dangerous environment variables via -e / --env
rc=0; carranca_validate_extra_flags "test" "-e LD_PRELOAD=/evil.so" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e LD_PRELOAD" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "--env AGENT_COMMAND=id" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects --env AGENT_COMMAND" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "--env=SESSION_ID=hijack" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects --env=SESSION_ID" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e POLICY_HOOKS=false" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e POLICY_HOOKS" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "--env NETWORK_POLICY_RULES=0.0.0.0:80" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects --env NETWORK_POLICY_RULES" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e CARRANCA_HOME=/tmp" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e CARRANCA_HOME" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e LD_LIBRARY_PATH=/evil" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e LD_LIBRARY_PATH" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e PATH=/evil" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e PATH" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e HOME=/evil" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e HOME" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e BASH_ENV=/evil.sh" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e BASH_ENV" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e ENV=/evil.sh" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects -e ENV" "1" "$rc"

rc=0; carranca_validate_extra_flags "test" "-e" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects trailing -e without value" "1" "$rc"

# Unknown flag rejected
rc=0; carranca_validate_extra_flags "test" "--unknown-flag" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags rejects unknown flag" "1" "$rc"

# Empty flags pass
rc=0; carranca_validate_extra_flags "test" "" 2>/dev/null || rc=$?
assert_eq "validate_extra_flags allows empty string" "0" "$rc"

echo ""
print_results
