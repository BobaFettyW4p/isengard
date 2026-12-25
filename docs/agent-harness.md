# Agent harness (v0)

`bin/agent` runs each Claude Code agent as **a git worktree plus a tmux session**. Watching an agent and
leaving it alone are the same thing: attach to look, detach to walk away. 2 to 4 agents at once is the intended range.

## Commands

```
agent new [--sandbox [--max-runtime <dur>]] [--edit | --file <path>] <repo> <name> [task... | -]
                                    new agent; task becomes the first prompt. For long prompts:
                                    --edit opens $VISUAL/$EDITOR, --file reads a file, "-" reads stdin
agent ls                            status, age and last output line for every agent
agent peek <name> [lines]           print recent terminal output without attaching
agent attach <name>                 attach to the tmux session (detach: Ctrl-b d)
agent diff <name>                   commits and changes on the agent's branch
agent push <name>                   push the agent's branch using the host's GitHub login
agent pr <name> [gh args]           push, then open a PR against the default branch
agent log [n]                       recent needs-you / done / timed-out events
agent rm <name> [--force]           stop it, remove the worktree, keep the branch
agent clean [-n] [name...]          after a merge: remove agents whose PR is merged and delete their branch
agent setup                         create ~/agents, default allowlist, install hooks and pstack
agent update [-n]                   sync the installed agent with the remote (-n: just check)
agent image build                   build the sandbox image
agent token set|status|rm           manage the Claude token the sandbox uses
```

`agent update` fetches the remote, checks it out into `~/agents/self` and re-runs `scripts/install-agent.sh`, which also
re-installs each companion tool that is already installed (`agent-inbox`, `-next`, `-notify`, `-review`, through its own
`scripts/install-<tool>.sh`, so the systemd units are refreshed and `agent-notify` is restarted). A tool you never
installed is left alone. If one of those installs fails, the rest still run, `agent update` exits non-zero, and
`~/agents/version` is not advanced, so the next `agent update` tries again.

`<repo>` can be `owner/name` (cloned with `gh`), a git URL, a name already under `~/agents/repos`, or a path to a local repo.
`<name>` is `[a-z0-9-]+`. Set `AGENT_CMD` to run something other than `claude` (the self-test uses this).

## What `agent new` does

1. Resolves or clones the repo into `~/agents/repos/<repo>`.
2. Creates a worktree at `~/agents/work/<repo>-<name>` on a new branch `agent/<name>`, from the remote's default branch
   (`origin/HEAD`), with **no upstream**, so a plain `git push` behaves.
3. Copies `~/agents/allowlist.json` to the worktree's `.claude/settings.local.json` and adds that path to the repo's
   `info/exclude`, so it never shows up in git.
4. Starts `claude` in a detached tmux session `agent-<name>` under `systemd-run --user --scope` with
   `MemoryMax=8G` and `CPUQuota=800%` (override with `AGENT_MEM_MAX`, `AGENT_CPU_QUOTA`). A runaway agent is
   killed instead of taking the machine down.
5. Passes `AGENT_NAME` and `AGENTS_HOME` into the session so hooks know which agent they belong to.

## Statuses

| Status | Meaning | Set by |
|---|---|---|
| `working` | Running a prompt or tool | `UserPromptSubmit` and `PostToolUse` hooks |
| `needs-you` | Waiting on a permission prompt or question | `Notification` hook; also set at launch for a repo Claude hasn't trusted yet |
| `done` | Finished its turn | `Stop` hook |
| `exited` | The process ended (the tmux pane is kept) | tmux pane state |
| `gone` | The tmux session no longer exists | tmux |
| `OFF-BRANCH` | The worktree is no longer on the agent's own branch | `agent ls`, checked live |

Claude's own "waiting for your input" idle reminder arrives as a `Notification` too; `agent hook` ignores it so it
doesn't overwrite `done`.

`agent setup` merges the four hooks into `~/.claude/settings.json` (existing settings are preserved, a timestamped
backup is made, and it is idempotent). Hooks do nothing for Claude sessions not started by `agent`, because they
check for `AGENT_NAME`.

## pstack

[pstack](https://github.com/cursor/plugins/tree/main/pstack) is a Claude Code plugin of engineering skills.
Both kinds of agent get it, and its skills are namespaced, e.g. `/pstack:poteto-mode <task>` (or `/pstack:poteto-help`).

- **Host agents:** `agent setup` runs `claude plugin marketplace add cursor/plugins` and
  `claude plugin install pstack@cursor-plugins` (user scope, in `~/.claude`). Best effort; if it fails, setup still
  completes and prints the command to run by hand. `AGENT_NO_PSTACK=1` skips it. Update with `claude plugin update`.
- **Sandbox agents:** the Containerfile installs it at image build time (the container has no GitHub credentials to
  fetch it later). `agent image build` again to pick up a newer version.
- It is not pinned; pin a ref in both places if you want reproducibility.
- `/pstack:setup-pstack` (model choices, written to `~/.claude/rules/pstack-models.md`) is interactive and not run for
  you. Without it pstack falls back to its defaults (agents' own model). Run it once on the host if you want it there.

State lives in `~/agents/state/<name>.env` and `<name>.status`; events in `~/agents/events.log`.

## Permissions: the allowlist

v0 has no sandbox. Safety comes from **pre-approving only safe commands and letting everything else stop and wait for you**:

```json
{
  "permissions": {
    "defaultMode": "acceptEdits",
    "allow": [
      "Bash(git status:*)", "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)",
      "Bash(git add:*)", "Bash(git commit:*)", "Bash(ls:*)", "Bash(grep:*)", "Bash(rg:*)",
      "Bash(pytest:*)", "Bash(uv run pytest:*)", "Bash(ruff:*)", "Bash(uv run ruff:*)",
      "Bash(npm test:*)", "Bash(npm run test:*)", "Bash(npm run lint:*)", "Bash(npm run build:*)",
      "Bash(make test:*)"
    ]
  }
}
```

File edits inside the worktree are auto-accepted. `git push`, installs, network access and anything unlisted prompt.
That is what makes "fire and forget" workable: an agent works as far as the allowlist goes, then blocks on a prompt
instead of doing something risky. Edit `~/agents/allowlist.json` to change the default for new worktrees.

## Branch guard

Agents never start on the default branch. `agent new` refuses, before creating a worktree, state file or tmux
session, if the branch it would use is `main`, `master`, or the repo's default branch (from `origin/HEAD`).
After creating the worktree it also checks what git actually checked out; if that isn't the agent's own
`agent/<name>` branch, it removes the worktree and refuses.

The guard is at start time. If an agent later switches its worktree to another branch, `agent ls` shows it as
`OFF-BRANCH` (with the branch it's on) instead of its normal status. That is a visibility flag, not prevention;
`git push` isn't on the allowlist, so a push still stops at a prompt. For a hard stop, enable branch protection on
the default branch in GitHub so direct pushes are rejected.

## Sandbox mode (v1): `agent new --sandbox`

For real fire-and-forget. The agent runs in a rootless Podman container with **no permission prompts**
(`--dangerously-skip-permissions`), because the container is the boundary instead of the allowlist.
Sandboxed agents show as `repo[sb]` in `agent ls`; `attach`, `peek`, `ls` and `log` work the same way
(the container runs in the same tmux session).

One-time setup on the server:

```bash
scripts/install-agent.sh      # also copies the image sources to ~/agents/sandbox
agent image build             # about 1 GB: node, git, uv, ripgrep, python, claude
claude setup-token            # long-lived, inference-only token (needs a Claude subscription)
agent token set               # paste it; stored as a Podman secret, never on a command line
```

Then: `agent new --sandbox owner/repo fix-it "task..."`, watch with `agent peek`/`attach`, and when it's done
`agent diff fix-it` and `agent pr fix-it`.

**What the container has:** its own single-branch clone of the repo mounted at `/work`, a per-agent state
directory at `/agent-state` (status and events), and the Claude token as an environment variable.
**What it doesn't:** your home directory, the real repo, other agents' clones, SSH keys, GitHub credentials,
any host config. It runs as the image's `node` user, mapped to your uid (`--userns=keep-id:uid=1000,gid=1000`) with all capabilities dropped,
`no-new-privileges`, and limits of 8 GB RAM, 8 CPUs and 2048 processes (`AGENT_SANDBOX_MEM`, `AGENT_SANDBOX_CPUS`).

**Commit identity.** The container has no git config of its own, so without one every `git commit` inside it fails
with "Author identity unknown" (an early run hit exactly this: the agent staged its file, never committed, and still
reported done). `agent new --sandbox` therefore passes `GIT_AUTHOR_*` and `GIT_COMMITTER_*` into the container. By
default that is the host's `git config --global user.name` plus your GitHub noreply address
(`<id>+<login>@users.noreply.github.com`, looked up with `gh api user`), so commits link to your account and no
personal email lands in a public repo. Override with `AGENT_GIT_NAME` and `AGENT_GIT_EMAIL`. If it can't work out an
identity it refuses to start rather than launching an agent that can't commit.

**Getting work out.** The host never runs git inside an agent-controlled directory, because repo-local config
(`core.fsmonitor`, filters, hooks) can execute commands. Instead:

- `agent diff`, `push`, `pr` and `rm` first run a throwaway container (no network, only the clone mounted) that
  writes a `git bundle` of the agent's branch. The host fetches that bundle with `fetch.fsckObjects` on.
  A bundle is plain data, so nothing from the clone runs on the host.
- Only `refs/heads/agent/<name>` is imported. An agent that rewrites `main` inside its own clone changes nothing
  in the real repo (verified by `tests/sandbox.sh`).
- `agent push` and `agent pr` run on the host with your `gh` login and push only the agent's branch.
  GitHub credentials never enter the container, and a PR is opened by you or, from a launcher session, through
  the inbox's `pr` request (see Inbox).
- `agent rm` pulls committed work into the host branch first, refuses if the clone has uncommitted changes
  (`--force` discards them), then removes the clone, container and state. The branch is kept.

**Status and events** come from `agent-hook` inside the image (the same hooks as v0), writing to
`~/agents/state/<name>.d/`, which `ls` and `log` read.

**Runtime limit.** A sandbox container is stopped after `AGENT_SANDBOX_MAX_RUNTIME` (default **8h**; seconds, `90m` or `8h`; `0` =
no limit; at most 30 days), or per agent with `agent new --sandbox --max-runtime <dur>`. Podman enforces it
(`podman run --timeout`), so it holds even if `agent`, tmux or the host's user session is gone, and an agent that finished
and is sitting idle is reaped by it too (its memory and CPU come back). The limit is recorded as `MAX_RUNTIME=` in
`state/<name>.env`. When the container ends, the tmux session runs `agent sandbox-exit <name> <exit code>`:

- killed at the limit while `working` or `needs-you`: the status becomes `timed-out` (so it is not left as a stale
  `working`, which would also trip the "may be stuck" ping), a `timed-out` event is written, and `agent-notify` sends
  a high-priority "hit its time limit". The clone and any commits are kept: `agent diff <name>`, then `agent pr` or
  start a follow-up. `agent-review` does not review it, because it did not finish;
- reaped at the limit after it had finished (`done`): nothing is lost, so nothing is said, and `agent-review` still reviews
  it (an `exited` agent whose last status was `done` counts as finished);
- any other end (a clean exit, a crash or out-of-memory kill well before the limit): not a timeout, no event.

`ls` shows a stopped agent as `exited`, whichever way it ended; `agent log` and the status file say why.

**Known limits of v1:**

- **Network is open** so installs and research work. A prompt-injected agent could send out anything it can
  see: the repo contents and the Claude token. The mitigation is that nothing else is in the sandbox.
- **The token is readable by the agent** (it needs it to call the API). It is inference-only and revocable;
  replace it with `claude setup-token` and `agent token set`.
- The helper containers for git run with SELinux labeling off so they can read a clone a running agent holds under
  a private label. They have no network and run only git.
- The image pins Claude Code (`CLAUDE_CODE_VERSION`) and `uv` in `sandbox/Containerfile`, so a rebuild gives the same tools; to update
  Claude Code, change that default, rebuild and run one agent. The node base image is a floating tag and the pstack plugin is
  not pinned. `podman image inspect isengard-agent --format '{{index .Config.Labels "org.isengard.claude-code-version"}}'` shows the pinned version.
- The sandbox starts with onboarding and folder trust pre-accepted in the image. That was checked up to the login
  step; confirm the first real run with a token reaches the prompt without a dialog.

## Folder trust

Claude Code asks "do you trust this folder?" the first time it runs in a repo. The answer is recorded against the
**main repo path**, so it happens once per repo, not per worktree (verified: a second worktree in the same repo skipped it).
For an untrusted repo, `agent new` marks the agent `needs-you` and prints a note; attach and accept once.

## Verified live

A real agent in a throwaway repo: wrote a file (auto-accepted), ran `date` (no prompt), and ended `done`. A follow-up
that ran `mkdir` flipped it to `needs-you` with the event logged; approving it returned it to `done`.
Claude Code auto-approves a few harmless read-only commands (such as `date`) on its own, so the allowlist only needs to
cover everything beyond those. The permission prompt also offers "always allow" and an "auto mode" option; v0 doesn't
use either.

## Known rough edges

- **"Last output" in `ls`** is scraped from Claude's terminal UI and is approximate. `peek` shows the real screen.
- **Some errors don't fire a hook.** An expired login left the status at `working` because `Stop` never ran. If an agent looks stuck, `peek` it.
- **Non-sandbox agents have no sandbox.** Their safety is the allowlist; use `--sandbox` for runs with no prompts.
- Agents share the server's single Claude login and usage limits, which is another reason to cap at 2 to 4.

## Testing

`tests/sandbox.sh` runs a scripted fake agent in a real container and checks isolation, hooks, bundle pull-back,
push (to a local bare origin) and teardown, plus a real container that is killed at `--max-runtime` and reported as
`timed-out`. It needs the image built.

`tests/runtime.sh` covers the runtime limit with a fake `podman` and a real tmux: the `--timeout` flag and duration parsing,
and what `agent sandbox-exit` does for a timeout, an idle finished agent, an early kill and a clean exit.

`tests/lifecycle.sh` drives a fake agent through working, needs-you and done in a temp `AGENTS_HOME`, and checks the
worktree, branch, allowlist, statuses, idle-reminder handling, event log, `peek`, and `rm` (dirty refusal and `--force`).
It makes no API calls and does not touch `~/agents` or `~/.claude`.

## Inbox: starting agents from a sandboxed Claude session

A Claude session under a strict sandbox cannot run podman or keep a tmux session alive, and should not be given
the means to: it reads untrusted content. `agent-inbox` is a narrow channel instead of a hole in the sandbox.

```
agent-inbox submit <repo> <task> <prompt-file>   # the sandboxed session; writes a request
agent-inbox status <task>                        # the sandboxed session; reads the outcome
agent-inbox run                                  # the host; systemd path + timer units run it
```

A request is two files in `~/agents/inbox/requests/`: `<task>.prompt` and `<task>.env` (one line, `REPO=<name>`).
`submit` writes them atomically. `run` claims a request (moves it to `inbox/claimed/`, out of the writer's reach),
validates it, and runs `agent new --sandbox --file <prompt> <repo> <task>` in its own systemd scope so the tmux
session outlives the service. The outcome is `inbox/results/<task>.result` (`launched`, `rejected` or `failed`,
with the reason or the agent's output).

What `run` accepts:

- **Only prepared repos.** `repos/<repo>/.git` (a base clone), `repos/<repo>.md` (the host note) and
  `repos/<repo>.conf` (the opt-in: blank lines, comments, and `IMAGE=<image>`; the image defaults to
  `isengard-agent`). It never clones and never takes a path or URL.
- **Strict names.** Task `[a-z0-9][a-z0-9-]{0,39}`, repo `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`, and the task must not
  already be an agent or a result.
- **Data, not code.** Requests are parsed with a regex, never sourced; symlinks, extra lines, blank or oversized
  prompts (over 32 KB) are rejected; the prompt reaches `agent new` as a file.
- **The cap.** At `INBOX_MAX_ACTIVE` (default 4) working or needs-you agents, requests stay pending; the timer retries.
- **Launches never reach GitHub.** `submit` only starts agents. Opening a PR is a separate, narrower request
  (below). `rm`, `token` and `git push` stay with a person.

### Reviewing and opening a PR from the inbox

The launcher can also read an agent's work and, once it is satisfied or wants CI to be the judge, open a PR. This is
what makes the whole loop drivable from a phone: start an agent, watch it, check its diff, open the PR, then follow
the PR in the GitHub app.

```
agent-inbox diff <task>                           # ask the host for the agent's log, stat and patch
agent-inbox diff-status <task> [--wait [secs]]    # read it (results/<task>.diff.result, patch capped at 200 KB)
agent-inbox pr <task> <title-file> <body-file>    # ask the host to push the branch and open a DRAFT PR
agent-inbox pr-status <task> [--wait [secs]]      # status=opened + url=..., or why not
```

These requests name only a task. The host takes the repo, branch and base from its own `state/<task>.env` (parsed,
never sourced), and `run` refuses unless all of these hold:

- the agent is a **sandbox** agent on its own `agent/<task>` branch, in a repo enabled for the inbox (`repos/<repo>.conf`);
- for `pr`: the agent's status is **`done`**, the branch has **commits**, and **no PR was already opened** for the task;
- for `pr`: the diff **does not touch CI or review config**: `.github/`, `.gitlab-ci*`, `.circleci/`, `.buildkite/`,
  `azure-pipelines*`, `Jenkinsfile`, `CODEOWNERS`, `docs/CODEOWNERS`, `.gitmodules`. Deletions and renames count.
  Those requests end as `status=needs-manual-review` and name the files. A branch that edits a workflow would run
  agent-chosen code in CI with the repo's secrets, so a person looks at the diff and runs `agent pr` themselves;
- the title is one line of at most 200 bytes and the body at most 20 KB. They are read from files and passed as
  `--title=<text>` and `--body-file=<file>`; no shell sees them.

The PR is always a **draft**, always the agent's own branch against the default branch, pushed with the host's `gh`
login. GitHub credentials never reach a sandbox or the launcher. Mark the PR ready from the GitHub app when CI and
the diff look right.

Residual risk, accepted: **the branch's own code runs in CI**. Tests, build scripts and lockfiles are normal
changes and are not blocked, and same-repo PRs get the repo's Actions secrets. Keep secrets out of the workflows that
run on pull requests (or require approval for them in the repo's Actions settings) if the repo has any worth protecting.

Install on the host (outside any sandbox): `scripts/install-inbox.sh`. The sandboxed session needs write access to
`~/agents/inbox/requests` only (Claude Code setting `sandbox.filesystem.allowWrite`). For a headless server, also
`loginctl enable-linger $USER`, or the watcher stops at logout.

## Notifications: knowing when to look

`agent-notify` (a systemd user service, `scripts/install-notify.sh`) watches what the harness already writes and pings you
so you do not have to poll `agent ls` from a phone:

| Notification | When |
|---|---|
| `<task>: done` | a `done` event in `state/<task>.d/events` or `events.log` |
| `<task>: needs you` (high priority) | a `needs-you` event, with the agent's message |
| `<task> may be stuck` (high) | status `working` with no change for `STALL_MINUTES` (default 60). Covers the rough edge where an error fires no hook |
| `PR opened: <task>` | an inbox `pr` request succeeded; the body is the PR URL |
| `PR failed` / `PR refused` / `PR needs your review` (high) | the inbox `pr` outcomes that need you |
| `Launch failed: <task>` | an inbox launch was rejected or failed (successful launches are silent) |
| `<task>: hit its time limit` (high) | a `timed-out` event: a sandbox agent was still working or waiting on you when it reached its runtime limit |
| `CI failed: <task>` (high) | every check on an inbox-opened PR has finished and one failed. The body is the failing job names, the first error and where the log is |
| `CI green: <task>` | every check on the PR passed: ready for your review |

**CI on PRs.** Every `CI_INTERVAL` seconds (default 120, `AGENT_NOTIFY_CI_INTERVAL`), for each PR in
`inbox/results/<task>.pr.result` with `status=opened`, `agent-notify` runs `gh pr view` and `gh pr checks` with your
`gh` login (it needs `gh` and `jq` on the host). Nothing is said while a check is still running. Once they have all
finished it reports **once per head commit** (a new push is judged again), and stops polling when the PR is merged or
closed. For a failure it saves the failing jobs' logs (last 80 lines each, control characters removed) to
`~/agents/ci/<task>.log` and writes `~/agents/ci/<task>.status` (`sha=`, `verdict=`, `url=`), so a Claude session can read
the error without anyone pasting it. Job names and log text come from GitHub and the PR's own code, so they are cleaned and
cut before they go into a notification, and the logs are only ever written to a file. The URL has to match
`https://github.com/<owner>/<repo>/pull/<n>` before it is handed to `gh`.

Every notification is appended to `~/agents/notify.log`. Nothing is sent anywhere until `~/.config/agent-notify.conf`
sets `NTFY_URL` (a topic URL on an ntfy server, optionally with `NTFY_TOKEN_FILE`) or `NOTIFY_CMD` (an absolute path to
a script called as `script <title> <body> <kind>`). `agent-notify test` sends a test message through the channel.

The first pass only records where each log ends, so old events are never replayed. Event files are written by agents, so
their text is untrusted: the task name comes from the file name, the event word must be `done` or `needs-you`, text is
reduced to printable ASCII and cut to 160 characters, duplicates within 30 s are dropped, and one pass sends at most 5
notifications followed by one "N more" summary. With ntfy, the topic URL is the only secret: make it long and random,
or use a self-hosted server with a token. Titles and bodies contain task names and short excerpts, so a public server
sees those.

## Plans: dispatching a dependency graph of tasks (`agent-next`)

`agent-next` turns a repo's `tasks/` directory into a queue for the inbox. Each card is a Markdown file that starts with a front-matter block:

```yaml
---
id: c1                    # unique in the plan
name: c1-split-core-net   # task/agent name: "<id>-...", [a-z0-9-], at most 40 chars; the branch is agent/<name>
repo: cratchet            # the inbox repo the agent works in
deps: [c0]                # ids that must be merged first
kind: agent               # agent | human-verify (dispatched) | human | blocked | optional (never dispatched)
status: done              # optional, for human tasks that have no agent branch
---
```

```
agent-next -n dantes        # print the board, submit nothing
agent-next dantes           # submit what is ready, up to the free slots
agent-next --retry c1 dantes   # resubmit a failed task under a fresh name (c1-split-core-net-2)
```

Cards are read from the plan's default branch on `origin`, after a fetch of its base clone under `~/agents/repos/<plan>`. Working trees are never read. State is derived each run and never stored:

| State | Meaning |
|---|---|
| `merged` | A merged PR in the task's repo from any `agent/<id>-*` branch (so a retry counts), or `status: done`. |
| `review` | An open PR from `agent/<id>-*`. |
| `running` | An agent state file or an inbox request named `<id>-*`. |
| `failed` | An inbox result exists but nothing is running and no PR is open: the request was rejected or failed, or the agent was removed without a PR. Never resubmitted on its own; use `--retry <id>`. |
| `ready` | The kind is dispatchable and every dependency is merged. |
| `waiting` | Some dependency isn't merged yet (an unknown id shows as `id?`). |
| `human`, `blocked`, `optional` | Shown, never dispatched. |

Each ready task becomes one `agent-inbox submit <repo> <name> <prompt>`. The prompt is a fixed preamble (task id, branch, "commit and stop, don't push", the final-message checklist), then the card, then the plan's `PLAN.md`. It must fit the inbox's 32 KB limit, or the task is skipped with a warning. Submissions stop at `NEXT_MAX` (default: the inbox cap of 4) minus active agents and pending requests.

**Backpressure.** Review is the slow end, so `agent-next` also holds a repo that already has `NEXT_MAX_OPEN` (default 4; `0` turns it off) open `agent/*` PRs: no new tasks for it until some merge or close. The hold is printed and logged to `next.log`. Other repos in the plan keep flowing.

If `gh` fails for a repo, nothing in that repo is submitted that run, because PR state is unknown. The inbox does all the validation and launching. Every submit is logged to `~/agents/next.log`, and `agent-notify` reports launch failures as usual.

**Running it on a timer.** `scripts/install-next.sh` installs `agent-next.timer`, which runs every 10 minutes once `~/.config/agent-next.conf` sets `NEXT_PLANS=<plan> ...`. The loop is then: an agent finishes and notify pings you; you open the draft PR (`agent-inbox pr`) or, for a PR that touches CI, `agent pr`; you merge; within 10 minutes the tasks that merge unblocked are submitted. Run `agent clean` now and then to remove merged agents.

Every repo a plan's cards name must be prepared for the inbox: a base clone, a `repos/<repo>.md` note, and a `repos/<repo>.conf` with `IMAGE=` for its toolchain.

## Review: tests decide which finished agents get a draft PR

`agent-review` closes the loop the inbox leaves open: nobody has to ask for a PR. A systemd timer (every 10 minutes)
looks at `agent ls`, and for each finished sandbox agent it runs the repo's tests on the agent's branch. If they pass it
submits a `pr` request to `agent-inbox`, so every inbox rule still applies (draft only, `done`, commits, CI paths).
Anything else is flagged and `agent-notify` pings you.

```
agent-review run [-n]     one pass (the timer runs this); -n lists what it would review, and changes nothing
agent-review status       the latest verdict per agent
```

Opt a repo in with `~/agents/repos/<repo>.review` (host-owned, parsed never sourced, no symlinks), next to the
`<repo>.conf` that already opts it in to the inbox:

```
TEST_CMD=ctest --test-dir build        # bash -c, cwd = the branch root, one line
TEST_TIMEOUT=1800                      # seconds, at most 7200
CHECK_TEST_WEAKENING=1                 # optional: 0 turns off the weakened-tests flag (below); default 1
VERIFY_CMD=scripts/verify.sh full      # optional second stage, run after the tests pass (below)
VERIFY_TIMEOUT=3600                    # seconds, at most 7200
VERIFY_GUARD=scripts/verify.sh         # paths whose change goes to manual review (a trailing / means a directory)
```

`TEST_CMD` comes from this file and never from the branch, because the branch is what is being judged. It runs in
the repo's inbox image with the same limits as `--sandbox` (no network, `--cap-drop=ALL`, memory and CPU caps),
with a scratch directory as its only mount. The branch is streamed in as `git archive` and unpacked **inside** the
container, so nothing the agent wrote is ever opened or executed on the host. The toolchain has to be baked into the
image, and the command can only use what works offline (see each repo's host note for what the sandbox can't run).

Verdicts (`review/results/<task>.result`, one line each in `review/log`, test output in `review/logs/<task>.test.log`):

| Verdict | Meaning | Pings you |
|---|---|---|
| `pr-requested` | Tests passed; a draft PR was requested from `agent-inbox` (it reports the PR itself) | no |
| `tests-failed` | Non-zero exit or timeout; no PR | yes |
| `verify-failed` | `VERIFY_CMD` exited non-zero (other than 77) or timed out; no PR | yes |
| `manual-review` | The diff touches CI or review config, or looks like it weakens the tests (below); nothing is run | yes |
| `no-commits` | The agent finished without committing anything | no |
| `incomplete` | The agent wrote `partial` or `blocked` to `/agent-state/outcome`; its code is not run, no PR | yes |
| `needs-rebase` | The branch conflicts with the repo's default branch (`origin/HEAD`, fetched just before); not run, no PR | yes |
| `no-outcome` | The agent was asked for an outcome and wrote none (or a stale or unreadable one); not run, no PR | yes |
| `error` | The tests could not run (podman missing, no network for vcpkg because the image is stale, image missing) or `agent-inbox pr` refused; retried with a growing delay (below) | yes, once per cause |

**Outcome report.** `agent-next` tells every agent to run `echo complete|partial|blocked > /agent-state/outcome` before its
final message. The stop hook only says the agent stopped talking, not that it succeeded, so without this a
half-finished branch whose tests happen to pass would get a draft PR. Review requires `complete` when the launch
prompt (the host-owned copy in `inbox/claimed/`) contains `/agent-state/outcome`; agents launched by hand, or before
this existed, are not asked and are reviewed as before. The agent writes the file, so it is a filter and not proof,
and the draft PR and CI still stand behind it. To send an `incomplete` or `no-outcome` agent through anyway, after
reading its last message with `agent peek <task>`: `echo complete > ~/agents/state/<task>.d/outcome; rm ~/agents/review/results/<task>.result`.

**Infra errors.** A test run that fails because the container cannot start the command, or was stopped from outside (exit
143, SIGTERM: `podman rm` or `podman stop` on the running review container, or a host shutdown), or the log shows a name-resolution,
`vcpkg install failed`, missing-image or out-of-space error, is recorded as `error`, not `tests-failed`. The container
has no network and the vcpkg cache is baked into the image, so a `vcpkg.json` change needs the image rebuilt first. An
`error` is retried after 30 minutes, then 1 h, 2 h, 4 h and every 6 h from then on (the delay doubles, capped at 6 h),
and the result file's `attempts=` counts the tries on the current finish. It pings **once**. The same failure repeating
stays out of `review/log`, so there is no ping, apart from one reminder at the fifth attempt (marked `(attempt 5)`). A
different reason pings again. A good verdict, or the agent finishing again, resets the count. (One stale vcpkg cache once
produced 65 identical errors and pings for a single task.)

**Weakened tests.** The tests only mean something if the agent didn't change them to pass. Before running anything, `agent-review`
compares the test files the diff touches (paths under `test/`, `tests/`, `spec/`, `__tests__/`, `test_*`, `*_test.*`,
`*.test.*`, `*.spec.*`) between the commit the agent started from and its branch, with plain `git cat-file` reads, so nothing
from the branch is checked out or run. It sends the branch to `manual-review`, with the counts in the reason, if the touched
test files have **fewer test cases** (`TEST(`, `def test_`, `it(`, `@Test`, `#[test]`, `func TestX(` ...), **fewer assertions**
(`EXPECT_*`, `ASSERT_*`, `assert`, `expect(`, `CHECK`, `REQUIRE`), or **more skip markers** (`DISABLED_`, `GTEST_SKIP`,
`@pytest.mark.skip`, `it.skip`, `.only(`, `#[ignore]`, `t.Skip` ...); or if a `*_test.cpp` named in a `tests/CMakeLists.txt` at the
base is still in the tree but no longer listed there (never built, never run). Totals are summed over the touched files, so a
test moved to another file, a rename, a deleted fixture or a new test file is not flagged. Conditional skips (`skipif`,
`skipIf`, `skipUnless`) don't count. It is a heuristic and errs toward flagging: a refactor that legitimately drops an
assertion is flagged too, and you read the diff and run `agent pr <task> --draft` if it is fine. It does not stop a human
or an `agent-inbox pr` request from a launcher session, which never goes through `agent-review`. A repo can opt out with
`CHECK_TEST_WEAKENING=0`. On the 16 merged agent PRs in dantes' history it flagged none.

**The verify stage.** `TEST_CMD` answers "do the unit tests pass"; `VERIFY_CMD` is for the repo's own wider check (for
dantes, `scripts/verify.sh full`: the asan, tsan and clang-tidy builds, plus the end-to-end Slurm checks). It runs after
`TEST_CMD` passes, on the same merged tree, in a **second, fresh** container with the same limits (no network, no
credentials, the branch unpacked inside). Nothing the agent wrote runs on the host, so checks that need Docker or a
cluster cannot run here. The convention is that the command exits `77` when it could not run something because the
container lacks it. Exit `0` passes. Exit `77` is not a failure: the PR is still requested, but its body says
`NOT FULLY VERIFIED` and quotes the command's first `SKIP` lines, so you can see what a human still has to check. Any other
non-zero exit, or a timeout, is `verify-failed` (no PR; the first `FAIL` line is in the verdict, the whole log is
`review/logs/<task>.verify.log`). A failure that is the environment's fault (the infra errors below) is an `error` and is
retried. The log text comes from code the agent controls, so only plain printable `FAIL` and `SKIP` lines reach the verdict,
the notification and the PR body, with `@` and backticks removed and the PR lines in a code fence.

`VERIFY_GUARD` closes the obvious loophole: an agent that edits the check that judges it. A diff touching a guarded path
(an exact file, or anything under a directory entry ending in `/`) is `manual-review` and nothing is run, the same as for CI
config. Guard the entrypoint, for dantes `VERIFY_GUARD=scripts/verify.sh scripts/verify-selftest.sh`. It requires `VERIFY_CMD`.
Cost: the second container builds again, so a repo whose `TEST_CMD` is already a full build roughly doubles its review time.

**Killing a pass.** `agent-review run` holds a lock (`review/.lock`) so passes don't overlap; a second one exits silently. The
test container runs without that lock's file descriptor, so killing the pass releases it. On `SIGTERM`, `SIGINT` or `SIGHUP`
the pass also removes the review container (`review-<task>`) and its scratch directories, exits 143 and records no verdict,
so the agent is reviewed again on the next pass. `SIGKILL` cannot be caught: it leaves the container running until its
timeout, but not the lock, and the next pass removes the old `review-<task>` container before starting its own.

**What is tested.** When the repo has an `origin`, the branch is merged into its default branch in memory
(`git merge-tree --write-tree`, nothing is checked out) and `TEST_CMD` runs on the **merged** tree, because that is what
CI builds and what lands. A branch that passes alone can still fail to merge, or merge into something that doesn't
configure (the other side added a target the branch's CMake lists dropped). A conflict is `needs-rebase`; the PR body
says which default-branch commit it was tested against. A repo with no `origin` is tested as the branch alone. To
re-review after you have fixed the branch: `rm ~/agents/review/results/<task>.result`.

The first pass writes `review/since` (the current time) and only reviews agents that finish after it, so installing the
reviewer does not retest old, often already merged, work. Edit or delete that file to move the cutoff.

Each finish is reviewed once, keyed on the `done <epoch>` stamp the agent's hook writes. An agent that is resumed
and finishes again is reviewed again. A pass reviews at most `REVIEW_MAX` (default 2) agents.

Limits to keep in mind:

- **Passing tests is a filter, not an approval.** An agent can edit or delete the tests it is judged by (the weakened-tests flag
  catches the obvious ways, not all of them). The PR is a
  draft, you read it before merging, and CI runs again on GitHub.
- The PR title and body are built from the agent's commit messages. `@` and backticks are stripped and the quoted text
  sits in code fences, so a commit message can't ping people or inject markdown.
- The `done` stamp is agent-writable. It can only decide whether a branch is looked at, never the verdict.
