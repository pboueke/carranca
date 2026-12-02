#!/usr/bin/env bash
# carranca network-setup — sets up iptables rules for fine-grained network policies
#
# This script runs as the agent container entrypoint when network policies are active.
# It starts as root (container default), applies iptables rules, then drops
# privileges to the target user before exec-ing shell-wrapper.
#
# Environment:
#   NETWORK_POLICY_RULES  — comma-separated IP:PORT pairs (pre-resolved by cli/run.sh)
#   NETWORK_POLICY_USER   — UID:GID to drop to after iptables setup
#   CARRANCA_NETWORK_ALLOW_DEGRADED — if "true", warn-and-continue when iptables
#       is unavailable instead of aborting (preserves legacy behavior).
#   All shell-wrapper env vars are passed through.
set -uo pipefail

RULES="${NETWORK_POLICY_RULES:-}"
TARGET_USER="${NETWORK_POLICY_USER:-}"
ALLOW_DEGRADED="${CARRANCA_NETWORK_ALLOW_DEGRADED:-false}"

_log() {
  echo "[carranca:network-setup] $*" >&2
}

_emit_enforcement_failure() {
  local reason="$1"
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
  if [ -p "/fifo/events" ]; then
    echo "{\"type\":\"policy_event\",\"source\":\"network-setup\",\"ts\":\"${ts}\",\"session_id\":\"${SESSION_ID:-unknown}\",\"event\":\"network_enforcement_failed\",\"reason\":\"${reason}\"}" > /fifo/events 2>/dev/null
  fi
}

_fail_closed() {
  local message="$1"
  local reason="${2:-iptables_unavailable}"
  _log "FATAL: $message — aborting (fail closed)"
  _emit_enforcement_failure "$reason"
  exit 1
}

_ip6_fail_or_degrade() {
  local message="$1"
  local reason="$2"
  if [ "$ALLOW_DEGRADED" = "true" ]; then
    _log "WARNING: $message — IPv6 network policy not enforced (degraded mode)"
    IPV6_ENFORCED="false"
  else
    _fail_closed "$message" "$reason"
  fi
}

_drop_privs_and_exec() {
  local current_uid
  current_uid="$(id -u)" || _fail_closed "Cannot determine current UID" "priv_drop_failed"

  if [ "$current_uid" -eq 0 ] && [ -z "$TARGET_USER" ]; then
    _fail_closed "Refusing to exec agent as UID 0 without NETWORK_POLICY_USER" "missing_target_user"
  fi

  # TARGET_USER is UID:GID from the host, passed via NETWORK_POLICY_USER.
  if [ -n "$TARGET_USER" ]; then
    # Validate UID:GID format before splitting (defense-in-depth).
    # The value is set by cli/run.sh from the host UID:GID — this check guards
    # against malformed values, not against a compromised CLI (which would be
    # a host-level compromise outside carranca's threat model).
    case "$TARGET_USER" in
      *:*:*) _fail_closed "NETWORK_POLICY_USER contains multiple colons: $TARGET_USER" "invalid_user_format" ;;
      *:*)   ;; # exactly one colon — valid format
      *)     _fail_closed "NETWORK_POLICY_USER must be UID:GID, got: $TARGET_USER" "invalid_user_format" ;;
    esac

    local target_uid target_gid agent_home
    target_uid="${TARGET_USER%%:*}"
    target_gid="${TARGET_USER##*:}"

    # Validate UID/GID are positive integers
    case "$target_uid" in ''|*[!0-9]*) _fail_closed "Invalid UID in NETWORK_POLICY_USER: $target_uid" "invalid_user_format" ;; esac
    case "$target_gid" in ''|*[!0-9]*) _fail_closed "Invalid GID in NETWORK_POLICY_USER: $target_gid" "invalid_user_format" ;; esac
    [ "$target_uid" -gt 0 ] 2>/dev/null || _fail_closed "UID must be > 0" "invalid_user_format"
    [ "$target_gid" -gt 0 ] 2>/dev/null || _fail_closed "GID must be > 0" "invalid_user_format"

    # su-exec does a direct exec (no fork, no intermediate shell) which avoids
    # bash job-control initialization failures inside container PID namespaces.
    # Preserve HOME: su-exec resets HOME to "/" when the uid has no passwd entry.
    agent_home="${HOME:-/home/carranca}"
    if command -v su-exec >/dev/null 2>&1; then
      exec su-exec "$target_uid:$target_gid" env HOME="$agent_home" /usr/local/bin/shell-wrapper.sh
    fi

    # Fallback ONLY if su-exec is unavailable: attempt to create a matching
    # group/user and verify carranca exists (adduser fails silently on --read-only
    # root filesystems).
    addgroup -g "$target_gid" carranca 2>/dev/null || true
    adduser -D -u "$target_uid" -G carranca -h /home/carranca -s /bin/bash carranca 2>/dev/null || true
    if ! id -u carranca >/dev/null 2>&1; then
      _fail_closed "Cannot drop privileges: su-exec unavailable and cannot create user on read-only filesystem" "priv_drop_failed"
    fi
    exec env HOME="$agent_home" su -s /bin/sh carranca -c '/usr/local/bin/shell-wrapper.sh'
  fi

  # Only reachable when already running as non-root (UID > 0) and TARGET_USER is empty.
  exec /usr/local/bin/shell-wrapper.sh
}

# --- Apply iptables rules ---

if [ -z "$RULES" ]; then
  _log "No network policy rules — skipping iptables setup"
  _drop_privs_and_exec
fi

if ! command -v iptables >/dev/null 2>&1; then
  if [ "$ALLOW_DEGRADED" = "true" ]; then
    _log "WARNING: iptables not available — network policy not enforced (degraded mode)"
    _drop_privs_and_exec
  fi
  _fail_closed "iptables required for network policy but not available" "iptables_unavailable"
fi

# IPv6 enforcement state — starts optimistic, downgraded only in degraded mode.
# This is a single-threaded script; no concurrency concern with the flag.
IPV6_ENFORCED="true"
if ! command -v ip6tables >/dev/null 2>&1; then
  if [ "$ALLOW_DEGRADED" = "true" ]; then
    _log "WARNING: ip6tables not available — IPv6 network policy not enforced (degraded mode)"
    IPV6_ENFORCED="false"
  else
    _fail_closed "ip6tables required for network policy but not available" "ip6tables_unavailable"
  fi
fi

# Default policy: drop all outbound traffic
iptables -P OUTPUT DROP 2>/dev/null || {
  if [ "$ALLOW_DEGRADED" = "true" ]; then
    _log "WARNING: iptables failed (likely insufficient privileges) — network policy not enforced (degraded mode)"
    _drop_privs_and_exec
  fi
  _fail_closed "cannot set iptables OUTPUT policy" "iptables_output_policy_failed"
}

if [ "$IPV6_ENFORCED" = "true" ]; then
  ip6tables -P OUTPUT DROP 2>/dev/null || _ip6_fail_or_degrade "cannot set ip6tables OUTPUT policy" "ip6tables_output_policy_failed"
fi

# Allow loopback
iptables -A OUTPUT -o lo -j ACCEPT || _fail_closed "cannot add iptables loopback rule" "iptables_rule_failed"
if [ "$IPV6_ENFORCED" = "true" ]; then
  ip6tables -A OUTPUT -o lo -j ACCEPT || _ip6_fail_or_degrade "cannot add ip6tables loopback rule" "ip6tables_rule_failed"
fi

# Allow established/related connections (for DNS responses, etc.)
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT || _fail_closed "cannot add iptables ESTABLISHED,RELATED rule" "iptables_rule_failed"
if [ "$IPV6_ENFORCED" = "true" ]; then
  ip6tables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT || _ip6_fail_or_degrade "cannot add ip6tables ESTABLISHED,RELATED rule" "ip6tables_rule_failed"
fi

# Allow DNS only to the container's configured resolvers (not to arbitrary IPs).
# This prevents exfiltration of data via DNS to attacker-controlled nameservers.
dns_resolvers=""
if [ -f /etc/resolv.conf ]; then
  dns_resolvers="$(awk '/^nameserver/ { print $2 }' /etc/resolv.conf)"
fi

if [ -z "$dns_resolvers" ]; then
  # Fallback: Docker internal DNS + default gateway
  dns_resolvers="127.0.0.11"
  default_gw="$(ip route show default 2>/dev/null | awk '/default/ { print $3 }' | head -1)"
  if [ -n "$default_gw" ]; then
    dns_resolvers="$dns_resolvers $default_gw"
  fi
  _log "No resolvers in /etc/resolv.conf — allowing DNS to fallback targets: $dns_resolvers"
fi

for resolver in $dns_resolvers; do
  case "$resolver" in
    *:*)
      if [ "$IPV6_ENFORCED" = "true" ]; then
        ip6tables -A OUTPUT -p udp -d "$resolver" --dport 53 -j ACCEPT || _ip6_fail_or_degrade "cannot add ip6tables DNS UDP rule for $resolver" "ip6tables_rule_failed"
      fi
      if [ "$IPV6_ENFORCED" = "true" ]; then
        ip6tables -A OUTPUT -p tcp -d "$resolver" --dport 53 -j ACCEPT || _ip6_fail_or_degrade "cannot add ip6tables DNS TCP rule for $resolver" "ip6tables_rule_failed"
      fi
      ;;
    *)
      iptables -A OUTPUT -p udp -d "$resolver" --dport 53 -j ACCEPT || _fail_closed "cannot add iptables DNS UDP rule for $resolver" "iptables_rule_failed"
      iptables -A OUTPUT -p tcp -d "$resolver" --dport 53 -j ACCEPT || _fail_closed "cannot add iptables DNS TCP rule for $resolver" "iptables_rule_failed"
      ;;
  esac
done

# Apply allow rules from NETWORK_POLICY_RULES
# Format: IP1:PORT1,[IPv6]:PORT2,... (IPv4 plain, IPv6 in bracket notation)
IFS=',' read -ra entries <<< "$RULES"
for entry in "${entries[@]}"; do
  [ -z "$entry" ] && continue
  case "$entry" in
    \[*)
      # IPv6 bracket notation: [addr]:port — validate format and port range before use
      if ! echo "$entry" | grep -qE '^\[[0-9a-fA-F:./]+\]:[0-9]+$'; then
        _log "WARNING: malformed IPv6 entry skipped: $entry"
        continue
      fi
      local_ip="${entry%%]:*}"
      local_ip="${local_ip#\[}"
      local_port="${entry##*]:}"
      if [ "${#local_port}" -gt 5 ] || [ "$local_port" -lt 1 ] || [ "$local_port" -gt 65535 ]; then
        _log "WARNING: invalid port in IPv6 entry skipped: $entry"
        continue
      fi
      if [ "$IPV6_ENFORCED" = "true" ]; then
        ip6tables -A OUTPUT -p tcp -d "$local_ip" --dport "$local_port" -j ACCEPT || _ip6_fail_or_degrade "cannot add ip6tables allow rule for [$local_ip]:$local_port" "ip6tables_rule_failed"
        _log "Allowed (IPv6): [$local_ip]:$local_port"
      else
        _log "WARNING: IPv6 not enforced — skipping IPv6 rule [$local_ip]:$local_port"
      fi
      ;;
    *)
      # IPv4: addr:port — validate IPv4/CIDR format and numeric port 1..65535
      if ! echo "$entry" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?:[0-9]+$'; then
        _log "WARNING: malformed IPv4 entry skipped: $entry"
        continue
      fi
      local_ip="${entry%%:*}"
      local_port="${entry##*:}"
      if [ "${#local_port}" -gt 5 ] || [ "$local_port" -lt 1 ] || [ "$local_port" -gt 65535 ]; then
        _log "WARNING: invalid port in IPv4 entry skipped: $entry"
        continue
      fi
      iptables -A OUTPUT -p tcp -d "$local_ip" --dport "$local_port" -j ACCEPT || _fail_closed "cannot add iptables allow rule for $local_ip:$local_port" "iptables_rule_failed"
      _log "Allowed: $local_ip:$local_port"
      ;;
  esac
done

# Signal that network rules are ready (coordination only — iptables rules
# are already applied above; failure here does not weaken network policy).
if [ -d "/fifo" ]; then
  touch /fifo/network-ready 2>/dev/null || true
fi

if [ "$IPV6_ENFORCED" = "true" ]; then
  _log "Network policy applied — IPv4+IPv6 ($(echo "$RULES" | tr ',' ' ' | wc -w) rules)"
else
  _log "Network policy applied — IPv4 only ($(echo "$RULES" | tr ',' ' ' | wc -w) rules)"
fi

_drop_privs_and_exec
