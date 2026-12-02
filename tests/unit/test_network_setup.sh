#!/usr/bin/env bash
# Unit tests for runtime/network-setup.sh
# Tests extracted functions from the real script and runs the real
# runtime/network-setup.sh against controlled mock binaries in PATH.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_network_setup.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

SETUP_SCRIPT="$SCRIPT_DIR/runtime/network-setup.sh"

# Extract function definitions directly from runtime/network-setup.sh (no clones)
EXTRACTED_FUNCS="$TMPDIR/extracted_funcs.sh"
awk '/^_log\(\)/{p=1} /^# --- Apply iptables rules ---/{p=0} p' "$SETUP_SCRIPT" > "$EXTRACTED_FUNCS"

# --- Build isolated mock PATH ---
BASE_BIN="$TMPDIR/base-bin"
MOCK_BIN="$TMPDIR/mock-bin"
mkdir -p "$BASE_BIN" "$MOCK_BIN"

for util in bash date grep tr wc touch env head cat sleep; do
  util_path="$(command -v "$util")"
  ln -sf "$util_path" "$BASE_BIN/$util"
done
REAL_AWK="$(command -v awk)"

cat > "$MOCK_BIN/id" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "carranca" ]; then
  if [ "${MOCK_CARRANCA_EXISTS:-0}" = "1" ]; then
    echo "1000"
    exit 0
  fi
  exit 1
fi
if [ "${1:-}" = "-u" ]; then
  echo "${MOCK_UID:-0}"
  exit 0
fi
exit 1
EOF

cat > "$MOCK_BIN/iptables" <<'EOF'
#!/usr/bin/env bash
echo "iptables $*" >> "$MOCK_CMD_LOG"
if [ -n "${MOCK_IPTABLES_FAIL:-}" ]; then
  if [ "$MOCK_IPTABLES_FAIL" = "all" ] || [[ "$*" == *"$MOCK_IPTABLES_FAIL"* ]]; then
    exit 1
  fi
fi
exit 0
EOF

cat > "$MOCK_BIN/ip6tables" <<'EOF'
#!/usr/bin/env bash
echo "ip6tables $*" >> "$MOCK_CMD_LOG"
if [ -n "${MOCK_IP6TABLES_FAIL:-}" ]; then
  if [ "$MOCK_IP6TABLES_FAIL" = "all" ] || [[ "$*" == *"$MOCK_IP6TABLES_FAIL"* ]]; then
    exit 1
  fi
fi
exit 0
EOF

cat > "$MOCK_BIN/su-exec" <<'EOF'
#!/usr/bin/env bash
echo "su-exec $*" >> "$MOCK_EXEC_LOG"
exit 0
EOF

cat > "$MOCK_BIN/su" <<'EOF'
#!/usr/bin/env bash
echo "HOME=$HOME su $*" >> "$MOCK_EXEC_LOG"
exit 0
EOF

cat > "$MOCK_BIN/addgroup" <<'EOF'
#!/usr/bin/env bash
echo "addgroup $*" >> "$MOCK_CMD_LOG"
exit 0
EOF

cat > "$MOCK_BIN/adduser" <<'EOF'
#!/usr/bin/env bash
echo "adduser $*" >> "$MOCK_CMD_LOG"
exit 0
EOF

cat > "$MOCK_BIN/ip" <<'EOF'
#!/usr/bin/env bash
if [ -n "${MOCK_IP_ROUTE:-}" ]; then
  printf '%s\n' "$MOCK_IP_ROUTE"
fi
exit 0
EOF

cat > "$MOCK_BIN/awk" <<EOF
#!/usr/bin/env bash
if [ -n "\${MOCK_RESOLV_CONF:-}" ] && [ "\${@: -1}" = "/etc/resolv.conf" ]; then
  args=("\$@")
  args[\$((\${#args[@]} - 1))]="\$MOCK_RESOLV_CONF"
  exec "$REAL_AWK" "\${args[@]}"
fi
exec "$REAL_AWK" "\$@"
EOF

chmod +x "$MOCK_BIN"/*

# Helper to build a per-case bin dir optionally omitting specific tools
_make_case_bin() {
  local case_bin="$1"
  shift
  rm -rf "$case_bin"
  mkdir -p "$case_bin"
  cp -a "$BASE_BIN/"* "$case_bin/"
  cp -a "$MOCK_BIN/"* "$case_bin/"
  local omit
  for omit in "$@"; do
    rm -f "$case_bin/$omit"
  done
}

# Helper to run the real network-setup.sh in an isolated environment
_run_setup() {
  local case_bin="$1"
  local cmd_log="$TMPDIR/cmd.log"
  local exec_log="$TMPDIR/exec.log"
  : > "$cmd_log"
  : > "$exec_log"
  LAST_RC=0
  LAST_OUT="$(
    PATH="$case_bin" \
    MOCK_CMD_LOG="$cmd_log" \
    MOCK_EXEC_LOG="$exec_log" \
    bash "$SETUP_SCRIPT" 2>&1
  )" || LAST_RC=$?
  LAST_CMDS="$(cat "$cmd_log")"
  LAST_EXEC="$(cat "$exec_log")"
}

DEFAULT_RESOLV="$TMPDIR/resolv.default"
cat > "$DEFAULT_RESOLV" <<'EOF'
nameserver 1.1.1.1
EOF

# =====================================================================
# 1. Extracted real function tests
# =====================================================================
echo "--- extracted real functions ---"

test_start
LOG_OUT="$(bash -c "source '$EXTRACTED_FUNCS'; _log 'test message'" 2>&1)"
assert_contains "_log includes prefix" "[carranca:network-setup]" "$LOG_OUT"
assert_contains "_log includes message" "test message" "$LOG_OUT"

test_start
FC_RC=0
FC_OUT="$(bash -c "source '$EXTRACTED_FUNCS'; _fail_closed 'cannot set iptables OUTPUT policy' 'iptables_output_policy_failed'" 2>&1)" || FC_RC=$?
assert_eq "_fail_closed exits 1" "1" "$FC_RC"
assert_contains "_fail_closed prints FATAL" "FATAL:" "$FC_OUT"
assert_contains "_fail_closed includes fail-closed tag" "fail closed" "$FC_OUT"

test_start
NONROOT_BIN="$TMPDIR/bin-nonroot"
_make_case_bin "$NONROOT_BIN"
DIRECT_EXEC_OUT="$(
  PATH="$NONROOT_BIN" MOCK_UID=1000 TARGET_USER="" \
  bash -c "
    source '$EXTRACTED_FUNCS'
    enable -n exec
    exec() { echo \"DIRECT_EXEC:\$*\"; exit 0; }
    _drop_privs_and_exec
  " 2>&1
)"
assert_eq "non-root with empty TARGET_USER execs shell-wrapper directly" \
  "DIRECT_EXEC:/usr/local/bin/shell-wrapper.sh" "$DIRECT_EXEC_OUT"

# =====================================================================
# 2. Empty RULES still drops privileges via _drop_privs_and_exec
# =====================================================================
echo ""
echo "--- empty RULES privilege drop ---"

CASE_BIN="$TMPDIR/case-bin"
_make_case_bin "$CASE_BIN"

test_start
NETWORK_POLICY_RULES="" NETWORK_POLICY_USER="1000:1000" HOME="/home/carranca" \
  _run_setup "$CASE_BIN"
assert_eq "empty RULES with valid user exits 0" "0" "$LAST_RC"
assert_eq "empty RULES skips iptables/ip6tables" "" "$LAST_CMDS"
assert_contains "empty RULES drops privs via su-exec" \
  "su-exec 1000:1000 env HOME=/home/carranca /usr/local/bin/shell-wrapper.sh" "$LAST_EXEC"

test_start
NETWORK_POLICY_RULES="" NETWORK_POLICY_USER="" \
  _run_setup "$CASE_BIN"
assert_eq "empty RULES as UID 0 without NETWORK_POLICY_USER exits 1" "1" "$LAST_RC"
assert_contains "empty RULES refuses UID 0 exec" \
  "Refusing to exec agent as UID 0 without NETWORK_POLICY_USER" "$LAST_OUT"
assert_eq "empty RULES without user never calls su-exec" "" "$LAST_EXEC"

# =====================================================================
# 3. Degraded mode still drops privileges via _drop_privs_and_exec
# =====================================================================
echo ""
echo "--- degraded mode privilege drop ---"

test_start
_make_case_bin "$CASE_BIN" "iptables"
NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="1000:1000" \
  CARRANCA_NETWORK_ALLOW_DEGRADED="true" HOME="/home/carranca" \
  _run_setup "$CASE_BIN"
assert_eq "degraded (missing iptables) with valid user exits 0" "0" "$LAST_RC"
assert_contains "degraded (missing iptables) logs warning" "degraded mode" "$LAST_OUT"
assert_contains "degraded (missing iptables) drops privs via su-exec" \
  "su-exec 1000:1000 env HOME=/home/carranca /usr/local/bin/shell-wrapper.sh" "$LAST_EXEC"

test_start
NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="" \
  CARRANCA_NETWORK_ALLOW_DEGRADED="true" \
  _run_setup "$CASE_BIN"
assert_eq "degraded (missing iptables) without user refuses UID 0" "1" "$LAST_RC"
assert_eq "degraded (missing iptables) without user never calls su-exec" "" "$LAST_EXEC"

test_start
_make_case_bin "$CASE_BIN"
NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="1000:1000" \
  CARRANCA_NETWORK_ALLOW_DEGRADED="true" MOCK_IPTABLES_FAIL="-P OUTPUT DROP" \
  HOME="/home/carranca" \
  _run_setup "$CASE_BIN"
assert_eq "degraded (iptables policy fail) with valid user exits 0" "0" "$LAST_RC"
assert_contains "degraded (iptables policy fail) drops privs via su-exec" \
  "su-exec 1000:1000 env HOME=/home/carranca /usr/local/bin/shell-wrapper.sh" "$LAST_EXEC"

test_start
NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="" \
  CARRANCA_NETWORK_ALLOW_DEGRADED="true" MOCK_IPTABLES_FAIL="-P OUTPUT DROP" \
  _run_setup "$CASE_BIN"
assert_eq "degraded (iptables policy fail) without user refuses UID 0" "1" "$LAST_RC"
assert_eq "degraded (iptables policy fail) without user never calls su-exec" "" "$LAST_EXEC"

# =====================================================================
# 4. IPV6_ENFORCED=false guards all ip6tables calls
# =====================================================================
echo ""
echo "--- IPV6_ENFORCED=false guards ---"

DUAL_RESOLV="$TMPDIR/resolv.dual"
cat > "$DUAL_RESOLV" <<'EOF'
nameserver 1.1.1.1
nameserver 2606:4700:4700::1111
EOF

test_start
_make_case_bin "$CASE_BIN" "ip6tables"
NETWORK_POLICY_RULES="1.2.3.4:443,[2001:db8::1]:443" NETWORK_POLICY_USER="1000:1000" \
  CARRANCA_NETWORK_ALLOW_DEGRADED="true" MOCK_RESOLV_CONF="$DUAL_RESOLV" \
  HOME="/home/carranca" \
  _run_setup "$CASE_BIN"
assert_eq "IPV6_ENFORCED=false (missing ip6tables) exits 0" "0" "$LAST_RC"
assert_not_contains "IPV6_ENFORCED=false never calls ip6tables" "ip6tables" "$LAST_CMDS"
assert_contains "IPV6_ENFORCED=false still applies IPv4 loopback" "iptables -A OUTPUT -o lo -j ACCEPT" "$LAST_CMDS"
assert_contains "IPV6_ENFORCED=false still applies IPv4 allow rule" "iptables -A OUTPUT -p tcp -d 1.2.3.4 --dport 443 -j ACCEPT" "$LAST_CMDS"
assert_contains "IPV6_ENFORCED=false logs IPv4 only" "IPv4 only" "$LAST_OUT"
assert_contains "IPV6_ENFORCED=false drops privs" "su-exec 1000:1000" "$LAST_EXEC"

test_start
_make_case_bin "$CASE_BIN"
NETWORK_POLICY_RULES="1.2.3.4:443,[2001:db8::1]:443" NETWORK_POLICY_USER="1000:1000" \
  CARRANCA_NETWORK_ALLOW_DEGRADED="true" MOCK_RESOLV_CONF="$DUAL_RESOLV" \
  MOCK_IP6TABLES_FAIL="-P OUTPUT DROP" HOME="/home/carranca" \
  _run_setup "$CASE_BIN"
assert_eq "IPV6_ENFORCED=false (ip6tables policy fail) exits 0" "0" "$LAST_RC"
assert_not_contains "ip6tables not called for loopback when IPV6_ENFORCED=false" "ip6tables -A OUTPUT -o lo" "$LAST_CMDS"
assert_not_contains "ip6tables not called for ESTABLISHED when IPV6_ENFORCED=false" "ip6tables -A OUTPUT -m state" "$LAST_CMDS"
assert_not_contains "ip6tables not called for DNS when IPV6_ENFORCED=false" "ip6tables -A OUTPUT -p udp" "$LAST_CMDS"
assert_not_contains "ip6tables not called for IPv6 rule when IPV6_ENFORCED=false" "ip6tables -A OUTPUT -p tcp -d 2001:db8::1" "$LAST_CMDS"

# =====================================================================
# 5. IPv4 vs IPv6 DNS resolver separation
# =====================================================================
echo ""
echo "--- IPv4 vs IPv6 DNS resolver separation ---"

test_start
_make_case_bin "$CASE_BIN"
NETWORK_POLICY_RULES="1.2.3.4:443,[2001:db8::1]:8443" NETWORK_POLICY_USER="1000:1000" \
  MOCK_RESOLV_CONF="$DUAL_RESOLV" HOME="/home/carranca" \
  _run_setup "$CASE_BIN"
assert_eq "dual-stack policy exits 0" "0" "$LAST_RC"
assert_contains "IPv4 resolver UDP added to iptables" "iptables -A OUTPUT -p udp -d 1.1.1.1 --dport 53 -j ACCEPT" "$LAST_CMDS"
assert_contains "IPv4 resolver TCP added to iptables" "iptables -A OUTPUT -p tcp -d 1.1.1.1 --dport 53 -j ACCEPT" "$LAST_CMDS"
assert_not_contains "IPv6 resolver NOT passed to iptables" "iptables -A OUTPUT -p udp -d 2606:4700:4700::1111" "$LAST_CMDS"
assert_not_contains "IPv6 resolver TCP NOT passed to iptables" "iptables -A OUTPUT -p tcp -d 2606:4700:4700::1111" "$LAST_CMDS"
assert_contains "IPv6 resolver UDP added to ip6tables" "ip6tables -A OUTPUT -p udp -d 2606:4700:4700::1111 --dport 53 -j ACCEPT" "$LAST_CMDS"
assert_contains "IPv6 resolver TCP added to ip6tables" "ip6tables -A OUTPUT -p tcp -d 2606:4700:4700::1111 --dport 53 -j ACCEPT" "$LAST_CMDS"
assert_not_contains "IPv4 resolver NOT passed to ip6tables" "ip6tables -A OUTPUT -p udp -d 1.1.1.1" "$LAST_CMDS"
assert_not_contains "IPv4 resolver TCP NOT passed to ip6tables" "ip6tables -A OUTPUT -p tcp -d 1.1.1.1" "$LAST_CMDS"
assert_contains "IPv4 allow rule applied" "iptables -A OUTPUT -p tcp -d 1.2.3.4 --dport 443 -j ACCEPT" "$LAST_CMDS"
assert_contains "IPv6 allow rule applied" "ip6tables -A OUTPUT -p tcp -d 2001:db8::1 --dport 8443 -j ACCEPT" "$LAST_CMDS"
assert_contains "dual-stack drops privs via su-exec" "su-exec 1000:1000 env HOME=/home/carranca /usr/local/bin/shell-wrapper.sh" "$LAST_EXEC"

# =====================================================================
# 6. UID/GID validation & refusal to exec as UID 0
# =====================================================================
echo ""
echo "--- NETWORK_POLICY_USER validation ---"

_make_case_bin "$CASE_BIN"
for bad_user in "" "0:1000" "1000:0" "1000" "1000:1000:1000" "abc:1000" "1000:xyz" "-1:1000"; do
  test_start
  NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="$bad_user" \
    MOCK_RESOLV_CONF="$DEFAULT_RESOLV" \
    _run_setup "$CASE_BIN"
  assert_eq "rejects invalid NETWORK_POLICY_USER='$bad_user'" "1" "$LAST_RC"
  assert_eq "never execs su-exec for invalid user '$bad_user'" "" "$LAST_EXEC"
done

# =====================================================================
# 7. su-exec fallback & read-only rootfs check
# =====================================================================
echo ""
echo "--- su-exec fallback ---"

test_start
_make_case_bin "$CASE_BIN" "su-exec"
NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="1000:1000" \
  MOCK_RESOLV_CONF="$DEFAULT_RESOLV" MOCK_CARRANCA_EXISTS="0" \
  _run_setup "$CASE_BIN"
assert_eq "fallback fails closed on read-only rootfs when carranca missing" "1" "$LAST_RC"
assert_contains "fallback logs read-only error" "Cannot drop privileges: su-exec unavailable" "$LAST_OUT"
assert_eq "fallback does not call su when carranca missing" "" "$LAST_EXEC"

test_start
NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="1000:1000" \
  MOCK_RESOLV_CONF="$DEFAULT_RESOLV" MOCK_CARRANCA_EXISTS="1" HOME="/home/custom" \
  _run_setup "$CASE_BIN"
assert_eq "fallback succeeds when carranca exists" "0" "$LAST_RC"
assert_contains "fallback passes HOME via env without -c interpolation" \
  "HOME=/home/custom su -s /bin/sh carranca -c /usr/local/bin/shell-wrapper.sh" "$LAST_EXEC"

# =====================================================================
# 8. Rule failure handling & IPv4 validation
# =====================================================================
echo ""
echo "--- rule failures & IPv4 validation ---"

_make_case_bin "$CASE_BIN"
for fail_pat in "-A OUTPUT -o lo" "-A OUTPUT -m state" "-A OUTPUT -p tcp -d 1.2.3.4"; do
  test_start
  NETWORK_POLICY_RULES="1.2.3.4:443" NETWORK_POLICY_USER="1000:1000" \
    MOCK_RESOLV_CONF="$DEFAULT_RESOLV" MOCK_IPTABLES_FAIL="$fail_pat" \
    _run_setup "$CASE_BIN"
  assert_eq "fails closed when iptables fails on '$fail_pat'" "1" "$LAST_RC"
  assert_eq "never execs when rule '$fail_pat' fails" "" "$LAST_EXEC"
done

test_start
NETWORK_POLICY_RULES="1.2.3.4:0,1.2.3.4:65536,1.2.3.4:abc,not-an-ip:443,1.2.3.4:443" \
  NETWORK_POLICY_USER="1000:1000" MOCK_RESOLV_CONF="$DEFAULT_RESOLV" \
  _run_setup "$CASE_BIN"
assert_eq "validates IPv4 entries and applies valid one" "0" "$LAST_RC"
assert_not_contains "skips port 0" "--dport 0" "$LAST_CMDS"
assert_not_contains "skips port 65536" "--dport 65536" "$LAST_CMDS"
assert_not_contains "skips non-numeric port" "--dport abc" "$LAST_CMDS"
assert_not_contains "skips non-IPv4 addr" "not-an-ip" "$LAST_CMDS"
assert_contains "applies valid IPv4 rule" "iptables -A OUTPUT -p tcp -d 1.2.3.4 --dport 443 -j ACCEPT" "$LAST_CMDS"

echo ""
print_results
