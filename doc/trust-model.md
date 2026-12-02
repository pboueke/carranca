# Trust Model

## Design assumption

Carranca is designed to handle both **cooperative agents** (buggy or careless)
and **untrusted agents** (potentially adversarial). The default configuration
applies adversarial hardening: all capabilities dropped, read-only root
filesystem, seccomp filtering, and FIFO forgery detection. With
`observability.independent_observer: true`, the runtime provides independent
kernel-level ground truth that the agent cannot interfere with, enabling
cross-referencing to detect unreported or forged activity.

## What carranca provides

| Property | Strength | Mechanism |
|----------|----------|-----------|
| Host isolation | Hard boundary | Container runtime boundary through Podman or Docker; the agent only sees mounted paths |
| Session logging | Transparency tool | Shell wrapper writes events to FIFO, logger writes JSONL |
| Event provenance | Transparency tool | Each event tagged with origin source for trust-level analysis |
| Fail-closed logging | Hard boundary | Host-side supervisor monitors logger liveness and force-removes the agent container (`exit 71`) if the logger dies (even on `SIGKILL` or crash), combined with bounded FIFO writes in `shell-wrapper.sh` |
| Append-only log | Best-effort | `chattr +a` when `CAP_LINUX_IMMUTABLE` is available |
| HMAC event chain | Verified evidence | Per-session HMAC-SHA256 key signs each event; chain detects tampering |
| Checksum hardening | Verified evidence | Parallel SHA-256 checksum file for tamper detection without `chattr +a` |
| Log export | Archival | Self-contained signed tar archive for compliance and forensics |
| execve tracing | Ground truth | strace captures `execve` and `execveat` (`-s 256`) process execution in agent PID namespace |
| Independent observer | Ground truth | `execve`/`execveat` (`-s 256`) and network monitoring in separate sidecar outside agent's namespaces; observer events authenticated via shared token on `/state/` (agent cannot access). Cross-referencing at session end matches `execve_event`s against `shell_command` `[start_ts - 3s, ts + 3s]` execution windows as a best-effort heuristic; late attachment can still miss very short-lived startup commands |
| Network logging | Ground truth | `/proc/net/tcp` polling captures outbound connections |
| Secret read monitoring | Ground truth | `fanotify` (`FAN_MARK_FILESYSTEM` with workspace path-prefix filtering, requires `CAP_SYS_ADMIN`) captures file reads on watched paths |
| Resource tracking | Transparency tool | cgroup v2 stats sample CPU, memory, and PID count |
| Resource limits | Hard boundary | Container runtime enforces `--memory`, `--cpus`, `--pids-limit` via cgroup limits |
| Time-boxed sessions | Hard boundary | Host-side supervisor enforces wall-clock `policy.max_duration` via `rm -f` on the agent container (`exit 124`), in addition to the logger timer, so an untrusted agent cannot defeat timeout via `SIGTERM` trapping or killing child watchdogs |
| Filesystem access control | Hard boundary | Bind-mount `:ro` overlays prevent writes to `watched_paths` entries |
| Policy hooks | Cooperative guardrail | Git `core.hooksPath` injects pre-commit hooks (`docs_before_code`, `tests_before_impl`); because hooks run inside the agent container, an untrusted agent can bypass them (`--no-verify`, `-c`, `.git/config`, `~/.gitconfig`) — hard enforcement belongs on the host or in CI |
| Network policies | Hard boundary | iptables/ip6tables rules restrict outbound traffic to exact hostnames or IPv4/IPv6 literals (rootful mode only; `*.` wildcards are rejected because iptables operates at L3/L4 and apex resolution does not match subdomains; dynamic CDN DNS rotation can drift after startup resolution) |
| Capability drop | Hard boundary | `--cap-drop ALL` removes all Linux capabilities; `runtime.cap_add` is a strict allowlist |
| Read-only root FS | Hard boundary | `--read-only` prevents agent from modifying its own runtime environment; explicit tmpfs for writable paths |
| Seccomp filtering | Hard boundary | `default` uses the container runtime's built-in architecture-aware allowlist profile (`SCMP_ACT_ERRNO`). `strict` applies Carranca's tighter allowlist (`runtime/security/seccomp-strict.json`, removing `memfd_create`/`execveat`) via `runtime.seccomp_profile: strict` |
| AppArmor confinement | Opt-in hardening | Reference AppArmor profile restricts file access, mounts, and ptrace; user must load and configure |
| Repo flag/env gating | Hard boundary | Dangerous `extra_flags` (`--user`, `--tmpfs`) and loader/runtime env overrides require `--trust-repo-flags` |

## Current limitations and non-goals

| Limitation | Status | Notes |
|------------|--------|-------|
| Formal proof of agent honesty | Not provided | FIFO validation, token-authenticated observer events, and cross-referencing raise evidence quality, but end-of-session matching (`[start_ts - 3s, ts + 3s]` window) remains a best-effort heuristic for human review, and late observer attachment can miss very short-lived startup commands |
| Remote attestation of the host, kernel, or container runtime | Not provided | Carranca trusts the operator-controlled machine and runtime; it does not produce third-party-verifiable attestation today |
| Complete semantic capture of every file change | Not provided | Carranca logs shell activity, execve events, file mutations, and watched-path reads, but it does not record a syscall-level proof of every byte written |
| Guaranteed fine-grained egress filtering in every runtime mode | Partially provided | Filtered allow-lists use iptables and require a mode that can apply those rules; rootless Podman falls back to `--network=none` instead of filtered allow-list enforcement |
| Strong cross-platform parity | Not provided | Linux has the most complete observability and enforcement model; macOS and Windows remain experimental |
| Protection from a malicious host operator or host root | Not provided | A host user with sufficient privilege can alter the runtime environment, inspect mounts, or interfere with containers outside Carranca's boundary |
| Prevention of bad code or bad intent | Not provided | Carranca constrains and records agent behavior; it does not decide whether the resulting code is safe or correct |

## Threat table

| Threat | Status | Notes |
|--------|--------|-------|
| Agent edits/deletes session log | Mitigated | Agent container has no mount to log directory |
| Agent forges shell events via FIFO | Partially mitigated | Structural/temporal validation detects malformed forgeries; observer events are token-authenticated; cross-referencing flags timing anomalies but uses a ±3s heuristic |
| Agent suppresses events (kills FIFO) | Mitigated | Shell wrapper exits on broken pipe → agent stops |
| Agent bypasses shell wrapper | Partially mitigated | Independent observer captures `execve` and `execveat` (`-s 256`) calls from outside agent namespace; cross-referencing flags unreported activity against `[start_ts - 3s, ts + 3s]` as a heuristic for review. Late attachment can miss very short-lived startup commands |
| Agent reads secrets from repo | Mitigated | `fanotify` (`FAN_MARK_FILESYSTEM` + path-prefix filtering) captures file reads on `watched_paths` when `observability.secret_monitoring: true` (requires `CAP_SYS_ADMIN`) |
| Agent exfiltrates over network | Partially mitigated | Network logging records outbound connections; `runtime.network: false` disables networking; filtered allowlists match exact hostnames or IPv4/IPv6 literals only (no `*.` wildcards) and cannot track post-startup CDN DNS rotation |
| Agent connects via IPv6 to bypass allow-list | Mitigated | ip6tables rules mirror iptables allow-list for IPv6 destinations. Degraded mode if ip6tables unavailable |
| Agent exfiltrates via DNS tunneling | Known limitation | DNS queries to configured resolvers are unrestricted. Data can be encoded in DNS subdomains. Use `runtime.network: false` or a DNS filtering proxy for high-security environments |
| Agent writes malicious code | Allowed by design | Review via session log + git diff |
| Malicious `.carranca.yml` (repo compromise) | Operator-scoped risk | `.carranca.yml` is operator-authored trusted input; `eval` of `AGENT_COMMAND` is by design to support shell syntax. If an attacker controls `.carranca.yml` they control the agent command — same as controlling any shell script in the repo. `--user`, `--tmpfs`, and loader/runtime env overrides require `--trust-repo-flags` |
| Agent reads runtime policy config | Partially mitigated | `.carranca.yml`, alternate `CARRANCA_CONFIG_FILE` (when inside workspace), and `.carranca/` are overlaid at runtime; **however**, if those files are tracked in `.git`, the agent can still read them via `git show HEAD:...` because `/workspace/.git` is mounted. `carranca config` redacts policy-sensitive fields before exposing config to the config agent |
| Agent bypasses pre-commit policy hooks | Known limitation | `docs_before_code` and `tests_before_impl` are cooperative guardrails inside the agent container (`core.hooksPath`) and can be bypassed with `--no-verify`, `-c`, `.git/config`, or `~/.gitconfig`. Hard enforcement belongs on the host or in CI |
| User tampers with log after session | Partially mitigated | HMAC chain + checksum file detect post-session tampering; `chattr +a` when available. Without `chattr +a` (rootless Podman), truncation and re-append with a valid HMAC chain is possible. Run `carranca log --verify` after sessions; consider external log shipping for high-assurance environments |

## Failure behavior

| Scenario | Behavior |
|----------|----------|
| Shell logging unavailable (FIFO not created) | Fail closed — refuse to start agent |
| File event logging unavailable (no file watcher) | Degraded mode — shell logging continues |
| Logger dies mid-session | Fail closed — host-side supervisor force-removes agent container (`exit 71`), plus bounded FIFO writes in `shell-wrapper.sh` |
| `chattr +a` unavailable | Degraded mode — log still written, not append-only |
| strace unavailable or `SYS_PTRACE` denied | Degraded mode — session proceeds without execve tracing |
| cgroup mount unreadable | Degraded mode — session proceeds without resource tracking |
| fanotify unavailable or `SYS_ADMIN` denied | Degraded mode — session proceeds without secret read monitoring |
| `/proc/net/tcp` unreadable (no PID ns sharing) | Degraded mode — session proceeds without network logging |

For details on the container UID model and user namespace isolation, see
[architecture.md — UID and user namespace model](architecture.md#uid-and-user-namespace-model).

## Summary

Carranca is an isolation, audit, policy-enforcement, and adversarial-hardening
runtime. It makes sessions reviewable with cryptographic tamper detection,
kernel-observed telemetry, and technical controls such as resource limits, host-enforced
time bounds, read-only root filesystem, capability drop, allowlist seccomp filtering,
and network restrictions. FIFO forgery detection validates event structure and
timing. The independent observer sidecar provides kernel-level ground truth
outside the agent's namespaces, with observer events authenticated via a shared
token on `/state/` that the agent cannot access. Cross-referencing at session
end is a best-effort heuristic (matching `execve_event`s against `[start_ts - 3s, ts + 3s]` execution windows)
that flags anomalies for human review — it is not a proof of forgery.
Pre-commit policy hooks (`docs_before_code`, `tests_before_impl`) act as cooperative
guardrails inside the container rather than unbypassable security gates.
Post-session log tampering is detectable via the HMAC chain and parallel
checksum file. The current value proposition is not blind trust, but observable
execution with host-enforced boundaries, adversarial hardening, and verifiable
evidence.
