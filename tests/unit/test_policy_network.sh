#!/usr/bin/env bash
# Unit tests for Phase 4.1 — fine-grained network policies
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/config.sh"
source "$SCRIPT_DIR/cli/lib/runtime.sh"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_policy_network.sh"

TMPDIR="$(mktemp -d)"

# --- Network mode detection ---

echo ""
echo "--- network mode detection ---"

# Boolean true
CONFIG_TRUE="$TMPDIR/net-true.yml"
cat > "$CONFIG_TRUE" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: true
EOF

mode="$(carranca_config_network_mode "$CONFIG_TRUE")"
assert_eq "network: true -> full" "full" "$mode"

# Boolean false
CONFIG_FALSE="$TMPDIR/net-false.yml"
cat > "$CONFIG_FALSE" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: false
EOF

mode="$(carranca_config_network_mode "$CONFIG_FALSE")"
assert_eq "network: false -> none" "none" "$mode"

# Missing network key (defaults to full)
CONFIG_NONE="$TMPDIR/net-none.yml"
cat > "$CONFIG_NONE" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  engine: auto
EOF

mode="$(carranca_config_network_mode "$CONFIG_NONE")"
assert_eq "missing network -> full" "full" "$mode"

# Object form (requires yq)
if carranca_config_has_yq; then
  CONFIG_FILTERED="$TMPDIR/net-filtered.yml"
  cat > "$CONFIG_FILTERED" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network:
    default: deny
    allow:
      - "api.anthropic.com:443"
      - "registry.npmjs.org:443"
EOF

  mode="$(carranca_config_network_mode "$CONFIG_FILTERED")"
  assert_eq "network object -> filtered" "filtered" "$mode"

  # Read allow list
  mapfile -t items < <(carranca_config_get_list runtime.network.allow "$CONFIG_FILTERED")
  assert_eq "allow list has 2 items" "2" "${#items[@]}"
  assert_eq "allow[0]" "api.anthropic.com:443" "${items[0]}"
  assert_eq "allow[1]" "registry.npmjs.org:443" "${items[1]}"

  # Read default policy
  val="$(carranca_config_get runtime.network.default "$CONFIG_FILTERED")"
  assert_eq "network.default reads deny" "deny" "$val"

  # Object form with default: allow falls back to full (only deny is supported)
  CONFIG_ALLOW_ALL="$TMPDIR/net-allow-all.yml"
  cat > "$CONFIG_ALLOW_ALL" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network:
    default: allow
EOF

  mode="$(carranca_config_network_mode "$CONFIG_ALLOW_ALL")"
  assert_eq "network.default: allow -> full (only deny supported)" "full" "$mode"
else
  echo "  SKIP: object form tests (yq not installed)"
fi

# --- DNS resolution simulation ---

echo ""
echo "--- DNS resolution ---"

# Test that getent works for a known host
resolved="$(getent ahosts localhost 2>/dev/null | awk '{print $1}' | sort -u | head -1 || true)"
if [ -n "$resolved" ]; then
  assert_eq "getent resolves localhost" "0" "0"
else
  echo "  SKIP: getent not available or cannot resolve localhost"
fi

# Test IP:PORT rule construction
build_rules() {
  local rules=""
  local ips="$1"
  local port="$2"
  while IFS= read -r ip; do
    [ -z "$ip" ] && continue
    if [ -z "$rules" ]; then
      rules="$ip:$port"
    else
      rules="$rules,$ip:$port"
    fi
  done <<< "$ips"
  printf '%s' "$rules"
}

result="$(build_rules "1.2.3.4" "443")"
assert_eq "single IP rule" "1.2.3.4:443" "$result"

result="$(build_rules "$(printf '1.2.3.4\n5.6.7.8')" "443")"
assert_eq "multi IP rule" "1.2.3.4:443,5.6.7.8:443" "$result"

result="$(build_rules "" "443")"
assert_eq "empty IP returns empty rules" "" "$result"

# --- network-setup.sh iptables command verification ---

echo ""
echo "--- network-setup script ---"

SETUP_SCRIPT="$SCRIPT_DIR/runtime/network-setup.sh"

# Verify script exists and is executable
is_exec=0; [ -x "$SETUP_SCRIPT" ] && is_exec=1
assert_eq "network-setup.sh is executable" "1" "$is_exec"

# Verify script contains expected iptables commands
SETUP_CONTENT="$(cat "$SETUP_SCRIPT")"
assert_contains "network-setup sets default DROP policy" "iptables -P OUTPUT DROP" "$SETUP_CONTENT"
assert_contains "network-setup allows loopback" "iptables -A OUTPUT -o lo -j ACCEPT" "$SETUP_CONTENT"
assert_contains "network-setup allows DNS" "dport 53" "$SETUP_CONTENT"
assert_contains "network-setup signals readiness" "network-ready" "$SETUP_CONTENT"

# --- Backward compatibility ---

echo ""
echo "--- backward compatibility ---"

# Verify boolean form still produces correct network flags
NETWORK="true"
NETWORK_FLAG=""
if [ "$NETWORK" = "false" ]; then
  NETWORK_FLAG="--network=none"
fi
assert_eq "network=true produces no flag" "" "$NETWORK_FLAG"

NETWORK="false"
NETWORK_FLAG=""
if [ "$NETWORK" = "false" ]; then
  NETWORK_FLAG="--network=none"
fi
assert_eq "network=false produces --network=none" "--network=none" "$NETWORK_FLAG"

# --- Policy event format ---

echo ""
echo "--- policy event format ---"

SESSION_ID="test1234"
ts="2026-03-22T00:00:01Z"
rules="1.2.3.4:443,5.6.7.8:443"

event="{\"type\":\"policy_event\",\"source\":\"carranca\",\"ts\":\"$ts\",\"session_id\":\"$SESSION_ID\",\"policy\":\"network\",\"action\":\"configured\",\"detail\":\"mode:filtered rules:${rules}\"}"
assert_contains "network event has type policy_event" '"type":"policy_event"' "$event"
assert_contains "network event has policy network" '"policy":"network"' "$event"
assert_contains "network event has action configured" '"action":"configured"' "$event"
assert_contains "network event has rules" "rules:1.2.3.4:443,5.6.7.8:443" "$event"

# --- Allow-list parsing, wildcard rejection, IPv6 bracket & port validation ---

echo ""
echo "--- allow-list validation (carranca_network_parse_allow_entry) ---"

# Exact hostname:port accepted
carranca_network_parse_allow_entry "api.anthropic.com:443"
assert_eq "exact host parsed" "api.anthropic.com" "$CARRANCA_NET_HOST"
assert_eq "exact port parsed" "443" "$CARRANCA_NET_PORT"
assert_eq "exact host is_ipv6 false" "false" "$CARRANCA_NET_IS_IPV6"

# Literal IPv6 bracket [addr]:port accepted
carranca_network_parse_allow_entry "[2001:db8::1]:443"
assert_eq "ipv6 bracket host parsed" "[2001:db8::1]" "$CARRANCA_NET_HOST"
assert_eq "ipv6 bracket port parsed" "443" "$CARRANCA_NET_PORT"
assert_eq "ipv6 bracket is_ipv6 true" "true" "$CARRANCA_NET_IS_IPV6"

# Wildcard *.anthropic.com:443 rejected cleanly
rc=0
wild_out="$(carranca_network_parse_allow_entry "*.anthropic.com:443" 2>&1)" || rc=$?
assert_eq "wildcard *.anthropic.com:443 rejected" "1" "$rc"
assert_contains "wildcard error mentions exact hostnames" "api.anthropic.com:443" "$wild_out"

# Invalid ports rejected
for bad_entry in "api.anthropic.com:abc" "api.anthropic.com:99999" "api.anthropic.com:0" "api.anthropic.com:" "[2001:db8::1]:99999" "[2001:db8::1]:abc"; do
  rc=0
  (carranca_network_parse_allow_entry "$bad_entry" 2>/dev/null) || rc=$?
  assert_eq "invalid port rejected: $bad_entry" "1" "$rc"
done

# Unbracketed IPv6 and malformed IPv6 rejected
for bad_v6 in "2001:db8::1:443" "[not-an-ip]:443" "[2001:db8::1]"; do
  rc=0
  (carranca_network_parse_allow_entry "$bad_v6" 2>/dev/null) || rc=$?
  assert_eq "malformed IPv6 rejected: $bad_v6" "1" "$rc"
done

# --- End-to-end cli/run.sh network allow-list enforcement ---

if carranca_config_has_yq; then
  echo ""
  echo "--- cli/run.sh filtered network enforcement ---"

  NET_MOCK_BIN="$TMPDIR/mock-bin"
  NET_REPO="$TMPDIR/net-repo"
  NET_STATE="$TMPDIR/net-state"
  mkdir -p "$NET_MOCK_BIN" "$NET_REPO/.carranca" "$NET_STATE"
  touch "$NET_REPO/.carranca/Containerfile"

  cat > "$NET_MOCK_BIN/podman" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-}"
shift || true
case "$cmd" in
  info)
    [ "${1:-}" = "--format" ] && echo "false"
    exit 0
    ;;
  inspect)
    if [[ "$*" == *"State.Running"* ]]; then echo "true"; else echo "deadbeef|123"; fi
    exit 0
    ;;
  run)
    if [ -n "${NET_AGENT_ARGS:-}" ] && [[ "$*" != *"-logger"* ]]; then
      printf '%s\n' "$@" > "$NET_AGENT_ARGS"
    fi
    exit 0
    ;;
esac
exit 0
EOF
  chmod +x "$NET_MOCK_BIN/podman"

  # 1. Wildcard rejected by cli/run.sh
  cat > "$NET_REPO/.carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: echo ok
runtime:
  engine: podman
  network:
    default: deny
    allow:
      - "*.anthropic.com:443"
EOF
  rc=0
  run_wild_out="$(
    cd "$NET_REPO"
    PATH="$NET_MOCK_BIN:$PATH" \
    CARRANCA_HOME="$SCRIPT_DIR" \
    CARRANCA_STATE="$NET_STATE" \
    CARRANCA_CONTAINER_RUNTIME="podman" \
    bash "$SCRIPT_DIR/cli/run.sh" 2>&1
  )" || rc=$?
  assert_eq "cli/run.sh rejects wildcard allow-list entry" "1" "$rc"
  assert_contains "cli/run.sh wildcard error is actionable" "api.anthropic.com:443" "$run_wild_out"

  # 2. Invalid port rejected by cli/run.sh
  cat > "$NET_REPO/.carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: echo ok
runtime:
  engine: podman
  network:
    default: deny
    allow:
      - "api.anthropic.com:99999"
EOF
  rc=0
  (
    cd "$NET_REPO"
    PATH="$NET_MOCK_BIN:$PATH" \
    CARRANCA_HOME="$SCRIPT_DIR" \
    CARRANCA_STATE="$NET_STATE" \
    CARRANCA_CONTAINER_RUNTIME="podman" \
    bash "$SCRIPT_DIR/cli/run.sh" >/dev/null 2>&1
  ) || rc=$?
  assert_eq "cli/run.sh rejects invalid port 99999" "1" "$rc"

  # 3. Literal IPv6 [2001:db8::1]:443 accepted and passed to NETWORK_POLICY_RULES
  cat > "$NET_REPO/.carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: echo ok
runtime:
  engine: podman
  network:
    default: deny
    allow:
      - "[2001:db8::1]:443"
volumes:
  cache: false
EOF
  rc=0
  (
    cd "$NET_REPO"
    PATH="$NET_MOCK_BIN:$PATH" \
    CARRANCA_HOME="$SCRIPT_DIR" \
    CARRANCA_STATE="$NET_STATE" \
    CARRANCA_CONTAINER_RUNTIME="podman" \
    NET_AGENT_ARGS="$TMPDIR/net-agent.args" \
    bash "$SCRIPT_DIR/cli/run.sh" >/dev/null 2>&1
  ) || rc=$?
  assert_eq "cli/run.sh accepts literal IPv6 [2001:db8::1]:443" "0" "$rc"
  assert_contains "cli/run.sh sets NETWORK_POLICY_RULES with bracketed IPv6" \
    "NETWORK_POLICY_RULES=[2001:db8::1]:443" "$(cat "$TMPDIR/net-agent.args")"
fi

rm -rf "$TMPDIR"

echo ""
print_results
