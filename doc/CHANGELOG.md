# Changelog

## 0.18.0
- fix(security): **true HMAC-SHA256 & log verification hardening** — log signing/verification and exports now use true HMAC-SHA256; tightened FIFO structural/temporal validation (`> 2s` future, `> 30s` regression)
- fix(security): **seccomp, network privilege drop, and runtime flag safety** — `default` seccomp now uses the container runtime's built-in allowlist profile (removing `seccomp-agent.json`), `seccomp-strict.json` removes `memfd_create`/`execveat`, `network-setup.sh` drops privileges on every code path (`su-exec` primary, validated `su` fallback), `--user`/`--tmpfs` and loader env overrides require `--trust-repo-flags`, and container CLI flags use Bash arrays
- fix(runtime): **host-side enforcement supervisor & real-container reliability** — monitors logger liveness (force-killing agent container immediately with `kill` + `rm -f` and `exit 71` on logger loss) and enforces wall-clock `policy.max_duration` (`exit 124`), paired with bounded FIFO writes in `shell-wrapper.sh`; fixes headless/non-TTY `SIGTERM` teardown deadlock via interruptible background wait with preserved stdin; sets invoking host UID:GID ownership on `.hmac-key`/`.jsonl`/`.checksums` so `carranca log --verify` works on rootful Docker
- test(audit): **real-container adversarial security suite (`tests/integration/test_security_audit.sh`)** — verifies true HMAC-SHA256 + wrong-key/truncation rejection, `strict` seccomp execution, env-var flag-injection defense, `CARRANCA_CONFIG_FILE` overlay & artifact cleanup, host-enforced timeout against `SIGTERM`-trapping agents, logger `SIGKILL` fail-closed, and multi-agent pipeline orchestration on both Podman and Docker; fixes parallel test isolation in `test_kill.sh`, `test_fail_closed.sh`, and `test_status.sh`
- fix(observability): **fanotify, strace, and cross-referencing** — `fanotify-watcher.c` uses `FAN_MARK_FILESYSTEM` with workspace path-prefix filtering; `strace` traces `execve` and `execveat` (`-s 256`); `shell_command` records `start_ts` for `[start_ts - 3s, ts + 3s]` cross-referencing; `integrity_event` and `invalid_event` appear in `carranca log` summaries and timelines
- fix(cli): **config merge, `yq` detection, and multi-agent orchestration** — ignores Python `yq` in favor of Go `yq` v4 or awk fallback; `carranca config` preserves and merges back redacted sections (`policy`, `watched_paths`, `observability`, `orchestration`, `environment`, `runtime.network` allowlists) and fails closed to `--network=none` in filtered mode; `pipeline` + `isolated` + `carry` syncs changes back on exit 0 only and keeps per-agent session logs under `<session-id>-<agent>.*`
- fix(test): **remove fake grep-based coverage metric** — removed text-grep function coverage loops and coverage badge generation from `tests/run_tests.sh`, `.githooks/update-badges.sh`, and `README.md`; reports accurate test and suite counts instead
- docs: **trust model alignment and drift cleanup** — aligned `doc/trust-model.md`, `doc/objective.md`, `doc/faq.md`, `README.md`, and `doc/roadmap.md` with honest security claims (cooperative pre-commit guardrails, tracked config visibility via git, exact-host network allowlists); fixed drift across `doc/architecture.md`, `doc/configuration.md`, `doc/session-log.md`, `doc/ci.md`, `doc/quickstart.md`, `doc/multi-agent.md`, and `.github/workflows/ci.yml`

## 0.17.6
- fix: **observer sidecar PID discovery on rootless Podman** — `_find_agent_host_pid()` now falls back to reading `/state/agent-host-pid` (written by the host lifecycle script) when the cgroup-based `/proc/*/cgroup` search fails; this is the common case on rootless Podman with cgroup v2 where container IDs are not embedded in cgroup paths
- fix: **host PID written via single inspect call** — `carranca_lifecycle_resolve_agent_id()` now uses a combined `{{.Id}}|{{.State.Pid}}` format template to write both `agent-container-id` and `agent-host-pid` in one podman call, avoiding BoltDB lock contention that caused ~10s startup delays in rootless Podman
- test: observer fallback unit tests for valid and nonexistent PID validation

## 0.17.5
- feat: **`CARRANCA_CONFIG_FILE` env override** — select an alternate project config file (e.g., `.carranca.ci.yml`) without changing `.carranca.yml`; follows existing `CARRANCA_CONFIG_DIR` pattern; logged at startup
- feat: **`.carranca.ci.yml`** — CI-hardened config with network deny-by-default (allowlist: `api.openai.com`, `*.anthropic.com`, `z.ai`, `api.z.ai`), cap-drop-all, read-only root FS, resource limits, and disabled sidecar; PR review workflow updated to use it
- feat: **full observability in `.carranca.yml`** — project config now enables independent observer, execve tracing, network logging, and secret monitoring for local development; serves as a functional reference example
- fix: **seccomp-strict missing `getpgid`** — the allowlist profile blocked `getpgid`, causing `bash: initialize_job_control: getpgrp failed` when the strict profile was combined with network policy entrypoint
- fix: **`su-exec` for privilege dropping** — `network-setup.sh` now uses `su-exec` (direct exec, no fork) instead of BusyBox `su` which caused bash job-control failures in container PID namespaces; `su-exec` added to base Containerfile template; falls back to `su` if unavailable
- fix: **HOME preserved on read-only root FS** — `adduser`/`addgroup` fail silently when `/etc/passwd` is read-only; `su-exec` then resets HOME to `/`; fixed by re-setting HOME via `env` after the uid switch
- fix: **SETUID/SETGID capabilities for network policy** — when network filtering is active, the agent container needs `CAP_SETUID` and `CAP_SETGID` for `su-exec` privilege drop after iptables setup
- docs: `CARRANCA_CONFIG_FILE` documented in configuration.md; CI-specific config pattern documented in ci.md
- test: env var override tests for `CARRANCA_CONFIG_FILE`

## 0.17.4
- feat: **IPv6 network policy** — `ip6tables` rules alongside iptables for dual-stack egress filtering; bracket notation (`[addr]:port`) for IPv6 address serialization; malformed entry validation; log message distinguishes IPv4-only vs IPv4+IPv6 enforcement
- feat: **strict seccomp profile** — allowlist-based `seccomp-strict.json` (~200 syscalls) with `SCMP_ACT_ERRNO` default; exposed via `runtime.seccomp_profile: strict`; builtin profile existence validated at startup
- feat: **base image digest pinning** — Alpine image pinned by SHA-256 digest in `Containerfile.logger` and template Containerfile; overridable via `--build-arg ALPINE_IMAGE`
- feat: **SECURITY.md** — responsible disclosure policy, supported versions, scope definition separating carranca vulnerabilities from operator misconfigurations
- feat: **integration test CI** — weekly `make test-all` workflow on GitHub Actions with container runtime
- feat: **UID/namespace documentation** — architecture doc updated with agent UID model across Docker and rootless Podman
- docs: README updated with example session output, preemptive FAQ, and log verification examples
- docs: trust model and configuration docs updated for IPv6, strict seccomp, and digest pinning
- test: hardening tests for digest pinning, IPv6 bracket parsing, and seccomp strict profile

## 0.17.3
- docs: updates reame structure and adds phase 8 to roadmap
- docs: index links to repo

## 0.17.2
- fix: **HMAC/checksum chain broken across subshells** — `PREV_HMAC` and `_PREV_CHECKSUM_HASH` were shell variables (process-local), so background file watchers (`inotifywait`, `fswatch`, `fanotify`) forked with stale chain state; replaced with file-backed state read/written inside the existing `flock` block, matching how the seq counter already works
- test: add `test_log_verify.sh` — 13 tests covering write→verify roundtrip: sequential writes, cross-subshell writes, concurrent subshell writes, tamper detection, reorder detection, and deletion detection

## 0.17.1
- docs: fix stale roadmap — mark Phase 6 complete, update descriptions to match implementation (no `--non-interactive` flag, correct `--pretty` semantics, iptables not nftables)
- docs: fix ci.md placeholder URL (`yourorg/carranca` → `pboueke/carranca`) and simplify session ID discovery scripts
- docs: update configuration.md Containerfile example to match actual template (`lib/json.sh`, `iptables`, `/home/carranca`)
- docs: add commented-out `orchestration` and `environment` stubs to full `.carranca.yml` example in configuration.md
- docs: add `environment` sections to all persona examples demonstrating `passthrough`, `env_file`, and `vars` mechanisms
- docs: add PATH persistence note to README quick start; note local-only nature of technical reference link
- docs: update CONTRIBUTING.md to remove stale Docker-only workaround notes
- chore: switch changelog headers from `## [X.Y.Z] - date` to `## X.Y.Z`; update all version parsers (Makefile, pre-commit hook, badge updater, doc page builder)
- chore: expand Makefile `SHELL_SRC` and `SHELL_RUNTIME` to cover all shell scripts (74 files linted, up from ~40)
- chore: add missing agent Containerfile templates to `CONTAINERFILES` lint list
- chore: make `build` and `clean` Makefile targets auto-detect podman/docker instead of hardcoding docker
- chore: fix `test-all` help text to say "Docker or Podman"

## 0.17.0
- feat: **operator-provided environment variables** — new `environment` config section passes env vars from the host into agent containers via three mechanisms: `passthrough` (forward named host vars), `env_file` (load from a `.env` file), and `vars` (define directly in config); priority: vars > env_file > passthrough
- feat: **env_file parser** — standard `.env` format with `#` comments, `export` prefix, single/double quoted values, blank line handling; invalid variable names are rejected with warnings
- feat: **env validation at startup** — `carranca_env_validate` checks passthrough names and env_file existence during config validation; bad names fail fast, missing files abort before container launch
- docs: `environment.passthrough`, `environment.env_file`, and `environment.vars` fields added to `doc/configuration.md` with examples
- test: 918 tests, 44 suites, 0 failures, 100% function coverage (147/147)

## 0.16.1
- fix: **config sandbox hardened** — `carranca config` now applies `--cap-drop ALL`, `--read-only` root FS, seccomp profile, and AppArmor profile, matching the `carranca run` sandbox
- fix: **IPv6 network policy safety** — `run.sh` filters `getent ahosts` to IPv4 only with degradation warning; `network-setup.sh` has defense-in-depth check rejecting IPv6 entries; prevents ambiguous `IP:PORT` serialization and unenforced egress via IPv6
- fix: **allowlist-based config redaction** — replaced brittle `grep -vE` denylist with awk allowlist; only `agents`, `runtime`, and `volumes` sections pass through; `runtime.network` allow-list details stripped; unknown future sections denied by default
- test: 877 tests, 43 suites, 0 failures, 100% function coverage (142/142)

## 0.16.0
### Phase 6 — Ecosystem and integration

- feat: **`carranca diff`** — new command comparing two sessions across duration, agent, commands, files, resources, network, and policy; compact tab-separated default output, `--pretty` for human-readable format; supports cross-repo comparison via `--repo-a`/`--repo-b`
- feat: **`--timeout <seconds>`** on `carranca run` — CLI convenience for `policy.max_duration`; when both are set the minimum wins
- feat: **exit code 124 for timeouts** — sessions killed by `max_duration` now return 124 (matching `timeout(1)` convention) instead of the shell-wrapper's generic exit code; exit code 71 (logger loss) takes priority
- feat: **multi-agent orchestration** — run multiple agents in a single session with `orchestration.mode: pipeline|parallel`; each agent gets its own container, FIFO, logger, and security boundary
- feat: **workspace isolation** — `orchestration.workspace: isolated` gives each agent a `cp -a` copy of the workspace; pipeline mode supports `merge: carry` (next agent sees previous changes) or `merge: discard`
- feat: **orchestrator logging** — multi-agent sessions produce `*.orchestrator.jsonl` with per-agent start/stop events and overall session result; `carranca log` and `carranca status` detect and summarize orchestrated sessions
- refactor: **session lifecycle extraction** — core container operations (build, logger start, FIFO wait, observer start, agent run, post-agent checks) extracted from `cli/run.sh` into reusable functions in `cli/lib/lifecycle.sh`; `run.sh` reduced by ~200 lines
- refactor: **prefix-based session stop** — `carranca_session_stop`, `is_active`, and `exists` now enumerate containers by session prefix instead of fixed suffixes; supports both single-agent and multi-agent sessions
- docs: **CI/CD integration guide** (`doc/ci.md`) — headless execution, timeout, exit codes, session log artifacts, GitHub Actions example
- docs: **multi-agent guide** (`doc/multi-agent.md`) — config schema, pipeline vs parallel, workspace isolation, security model, examples
- docs: **roadmap updated** — central log aggregation (7.1) and plugin API (7.2) moved to new Phase 7
- docs: exit code table added to `doc/usage.md`; `diff` command documented; `orchestration.*` fields added to `doc/configuration.md`
- test: 725 tests, 34 suites, 0 failures

## 0.15.4
- fix: **config trust boundary** — agent container can no longer read `.carranca.yml` or `.carranca/` during `carranca run`; `.carranca/` hidden via tmpfs overlay, `.carranca.yml` hidden via `/dev/null` bind mount; prevents agents from learning network rules, watched paths, hooks, and timer limits
- fix: **config agent policy redaction** — `carranca config` now strips policy-sensitive fields (watched_paths, policy.*, observability.*) from `.carranca.yml` before mounting into the config agent container; agent sees only agents, runtime, and volumes sections
- chore: remove unused `plan` skill — was copied to `.carranca/skills/carranca/plan/` on init but never referenced by any agent prompt; `confiskill` (actively used by `cli/config.sh`) is preserved
- chore: remove orphan `.carranca/skills/plan/SKILL.md` (duplicate outside managed subdirectory)
- test: new `test_config_runner.sh` — 10 tests covering all 5 driver branches, missing prompt file, special chars, empty prompt
- test: new `test_shell_wrapper.sh` — 19 tests covering fail_closed behavior, write_event FIFO paths, FIFO wait loop, event JSON structure, heartbeat format
- test: new `test_network_setup.sh` — 29 tests covering _log, _fail_closed, _emit_enforcement_failure behavior, and full script structure verification
- test: `test_run.sh` updated — verifies agent sees empty `.carranca/` and empty `.carranca.yml`
- fix: **glob degradation warning** — `carranca run` now prints a visible warning at session start when glob patterns in `watched_paths` cannot be enforced as read-only
- fix: **degradation summary** — consolidated warning before "Agent ready" when security features degrade (rootless Podman network fallback, glob enforcement gaps)
- fix: **eval trust documentation** — `shell-wrapper.sh` and `config-runner.sh` `eval` usage documented as intentional (operator-authored config, not agent-controlled); added to `doc/trust-model.md` threat table
- fix: **test_kill.sh flaky timing** — wait for both agent containers before testing kill; prevents race where second session isn't ready
- test: `test_config.sh` updated — verifies policy redaction (agent cannot see docs_before_code, tests_before_impl)
- test: 767 tests, 39 suites, 0 failures, 100% function coverage

## 0.15.3
- docs: move persona configuration examples out of `doc/configuration.md` into standalone directories under `doc/examples/`
- docs: add one example per persona with `.carranca.yml`, `.carranca/Containerfile`, and a persona-specific README
- docs: reference the new examples directory from README, objective.md, usage.md, configuration.md, and regenerate `doc/page/index.html`

## 0.15.2
- fix: **JSON injection** — RFC 8259 compliant `json_escape()` in new shared `runtime/lib/json.sh`; applied to all JSON producers: fanotify-watcher.c, strace-parser.sh, observer.sh, logger.sh, shell-wrapper.sh
- fix: **fanotify-watcher.c** — add `json_escape_string()` C function for path escaping; harden readlink bounds check; skip events on buffer overflow
- fix: **network-setup.sh fail-closed** — exit 1 when iptables is unavailable or fails instead of silently running with full network access; opt-in `CARRANCA_NETWORK_ALLOW_DEGRADED` preserves old behavior
- fix: **DNS egress restriction** — filtered network mode now pins DNS (port 53) to container resolver IPs from `/etc/resolv.conf` instead of allowing any destination
- fix: **config parser fail-closed** — abort when security-critical nested keys (`runtime.network.default`, `policy.filesystem.*`, `policy.resource_limits.*`) are present but yq is unavailable
- fix: **extra_flags validation** — allowlist for `runtime.extra_flags` and `runtime.logger_extra_flags`; blocks `--privileged`, `--cap-add`, `--security-opt`, etc.; override with `--trust-repo-flags`
- fix: **config value validation** — `runtime.network`, `policy.max_duration`, `runtime.cap_add`, `runtime.seccomp_profile`, `runtime.apparmor_profile` now validated at startup
- fix: **symlink resolution in watched paths** — `realpath` resolves symlinks before bind-mount setup; paths resolving outside workspace are rejected
- fix: **seccomp denylist expansion** — 28 additional blocked syscalls including bpf, io_uring, userfaultfd, keyctl, perf_event_open, kexec, process_vm_readv/writev
- fix: **AppArmor profile tightened** — removed blanket `/** r` read; granular read allowlist for runtime dependencies; added deny rules for /etc/shadow, /root, /proc/kcore, /sys/firmware
- fix: **fail-closed logging** — FIFO timeout and mid-session logger loss now report "fail closed" reason in output
- fix: **logger.sh JSON guards** — write_log and _handle_file_event verify line ends with `}` before string surgery; inotifywait switched from JSON --format to TSV post-processing for safe path escaping
- fix: **checksum file protection** — `chattr +a` attempted on checksum file; checksum chain added (each entry hashes previous entry); backwards-compatible verification
- fix: **session ID entropy** — increased from 32 bits (8 hex chars) to 64 bits (16 hex chars)
- fix: **millisecond timestamps** — all event producers now use `%S.%3NZ`; FIFO validation tightened to ±2s future / 30s regression
- fix: **FIFO permissions** — changed from 0666 to 0620 (owner rw, group write)
- fix: **observer token validation** — hex-only check (`[0-9a-fA-F]+`) before interpolation in strace-parser.sh and observer.sh
- docs: archive signature limitations documented in code and session-log.md
- docs: session ID and timestamp format updates across architecture.md, session-log.md, page/index.html
- test: 652 tests, 33 suites, 0 failures, 93% function coverage
- test: new tests for json_escape (9), json_validate_line (4), config parser fail-closed (4), FIFO permissions, millisecond timestamps

## 0.15.1
- docs: rename `doc/vision.md` to `doc/objective.md` and rewrite it around current positioning, target users, non-goals, and comparison with other sandbox models
- docs: remove phased-development framing from all docs except `doc/roadmap.md`; present Carranca as a current-state runtime across README, trust model, usage, session log, and generated reference page
- docs: restructure the trust model so limitations and non-goals no longer list already-shipped capabilities under "does not provide"
- docs: regenerate `doc/page/index.html` from the updated markdown sources
- docs: add search/social metadata and JSON-LD to the generated docs page for better discoverability without hidden text

## 0.15.0
- feat: **capability drop** — `runtime.cap_drop_all: true` (default) adds `--cap-drop ALL` to the agent container; `runtime.cap_add` becomes a strict allowlist applied after the drop
- feat: **read-only root filesystem** — `runtime.read_only: true` (default) adds `--read-only` with explicit tmpfs mounts for `/tmp`, `/var/tmp`, `/run`; when cache is disabled, `/home/carranca` gets a tmpfs mount
- feat: **seccomp filtering** — default seccomp profile at `runtime/security/seccomp-agent.json` blocks dangerous syscalls (ptrace, mount, unshare, reboot, module loading, pivot_root, swapon/swapoff, sethostname/setdomainname, setns); configurable via `runtime.seccomp_profile`
- feat: **AppArmor reference profile** — `runtime/security/apparmor-agent.profile` shipped as opt-in reference; configurable via `runtime.apparmor_profile`
- feat: **FIFO forgery detection** — `_validate_fifo_event()` in logger validates every FIFO event: required fields, timestamp bounds (before session, future, regression), seq/hmac injection stripping, source impersonation detection; emits `integrity_event` entries
- feat: **independent observer sidecar** — `observability.independent_observer: true` launches a third container with `--pid=host` and `CAP_SYS_PTRACE` that runs execve tracing and network monitoring outside the agent's namespaces; observer events authenticated via shared token on `/state/` (inaccessible to agent)
- feat: **cross-referencing** — logger compares shell_command and execve_event timestamps at session end with greedy 1:1 matching (±3s window); flags anomalies as best-effort heuristics for human review
- feat: **shared strace parser** — `runtime/lib/strace-parser.sh` extracted from logger.sh; sourced by both logger (legacy path) and observer (independent path)
- feat: `integrity_event` JSONL event type with `reason` and `raw_source` fields; `!` glyph in `--timeline`
- feat: observer lifecycle events (`observer_start`, `observer_stop`) in session log
- feat: session cleanup updated to stop observer container between agent and logger teardown
- docs: roadmap updated to reflect completed hardening work
- docs: trust model updated — design assumption expanded for untrusted agents; threat table reflects honest scope of each mitigation
- docs: architecture updated with observer sidecar and agent hardening flags
- docs: session-log updated with `integrity_event` type, observer source provenance, and cross-reference reasons
- docs: configuration updated with `runtime.cap_drop_all`, `runtime.read_only`, `runtime.seccomp_profile`, `runtime.apparmor_profile`, `observability.independent_observer`
- test: 562 tests, 28 unit suites, 0 failures
- test: new suites — `test_cap_drop.sh`, `test_seccomp_profile.sh`, `test_fifo_validation.sh`, `test_observer.sh`, `test_strace_parser.sh`
- test: updated suites — `test_session.sh` (observer cleanup), `test_execve_parser.sh` (shared parser)

## 0.14.0
- feat: **resource limits** — `policy.resource_limits.{memory,cpus,pids}` passed as `--memory`, `--cpus`, `--pids-limit` container runtime flags; kernel enforces via cgroup limits
- feat: **OOM kill detection** — resource sampler polls cgroup `memory.events` for `oom_kill` counter increments; emits `policy_event` with `action: oom_kill`
- feat: **time-boxed sessions** — `policy.max_duration` (seconds) triggers FIFO removal after the wall-clock limit, which activates the agent's fail-closed watchdog and terminates the session
- feat: **filesystem access control** — `policy.filesystem.enforce_watched_paths: true` bind-mounts `watched_paths` directories and files as read-only overlays; glob patterns degrade gracefully (monitored but not enforced)
- feat: **technical policy hooks** — `policy.docs_before_code` and `policy.tests_before_impl` now accept `enforce` (block commit), `warn` (allow + log), or `off`; enforced via git `core.hooksPath` pointing to carranca-managed pre-commit hook injected into the agent container
- feat: **fine-grained network policies** — `runtime.network` supports an object form (`default: deny` + `allow:` list) alongside the existing boolean; implemented via iptables OUTPUT DROP + per-IP allow rules in `network-setup.sh`, a privilege-dropping entrypoint wrapper
- feat: **`policy_event` event type** — new JSONL event for all enforcement actions with `policy`, `action`, and `detail` fields; `P` glyph in `--timeline`; counted in session summary
- feat: **`network-setup.sh`** — agent entrypoint wrapper that runs as root, applies iptables rules, creates a matching user via `adduser`, then drops privileges with `su-exec` (fallback: `su`) before exec-ing shell-wrapper
- feat: rootless Podman graceful degradation for network policies (falls back to `--network=none`; clears policy env vars so logger does not emit false-positive enforcement events)
- feat: `policy.*` keys added to global config fallback alongside `runtime.*`, `volumes.*`, and `observability.*`
- docs: `policy_event` documented in session-log.md with field reference and provenance table entries for `pre-commit-hook` and `network-setup` sources
- docs: all policy fields documented in configuration.md; `runtime.network.default` restricted to `deny` only
- docs: trust model updated — "Technical policy enforcement" moved from "Not provided" to "Provided"
- docs: architecture.md updated with `network-setup.sh` conditional entrypoint
- docs: roadmap updated to reflect completed policy-enforcement work
- docs: move the changelog to `doc/CHANGELOG.md` and update contributor/versioning docs to use the new canonical path
- test: 504 tests, 23 unit suites, 100% function coverage
- test: new suites — `test_policy_resource_limits.sh`, `test_policy_timer.sh`, `test_policy_filesystem.sh`, `test_policy_hooks.sh`, `test_policy_network.sh`
- test: updated suites — `test_timeline.sh` (policy P glyph), `test_resource_sampler.sh` (policy_event counting in summary), `test_config.sh` (policy global fallback)

## 0.13.0
- feat: add `carranca log --timeline` for ASCII timeline rendering of session events
- feat: add `execve` tracing via strace — captures all process execution in agent PID namespace (`observability.execve_tracing`)
- feat: add network connection logging by polling `/proc/net/tcp` (`observability.network_logging`)
- feat: add secret read monitoring via fanotify C binary — detects file reads on `watched_paths` (`observability.secret_monitoring`)
- feat: add resource consumption tracking via cgroup v2 stats (`observability.resource_interval`)
- feat: add `observability.*` config namespace with global fallback support
- feat: PID namespace sharing (`--pid=container`) when execve tracing or network logging is enabled
- feat: multi-stage Containerfile.logger build for fanotify-watcher C binary
- docs: add observability event types to session-log.md (execve_event, network_event, resource_event, file_access_event)
- docs: update trust model with deep observability capabilities and updated threat table
- docs: add observability config keys to configuration.md
- docs: roadmap updated to reflect completed observability work
- test: add coverage for timeline rendering, strace parser, network monitor, resource sampler, and fanotify integration
- test: 392 tests, 17 suites, 0 failures

## 0.12.0
- feat: add HMAC-signed event chain — per-session key signs each JSONL event with chained HMAC-SHA256; `carranca log --verify` validates the chain
- feat: add parallel SHA-256 checksum file for tamper detection when `chattr +a` is unavailable (rootless Podman, macOS)
- feat: add event provenance tagging — `source` field on all events distinguishes ground-truth observations from agent-reported data
- feat: add `carranca log --export` to produce self-contained signed archive (tar + HMAC signature) for compliance, forensics, and external storage
- feat: add `opencode` as a supported starter agent for `carranca init`
- feat: accept `opencode` as an explicit adapter and infer it from `adapter: default` when the command starts with `opencode`
- feat: run config agents with the `opencode` adapter through the argument-based prompt path
- fix: `carranca log --verify` now resolves the session log before verification (previously used unset variable)
- fix: install OpenCode from the official release binary instead of the broken npm wrapper package
- docs: update trust model with verified audit evidence, HMAC chain, checksum hardening, and log export
- docs: add event provenance trust table to session-log.md
- docs: roadmap updated to reflect completed audit-trail work
- docs: document `opencode` starter and adapter support across README and configuration docs
- docs: add `doc/vision.md` and link it from the README documentation index
- test: add coverage for HMAC functions, checksum verification, export archive, and provenance tagging
- test: add init, config, and help coverage for `opencode` starter and adapter flows
- test: 294 tests, 12 suites, 100% function coverage

## 0.11.0
- feat: add `runtime.cap_add` config — list of Linux capabilities passed as `--cap-add` flags to the agent container
- feat: wire up `watched_paths` — file events matching watched patterns are tagged with `"watched":true` in session logs
- feat: add agent, adapter, and engine metadata to session start events and log/status summary
- feat: add `--files-only`, `--commands-only`, and `--top N` filters to `carranca log`
- feat: add fswatch fallback for cross-platform file event monitoring
- feat: add global config at `~/.config/carranca/config.yml` for user-wide runtime and volume defaults
- feat: use `yq` as primary YAML parser when available, with awk fallback and schema compatibility warnings
- chore: replace TODOS.md with doc/roadmap.md for phased feature planning

## 0.10.0
- fix: detect and warn on cache ownership mismatch when switching between Docker and rootless Podman
- docs: rewrite CONTRIBUTING.md, README, architecture, configuration, session-log, and trust-model docs for accuracy and Podman-era terminology

## 0.9.0
- feat: add Podman and OCI runtime support with auto-detection (prefers Podman, falls back to Docker)
- feat: add `runtime.engine` config (`auto`, `docker`, `podman`) and `CARRANCA_CONTAINER_RUNTIME` env override
- feat: rootless Podman support with `--userns keep-id` for both logger and agent containers
- feat: add FIFO watchdog in agent shell-wrapper to fail closed when the logger disappears mid-session
- feat: version badge from CHANGELOG and HTML badge format in README
- fix: logger FIFO read loop exited on first timeout due to `!` inverting `$?` — sessions now survive slow container startup
- fix: logger and agent share the same user namespace on rootless Podman so the shared FIFO volume is accessible
- fix: use portable `-t` flag for container stop (replaces `--timeout` which Podman rejects)
- fix: test cleanup falls back to direct `rm` when `--cap-add LINUX_IMMUTABLE` is unavailable on rootless runtimes
- fix: `init --force` confirmation in fail-closed test so the agent Containerfile is actually created
- refactor: extract `cli/lib/runtime.sh` — all container commands go through runtime helpers with cached resolution
- refactor: rename `DOCKER_TTY_FLAGS` to `TTY_FLAGS` across `run.sh` and `config.sh`
- docs: update architecture, configuration, and README for runtime-agnostic terminology
- test: add unit coverage for runtime resolution, rootless detection, engine validation, and `fifo_is_healthy`
- test: update all integration and failure tests for runtime-agnostic container commands
- test: 316 tests, 18 suites, 100% function coverage (69/69)

## 0.8.0
- feat: add `carranca kill` to stop one exact session or all active Carranca sessions after confirmation
- feat: add shared session lifecycle helpers so `run`, `status`, and `kill` use the same container teardown logic
- fix: stop interrupted `carranca run` sessions cleanly so agent and logger containers do not remain running after `Ctrl+C`
- docs: update README, architecture, configuration, and session-log docs for session lifecycle and `kill` behavior
- test: add unit and Docker integration coverage for session helpers and `carranca kill`
- test: 278 tests, 18 suites, 100% function coverage (48/48)

## 0.7.0
- feat: add `carranca status` to show active sessions and the 5 most recent session logs for the current repo
- feat: add `carranca status --session <exact-id>` for detailed per-session status, including active state, summary, touched paths, and commands
- docs: update README command docs for the new `status` command and detailed session mode
- test: add unit and Docker integration coverage for status overview, detailed session output, recent-session limits, and missing-session failures
- test: 253 tests, 15 suites, 100% function coverage (39/39)

## 0.6.0
- feat: move project config to ordered `agents:` entries only and drop legacy single-agent config support
- feat: add canonical `--agent <name>` selection for `carranca init`, `carranca run`, and `carranca config`
- feat: add `carranca config --prompt <text>` so free-form operator requests are passed into the config-agent prompt
- fix: report the actual selected agent name in `carranca run` session output instead of the container name
- fix: install the Codex CLI in this repo's Carranca agent container so the configured `codex` agent runs successfully
- docs: update README, configuration, architecture, and session-log docs for multi-agent config, command help, and improved `carranca log` output
- docs: add repository `LICENSE` and Carranca artwork used in the README header
- test: expand unit, integration, and failure coverage for agent selection, prompt plumbing, and `agents:` validation
- test: 214 tests, 13 suites, 100% function coverage (35/35)

## 0.5.0
- feat: add `carranca log` to pretty-print the latest or selected session log for the current repo
- feat: improve `carranca log` with unique-path counts, file-event totals, top touched paths, and clearer agent-native edit summaries
- feat: add command-specific help routing via both `carranca help <command>` and `carranca <command> help`
- test: add unit, failure-mode, and Docker integration coverage for `carranca log`
- test: add coverage for help routing, sparse-session summaries, and log parsing helpers
- test: 191 tests, 13 suites, 100% function coverage (27/27)

## 0.4.0
- feat: add `carranca config` to launch the bound agent, apply `confiskill`, and propose `.carranca.yml` and `.carranca/Containerfile` updates
- feat: run `carranca config` with the same interactive TTY flow as `carranca run` so cached agent auth/session state is reused
- feat: mount Carranca-managed and user-managed skills separately inside the agent container
- fix: keep `carranca config` propose-only by sourcing built-in skills from the Carranca install instead of mutating the workspace before confirmation
- fix: validate unsupported `agent.adapter` values early and require a detected stack summary in generated proposals
- docs: document the `config` workflow, skill mounts, and interactive adapter behavior
- test: add integration, failure-mode, and unit coverage for `carranca config` and adapter resolution
- test: 132 tests, 10 suites, 100% function coverage (18/18)

## 0.3.0
- feat: switch the default agent command and project scaffold to Codex
- feat: run the agent container as the invoking host user and preserve supplemental groups
- feat: move the default agent home and cache mount to `/home/carranca`
- fix: make the shared logger FIFO writable across container user boundaries
- fix: install `bubblewrap` in Codex agent images for sandboxed execution
- test: cover host uid/gid mapping, supplemental groups, agent home, and FIFO permissions
- test: 108 tests, 9 suites, 100% function coverage (17/17)
- docs: update configuration and architecture docs for the Codex-based runtime defaults

## 0.2.0
- feat: persistent agent home directory across sessions (`volumes.cache` config)
- feat: custom volume mounts via `volumes.extra` config (e.g. SSH keys, reference docs)
- feat: YAML list parsing in config (`carranca_config_get_list`)
- feat: auto-detect TTY for non-interactive environments (tests/CI)
- fix: inline YAML comments no longer break config value parsing
- fix: logger graceful shutdown — `docker stop` (SIGTERM) instead of `docker rm -f` (SIGKILL)
- fix: logger read timeout allows SIGTERM trap to fire between reads
- fix: shell_command and agent_stop events now reliably appear in session logs
- feat: pre-commit hook auto-updates README test/coverage badges
- feat: test runner enforces 100% function coverage
- test: add unit tests for `carranca_log`, `carranca_die`, runtime helpers, hooks, badge update
- test: 93 tests, 9 suites, 100% function coverage (17/17)
- docs: document cache volumes, custom volumes, and badge workflow

## 0.1.0
- feat: add `carranca init` to scaffold project config with `--claude` and `--codex` flags
- feat: add `carranca run` to start interactive containerized agent sessions
- feat: two-container architecture (agent + logger) connected via FIFO, no compose
- feat: structured JSONL session logging with monotonic sequence numbers
- feat: shell command capture via instrumented shell wrapper
- feat: file mutation capture via `inotifywait` (best-effort, Linux)
- feat: fail-closed logging — agent stops if logger dies (broken pipe detection)
- feat: append-only log protection via `chattr +a` (when `CAP_LINUX_IMMUTABLE` available)
- feat: heartbeat mechanism (30s interval) to detect dead logger between commands
- feat: logger healthcheck gates agent startup (no FIFO race condition)
- feat: repo identity via git remote URL hash (12-char, with path fallback)
- feat: user-configurable agent Containerfile per project (`.carranca/Containerfile`)
- feat: `.carranca.yml` per-project configuration with runtime, policy, and watched paths
- feat: default `/plan` skill for docs-before-code workflow (removed in 0.15.4)
- feat: install/state/config separation (`~/.local/share/`, `~/.local/state/`, `~/.config/`)
- feat: Alpine-based container images (~7MB base)
- feat: interactive agent TTY via `docker run -it` (supports TUI agents like Claude Code)
- chore: add Makefile with lint, test, check, build, install, hooks, version targets
- chore: add ShellCheck linting for all bash scripts
- chore: add git pre-commit hook (validates semver + runs lint + unit tests)
- chore: add GitHub Actions CI (lint, unit tests, integration tests)
- chore: add `.gitignore`, `.editorconfig`, `.shellcheckrc`, `.yamllint.yml`
- docs: add `doc/` with architecture, configuration, session-log, trust-model, versioning
- docs: add CONTRIBUTING.md with project conventions
- test: add unit tests for config parsing, identity, and utilities
- test: add integration tests for init and run lifecycle
- test: add failure mode tests for preconditions and degraded mode
