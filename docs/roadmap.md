# Roadmap

## Open items

- [x] Re-login to Claude Code on the server (`claude`, then `/login`).
- [x] `gh auth login` on the server (HTTPS), so `agent new owner/repo ...` can clone and push.
- [x] Run one real agent end to end and confirm the hooks move it working, needs-you, done (verified 2026-10-13).
- [ ] Pick the first real project and point `agent` at it.

## Server housekeeping still open

- [ ] BIOS: Restore on AC/Power Loss set to Power On (set; not yet tested with a real power cut).
- [ ] Bind Redis and MariaDB to loopback and require authentication, or remove them if unused.
- [ ] Backups for anything on the server that can't be recreated.
- [ ] Prefer wired Ethernet over Wi-Fi for the server.

## v1: sandbox for true fire-and-forget

Built: `agent new --sandbox` (see [agent-harness.md](agent-harness.md#sandbox-mode-v1-agent-new---sandbox)).

- [ ] Create the token (`claude setup-token`, `agent token set`) and run one real sandboxed agent end to end,
      confirming no trust or onboarding dialog appears.
- [ ] Decide whether `--sandbox` should become the default for unattended work.
- [ ] Restricted network allowlist (Claude API, GitHub read, package registries) via a filtering proxy.
- [x] Pin the image's Claude Code and uv versions instead of `latest` (the node base image and pstack are still unpinned).

## Later

- **Task queue (partly done):** `agent-inbox` takes requests from a sandboxed Claude session, and `agent-next` feeds it from a plan's task cards as their dependencies merge. Still to do: a GitHub issue labelled `agent` triggers a runner on the server, which makes a worktree, works the task, and opens a PR. A self-hosted Actions runner could be the trigger.
- **Scheduled agents** via `systemd` timers: dependency bumps, flaky-test triage, health checks, daily digests.
- **Builder plus reviewer (partly done):** `agent-review` gates PRs on the repo's tests passing, flags diffs that delete or weaken tests, and runs the repo's own end-to-end check (`VERIFY_CMD`, with a guard on the script that defines it). Still to do: a second reviewer with a fresh context (a Claude agent, or a local model that may only downgrade a verdict to manual review, never approve one).
- **Phone push** when an agent finishes or is blocked (e.g. ntfy over Tailscale).
- **A real "stuck" signal:** a hook for API and auth errors, so those stop showing as `working`.
- **Sidecar models:** a small local model (Ollama in a GPU container) for triage, summaries and embeddings; see [local-models.md](local-models.md).
- **Status page** of running agents and their last progress line.

## Risks to design around

- **Prompt injection** from web pages and dependency READMEs: keep unattended agents away from secrets and from the Samba-mounted data; mount it read-only where needed.
- **Blast radius:** nothing an agent pushes reaches `main` without review (branch protection).
- **Cost:** unattended means nobody is watching the meter. Sandbox agents now stop at a runtime limit (8h by default, `--max-runtime`); a turn or token limit is still to do, and four agents share one subscription's usage.

## Open questions

- Which project goes first, and how many agents does it really need in parallel?
- Keep the shared subscription login, or move the server to a separate API key later?
