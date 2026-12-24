# isengard

A home server for running long-lived coding agents, plus the small tool used to manage them.

The server is an old desktop (Ryzen 9 5900X, 31 GB RAM, RTX 3060 Ti 8 GB, Fedora) turned into a headless box.
It is reached over Tailscale and runs Claude Code agents, each in its own git worktree and tmux session.

## Layout

| Path | What it is |
|---|---|
| [`bin/agent`](bin/agent) | The agent manager (bash). One worktree + tmux session per agent. |
| [`bin/agent-inbox`](bin/agent-inbox) | Lets a sandboxed Claude session request sandboxed agents, read their diffs, and open draft PRs through a request directory; a host-side watcher validates each request and does the work. |
| [`bin/agent-next`](bin/agent-next) | Dispatches a plan: reads task cards (front matter with deps) from a repo's `tasks/`, derives each task's state from PRs and the inbox, and submits the ready ones to `agent-inbox`. |
| [`bin/agent-review`](bin/agent-review) | On a timer, runs each repo's tests on finished sandbox agents' branches (in a network-less container) and asks `agent-inbox` for a draft PR when they pass; flags the rest. |
| [`bin/agent-notify`](bin/agent-notify) | Pings you (ntfy or a command of your choice) when an agent finishes, needs you or looks stuck, and when an inbox PR opens or fails. |
| [`systemd/`](systemd), [`scripts/install-inbox.sh`](scripts/install-inbox.sh), [`scripts/install-notify.sh`](scripts/install-notify.sh), [`scripts/install-next.sh`](scripts/install-next.sh), [`scripts/install-review.sh`](scripts/install-review.sh) | The watchers' user units and installers. |
| [`sandbox/`](sandbox) | Image sources for sandboxed agents (Containerfile, in-container hook, baked Claude config). |
| [`scripts/install-agent.sh`](scripts/install-agent.sh) | Installs `agent` to `~/.local/bin`, copies the sandbox sources, runs first-time setup. |
| [`tests/lifecycle.sh`](tests/lifecycle.sh) | End-to-end test of `agent` using a fake agent (no API usage). |
| [`tests/sandbox.sh`](tests/sandbox.sh) | Same for `--sandbox`: a fake agent in a real container. |
| [`tests/inbox.sh`](tests/inbox.sh) | `agent-inbox` validation, launch, diff and PR rules, with a fake `agent`. |
| [`tests/next.sh`](tests/next.sh) | `agent-next` board states, dispatch, cap, retries and gh failure, with a fake `gh` and `agent`. |
| [`tests/review.sh`](tests/review.sh) | `agent-review` verdicts, test containers, PR text, limits and opt-in rules, with a fake `agent` and `podman`. |
| [`tests/runtime.sh`](tests/runtime.sh) | The sandbox runtime limit: the `--timeout` flag, duration parsing, and timed-out vs idle-and-done vs early exit, with a fake `podman`. |
| [`tests/notify.sh`](tests/notify.sh) | `agent-notify` event handling, rate limits and channels, with a fake sink and curl. |
| [`docs/server-setup.md`](docs/server-setup.md) | Runbook: how the server was set up, in order, with the gotchas. |
| [`docs/agent-harness.md`](docs/agent-harness.md) | How `agent` works: statuses, hooks, allowlist, limits, rough edges. |
| [`docs/local-models.md`](docs/local-models.md) | What fits in 8 GB of VRAM, and what hardware upgrades would change. |
| [`docs/roadmap.md`](docs/roadmap.md) | What's next and open questions. |

## Quick start (on the server)

```bash
scripts/install-agent.sh          # one time
claude                            # then /login, once, if the login has expired
gh auth login                     # once, for cloning and pushing

agent new owner/repo fix-bug "Fix the failing test in tests/test_x.py"
agent ls                          # status of every agent
agent peek fix-bug                # glance at recent output
agent attach fix-bug              # watch live (detach: Ctrl-b d)
agent diff fix-bug                # what it changed
agent rm fix-bug                  # stop it, remove the worktree (branch kept)
agent update                      # sync the installed agent with the latest on GitHub (-n to just check)
agent clean                       # after the PR merges: remove merged agents and their branches (-n to preview)

# unattended, in a container with no prompts and no GitHub credentials:
agent new --sandbox owner/repo fix-bug2 "Fix it"
agent pr fix-bug2                 # pull its work out, push the branch, open a PR
```

For long prompts, skip the command-line argument:

```bash
agent new --sandbox --edit owner/repo fix-bug      # write the prompt in $VISUAL/$EDITOR
agent new --sandbox --file prompt.md owner/repo fix-bug
agent new owner/repo fix-bug - < prompt.md         # or from stdin
```

If you connect with an editor that supports remote sessions, point `EDITOR` at it
(e.g. `export EDITOR="code --wait"` on the server) so `--edit` opens in a real editor.

Run the self-tests any time with `tests/lifecycle.sh` and `tests/sandbox.sh`.

## Status

v0 works end to end, including a live Claude agent on the server (status hooks, permission stops, cleanup).
v1 (`--sandbox`) works with a scripted agent in a real container; a live run needs a Claude token (`agent token set`).
See the [roadmap](docs/roadmap.md).
