# Objective

Carranca is a workflow, policy, and audit layer that wraps coding-agent
execution inside operator-controlled containers, whether on a developer's
local machine or in CI and headless automation. It makes day-to-day development
with coding agents more practical and disciplined, giving engineers reviewable
evidence, bounded execution controls, and live session visibility without giving up
repo context.

Carranca does not claim to replace stronger isolation substrates or
kernel-native telemetry; its execution boundary today is the container runtime
plus the hardening and observability it adds on top.

The goal is not just post-hoc transparency. It is to make agent sessions easier
to constrain, inspect, and reason about while they run: through isolated
execution via Podman or Docker, tamper-evident session logs and signed exports,
policy controls for network, filesystem, runtime duration, and resource usage,
and optional independent observation outside the agent's namespaces.

## Current position

Carranca sits above the raw execution substrate. It adds agent-specific
policy, audit, and session controls on top of that.
- It is complementary to stronger isolation technologies such as gVisor, Kata
  Containers, or Firecracker rather than a replacement for them
- It is also complementary to kernel-native telemetry and enforcement tools
  such as eBPF rather than an alternative to that class of tooling

Carranca already provides:

- **Verified audit evidence**: HMAC-signed session logs, checksum hardening,
  exportable archives, and provenance-tagged events
- **Deep observability**: shell-command capture, file mutation events, execve
  tracing, network connection logging, resource sampling, and secret-read
  monitoring
- **Technical policy controls and guardrails**: network filtering, resource
  limits, host-enforced time-boxed sessions, read-only overlays for watched
  paths, and cooperative pre-commit policy hooks (host/CI checks provide hard
  commit gating)
- **Adversarial hardening**: all capabilities dropped, read-only root
  filesystem, seccomp filtering, FIFO forgery detection, and an independent
  observer sidecar for cross-referencing agent-reported events against
  kernel-observed activity
- **Operational isolation**: dedicated agent/logger/observer containers,
  fail-closed session shutdown, and per-project agent images and configuration

This means Carranca is beyond a transparency-only wrapper. The current product
is a local runtime for people who need coding agents to stay useful without
becoming opaque, while keeping the distinction clear between:

- the underlying isolation substrate
- Carranca's policy and audit layer above it
- the host-level trust assumptions documented in the trust model

## Who Carranca is for

Carranca is a strong fit when the operator wants to keep control over the
runtime rather than outsource that control to a hosted sandbox provider.

- **Security and compliance teams**: need tamper-evident audit records and a
  tighter execution boundary around AI-assisted development
- **Platform and developer-experience engineers**: want explicit resource,
  network, filesystem, and image controls around local agent workflows
- **Engineering managers and tech leads**: need sessions to be reviewable,
  reproducible, and bounded by technical policy
- **Regulated or client-sensitive teams**: need signed logs, bounded runtime
  behavior, and traceable operator activity
- **CI/CD pipelines and automation**: need unattended agent tasks (code
  review, generation, analysis) to run inside the same sandbox with bounded
  execution, controlled secret exposure, and auditable session logs
- **Security-conscious individual engineers**: want local coding agents with a
  smaller blast radius than a normal unrestricted shell session

## Who Carranca is not for

Carranca is not the best fit when the main problem is something other than
local, auditable, policy-aware agent execution.

- Teams that want a fully managed cloud execution platform instead of operating
  agent containers on their own machines or infrastructure
- Users who need strong non-Linux parity today; macOS and Windows support
  remain experimental, especially for file-event coverage
- Teams looking for a generic browser, desktop, or VM sandbox rather than a
  code-in-repository runtime
- Teams whose main requirement is the strongest possible workload boundary from
  hardware virtualization or microVMs alone, without much need for
  agent-specific policy, audit, or repo-scoped workflow controls
- Workflows that need formal remote attestation, centralized control planes, or
  fleet orchestration out of the box; those sit in Carranca's future ecosystem
  layer rather than the current runtime core
- Users who mainly want faster remote compute or disposable preview
  environments and do not care much about local auditability or guardrails

## Comparison with other agent sandboxes and substrates

Carranca fits a different operating model from most cloud-first agent
sandboxes.

- **Carranca vs hosted code sandboxes**: products such as E2B, Daytona, and
  Modal Sandboxes emphasize disposable remote environments, API-driven
  provisioning, and hosted execution. Carranca instead centers on
  operator-controlled local or self-hosted container execution with persistent
  repo context, signed local evidence, and repo-specific policy controls.
- **Carranca vs simple container wrappers around an agent CLI**: Carranca adds
  a separate logger, optional observer sidecar, fail-closed logging, HMAC-based
  tamper detection, and policy enforcement rather than only "run the agent in a
  container."
- **Carranca vs general-purpose VM or browser isolation**: Carranca is narrower
  and more opinionated. It is optimized for coding agents working inside a real
  repository, not for broad desktop isolation or remote browsing tasks.

The tradeoff is deliberate: Carranca gives up some convenience and cloud-scale
abstractions in exchange for stronger operator control over a local coding
workflow. It also gives up the stronger isolation properties of VM and microVM
substrates in exchange for a simpler direct-container operating model today.

## Personas That See Value

Concrete `.carranca.yml` and `.carranca/Containerfile` examples for these
personas live under [examples/](examples/).

- **A platform engineer** hardens agent access to production deployment repos
  with network allow-lists, read-only secret paths, and session duration caps
- **A security engineer** reviews signed session logs and cross-references them
  against observer events during an incident or policy exception review
- **A regulated-team lead** needs AI-assisted changes to remain attributable and
  reviewable before code enters a controlled delivery process
- **A consultant working on client code** wants local agent assistance without
  giving a third-party hosted sandbox direct access to the client repository
- **An open-source maintainer** wants external agent-generated patches to be
  reviewable with more context than a bare git diff
- **A forensic analyst or incident responder** replays prior sessions from log
  exports to understand what an agent ran, touched, or attempted to access
- **A CI pipeline operator** runs automated agent tasks (PR review, code
  generation, analysis) inside carranca with bounded execution, secret
  isolation, and session evidence as CI artifacts

## What remains ahead

The remaining roadmap is about ecosystem and integration work rather than core
runtime capabilities. See [roadmap.md](roadmap.md) for planned future work.
