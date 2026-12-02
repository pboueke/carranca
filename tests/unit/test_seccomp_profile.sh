#!/usr/bin/env bash
# Unit tests for runtime security profiles (seccomp + AppArmor)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_seccomp_profile.sh"

LEGACY_PROFILE="$SCRIPT_DIR/runtime/security/seccomp-agent.json"
STRICT_PROFILE="$SCRIPT_DIR/runtime/security/seccomp-strict.json"
APPARMOR_FILE="$SCRIPT_DIR/runtime/security/apparmor-agent.profile"

# --- Test: weaker denylist seccomp-agent.json has been removed ---
echo "--- seccomp default profile removal ---"
test_start
legacy_exists=0
[ -e "$LEGACY_PROFILE" ] && legacy_exists=1
assert_eq "runtime/security/seccomp-agent.json does NOT exist" "0" "$legacy_exists"

# --- Test: strict allowlist seccomp profile validation ---
echo ""
echo "--- strict seccomp profile validation ---"

test_start
strict_exists=0
[ -f "$STRICT_PROFILE" ] && strict_exists=1
assert_eq "seccomp-strict.json exists" "1" "$strict_exists"

test_start
rc=0
python3 -c "import json; json.load(open('$STRICT_PROFILE'))" 2>/dev/null || jq empty "$STRICT_PROFILE" 2>/dev/null || rc=$?
assert_eq "strict profile is valid JSON" "0" "$rc"

test_start
default_action="$(python3 -c "import json; print(json.load(open('$STRICT_PROFILE')).get('defaultAction', ''))")"
assert_eq "strict defaultAction is SCMP_ACT_ERRNO" "SCMP_ACT_ERRNO" "$default_action"

ALLOWED_NAMES="$(python3 -c "
import json
p = json.load(open('$STRICT_PROFILE'))
names = []
for rule in p.get('syscalls', []):
    if rule.get('action') == 'SCMP_ACT_ALLOW':
        names.extend(rule.get('names', []))
print('\n'.join(names))
")"

# Allowlists essential syscalls
for syscall in read write execve clone fork open openat close utimensat newfstatat statx rseq prlimit64; do
  test_start
  found=0
  echo "$ALLOWED_NAMES" | grep -Fxq -- "$syscall" && found=1
  assert_eq "strict allows $syscall" "1" "$found"
done

# Does NOT allowlist dangerous / bypass syscalls
DANGEROUS_SYSCALLS="ptrace mount umount2 unshare setns bpf io_uring_setup kexec_load memfd_create execveat"
for syscall in $DANGEROUS_SYSCALLS; do
  test_start
  found=0
  echo "$ALLOWED_NAMES" | grep -Fxq -- "$syscall" && found=1
  assert_eq "strict blocks $syscall" "0" "$found"
done

# --- Test: AppArmor reference profile ---
echo ""
echo "--- apparmor profile file ---"

test_start
file_exists=0
[ -f "$APPARMOR_FILE" ] && file_exists=1
assert_eq "AppArmor reference profile exists" "1" "$file_exists"

APPARMOR_CONTENT="$(cat "$APPARMOR_FILE")"

test_start
assert_contains "AppArmor allows /dev/null rw" "/dev/null rw," "$APPARMOR_CONTENT"
assert_contains "AppArmor allows /dev/pts/** rw" "/dev/pts/** rw," "$APPARMOR_CONTENT"
assert_contains "AppArmor allows /lib/** mr" "/lib/** mr," "$APPARMOR_CONTENT"
assert_contains "AppArmor allows /lib64/** mr" "/lib64/** mr," "$APPARMOR_CONTENT"
assert_contains "AppArmor allows /usr/lib/** mr" "/usr/lib/** mr," "$APPARMOR_CONTENT"
assert_contains "AppArmor allows /workspace/** lock and link (rwkl)" "/workspace/** rwkl," "$APPARMOR_CONTENT"
assert_contains "AppArmor allows /home/carranca/** rwk" "/home/carranca/** rwk," "$APPARMOR_CONTENT"

echo ""
print_results
