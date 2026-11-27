#!/usr/bin/env bash
# Test for bin/agent-inbox with a fake `agent` (no podman, tmux, network or API usage).
# Uses a temp AGENTS_HOME; it does not touch ~/agents.
set -euo pipefail

BIN="${INBOX_BIN:-$(cd "$(dirname "$0")/.." && pwd)/bin/agent-inbox}"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export AGENTS_HOME="$T/agents"
export INBOX_WRAPPER=""
export AGENT_BIN="$T/fake-agent"
CALLS="$T/calls"
ACTIVE="$T/active"   # number of agents the fake `agent ls` reports as working
: > "$CALLS"; echo 0 > "$ACTIVE"

cat > "$AGENT_BIN" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == ls ]]; then
  echo "NAME REPO STATUS AGE LAST"
  for i in \$(seq 1 "\$(cat "$ACTIVE")"); do echo "a\$i r[sb] working 1m x"; done
  cat "$T/statuses" 2>/dev/null
  exit 0
fi
if [[ "\$1" == diff ]]; then echo "diff \$2" >> "$T/pr-calls"; echo "== agent diff output"; exit 0; fi
if [[ "\$1" == pr ]]; then
  { echo "pr"; for a in "\$@"; do echo "arg=\$a"; done; echo "body=\$(cat "\${@: -1}" | sed 's/^--body-file=//' | xargs -d '\n' cat 2>/dev/null)"; echo ---; } >> "$T/pr-calls"
  [[ -n "\${FAKE_PR_FAIL:-}" ]] && { echo "gh: boom" >&2; exit 4; }
  echo "https://github.com/owner/prrepo/pull/42"; exit 0
fi
{ echo "image=\$AGENT_IMAGE"; for a in "\$@"; do echo "arg=\$a"; done; echo "prompt=\$(cat "\${@: -3:1}" 2>/dev/null)"; echo ---; } >> "$CALLS"
[[ -n "\${FAKE_AGENT_FAIL:-}" ]] && { echo "boom" >&2; exit 3; }
exit 0
EOF
chmod +x "$AGENT_BIN"

A="$AGENTS_HOME"
mkdir -p "$A/repos/good/.git" "$A/repos/nonote/.git" "$A/repos/noconf/.git" "$A/repos/badconf/.git" \
         "$A/repos/defimg/.git" "$A/state" "$A/inbox/requests"
echo "note" > "$A/repos/good.md"; echo "IMAGE=good-image:1" > "$A/repos/good.conf"
echo "note" > "$A/repos/nonote.md"
echo "note" > "$A/repos/noconf.md"
echo "note" > "$A/repos/badconf.md"; printf 'IMAGE=x\nEXTRA=1\n' > "$A/repos/badconf.conf"
echo "note" > "$A/repos/defimg.md"; printf '# default image\n\n' > "$A/repos/defimg.conf"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   - $*"; }
P="$T/prompt.txt"; printf 'Do the thing.\nIn "quotes" and $(not run) and `ticks`.\n' > "$P"
result() { cat "$A/inbox/results/$1.result" 2>/dev/null || true; }
expect_status() { [[ "$(result "$1")" == *"status=$2"* ]] || fail "$1: wanted status=$2, got: $(result "$1")"; }
calls() { grep -c '^---$' "$CALLS" || true; }

# --- submit validation -------------------------------------------------------------------
"$BIN" submit good ok-task "$P" >/dev/null && pass "submit accepts a valid request"
[[ -f "$A/inbox/requests/ok-task.env" && -f "$A/inbox/requests/ok-task.prompt" ]] || fail "request files missing"
"$BIN" submit good ok-task "$P" 2>/dev/null && fail "duplicate task name accepted"; pass "submit refuses a duplicate task"
for bad in 'Bad' 'a b' '-x' 'x/../y' ''; do
  "$BIN" submit good "$bad" "$P" 2>/dev/null && fail "task name '$bad' accepted"
done; pass "submit refuses bad task names"
for bad in '../x' 'a/b' '-r' 'a b' ''; do
  "$BIN" submit "$bad" t-bad "$P" 2>/dev/null && fail "repo name '$bad' accepted"
done; pass "submit refuses bad repo names"
ln -s "$P" "$T/link"; "$BIN" submit good t-link "$T/link" 2>/dev/null && fail "symlink prompt accepted"
pass "submit refuses a symlinked prompt"
: > "$T/empty"; "$BIN" submit good t-empty "$T/empty" 2>/dev/null && fail "empty prompt accepted"
head -c 40000 /dev/zero | tr '\0' x > "$T/big"; "$BIN" submit good t-big "$T/big" 2>/dev/null && fail "oversized prompt accepted"
pass "submit refuses empty and oversized prompts"
[[ "$("$BIN" status ok-task)" == status=pending* ]] || fail "status of a pending request"
[[ "$("$BIN" status nope)" == status=unknown ]] || fail "status of an unknown request"
pass "status reports pending and unknown"

# --- run: launches a valid request -------------------------------------------------------
"$BIN" run
expect_status ok-task launched
[[ "$(calls)" == 1 ]] || fail "expected 1 agent call, got $(calls)"
grep -qx 'image=good-image:1' "$CALLS" || fail "image from repos/good.conf not passed"
grep -qx 'arg=new' "$CALLS" && grep -qx 'arg=--sandbox' "$CALLS" && grep -qx 'arg=--file' "$CALLS" || fail "wrong agent arguments"
grep -qx 'arg=good' "$CALLS" && grep -qx 'arg=ok-task' "$CALLS" || fail "repo or task not passed"
grep -q 'prompt=Do the thing\.' "$CALLS" && grep -q '\$(not run)' "$CALLS" || fail "prompt content altered"
[[ ! -e "$A/inbox/requests/ok-task.env" && -e "$A/inbox/claimed/ok-task.env" ]] || fail "request not claimed"
pass "run launches a valid request via --sandbox --file with the repo's image"
before="$(calls)"; "$BIN" run; [[ "$(calls)" == "$before" ]] || fail "run re-launched a finished request"
pass "run is idempotent"

# --- run: rejections (hand-written requests; submit would stop most of these earlier) ----
put() {  # put <task> <env-content> [prompt-content]
  printf '%s\n' "${3-Do it.}" > "$A/inbox/requests/$1.prompt"; printf '%b' "$2" > "$A/inbox/requests/$1.env"
}
put r-nonote   'REPO=nonote\n';   put r-noconf   'REPO=noconf\n'
put r-badconf  'REPO=badconf\n';  put r-norepo   'REPO=ghost\n'
put r-path     'REPO=/etc\n';     put r-dotdot   'REPO=../good\n'
put r-inject   'REPO=good$(touch '"$T"'/pwned)\n'
put r-extra    'REPO=good\nIMAGE=evil\n'
put r-noeol    'REPO=good'
put r-blank    'REPO=good\n'  '   '
ln -s "$P" "$A/inbox/requests/r-symprompt.prompt"; printf 'REPO=good\n' > "$A/inbox/requests/r-symprompt.env"
printf 'REPO=good\n' > "$A/inbox/requests/r-noprompt.env"
echo x > "$T/secret"; ln -s "$T/secret" "$A/inbox/requests/r-symenv.env"; echo p > "$A/inbox/requests/r-symenv.prompt"
printf 'REPO=good\n' > "$A/inbox/requests/Bad_Name.env"; echo p > "$A/inbox/requests/Bad_Name.prompt"
before="$(calls)"
"$BIN" run
for t in r-nonote r-noconf r-badconf r-norepo r-path r-dotdot r-inject r-extra r-noeol r-blank r-symprompt r-noprompt r-symenv; do
  expect_status "$t" rejected
done
[[ "$(calls)" == "$before" ]] || fail "a rejected request reached agent"
[[ ! -e "$T/pwned" ]] || fail "command substitution in a request was executed"
[[ ! -e "$A/inbox/requests/Bad_Name.env" && ! -e "$A/inbox/results/Bad_Name.result" ]] || fail "invalid-name request not dropped"
pass "run rejects unprepared repos, paths, injection, extra keys, symlinks and blank prompts"
[[ "$(result r-badconf)" == *"only IMAGE"* && "$(result r-noconf)" == *"not enabled"* ]] || fail "unhelpful rejection reasons"
pass "rejections say why"

# --- run: default image, name clash with a live agent, failures, cap ----------------------
"$BIN" submit defimg def-img "$P" >/dev/null; "$BIN" run
expect_status def-img launched; grep -qx 'image=isengard-agent' "$CALLS" || fail "default image not used"
pass "a conf with no IMAGE falls back to the default image"

touch "$A/state/live-agent.env"; "$BIN" submit good live-agent "$P" >/dev/null; "$BIN" run
expect_status live-agent rejected; pass "run refuses a task name that is already an agent"

FAKE_AGENT_FAIL=1 "$BIN" submit good fails "$P" >/dev/null; FAKE_AGENT_FAIL=1 "$BIN" run
expect_status fails failed; [[ "$(result fails)" == *boom* ]] || fail "agent error not recorded"
pass "run records agent new failures with its output"

echo 4 > "$ACTIVE"; "$BIN" submit good capped "$P" >/dev/null; before="$(calls)"; "$BIN" run
[[ "$(calls)" == "$before" && -e "$A/inbox/requests/capped.env" && -z "$(result capped)" ]] || fail "cap not respected"
[[ "$("$BIN" status capped)" == status=pending* ]] || fail "capped request not pending"
echo 1 > "$ACTIVE"; "$BIN" run; expect_status capped launched
pass "run leaves requests pending at the active-agent cap, then launches them"

# --- pr and diff requests ----------------------------------------------------------------
H="$A/repos/prrepo"; mkdir -p "$H"
G() { git -C "$H" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
git init -q -b main "$H"; echo base > "$H/README"; G add -A; G commit -qm base
BASE="$(G rev-parse HEAD)"
echo "note" > "$A/repos/prrepo.md"; echo "IMAGE=x" > "$A/repos/prrepo.conf"
PRC="$T/pr-calls"; : > "$PRC"; : > "$T/statuses"
prcalls() { grep -c '^pr$' "$PRC" || true; }
pr_result() { cat "$A/inbox/results/$1.pr.result" 2>/dev/null || true; }
expect_pr() { [[ "$(pr_result "$1")" == *"status=$2"* ]] || fail "$1: wanted pr status=$2, got: $(pr_result "$1")"; }
# mkagent <task> <status> <file>...: a sandbox agent whose branch adds the given files
mkagent() {
  local task="$1" status="$2" f; shift 2
  G checkout -q -b "agent/$task" "$BASE"
  for f in "$@"; do mkdir -p "$H/$(dirname "$f")"; echo "$task" > "$H/$f"; done
  if (( $# > 0 )); then G add -A; G commit -qm "work $task"; fi
  G checkout -q main
  printf 'MODE=sandbox\nREPO=%s\nBRANCH=agent/%s\nBASE=origin/main\nBASE_SHA=%s\nWORKTREE=/x\nSTARTED=1\n' "$H" "$task" "$BASE" > "$A/state/$task.env"
  echo "$task prrepo[sb] $status 1m x" >> "$T/statuses"
}
T1="$T/title"; B1="$T/body"; printf 'Add the thing\n' > "$T1"; printf 'Body with $(not run) and `ticks`.\n\nSecond paragraph.\n' > "$B1"

# submit validation
"$BIN" pr 'Bad' "$T1" "$B1" 2>/dev/null && fail "bad task name accepted for pr"
"$BIN" pr p-x "$T/nope" "$B1" 2>/dev/null && fail "missing title accepted"
printf 'line one\nline two\n' > "$T/title2"; "$BIN" pr p-x "$T/title2" "$B1" 2>/dev/null && fail "multi-line title accepted"
head -c 300 /dev/zero | tr '\0' x > "$T/title3"; "$BIN" pr p-x "$T/title3" "$B1" 2>/dev/null && fail "oversized title accepted"
head -c 30000 /dev/zero | tr '\0' x > "$T/body3"; "$BIN" pr p-x "$T1" "$T/body3" 2>/dev/null && fail "oversized body accepted"
ln -s "$B1" "$T/bodylink"; "$BIN" pr p-x "$T1" "$T/bodylink" 2>/dev/null && fail "symlinked body accepted"
: > "$T/empty"; "$BIN" pr p-x "$T1" "$T/empty" 2>/dev/null && fail "empty body accepted"
"$BIN" diff 'a/b' 2>/dev/null && fail "bad task name accepted for diff"
pass "pr and diff submit refuse bad names, missing, symlinked, multi-line and oversized input"

# happy path
mkagent p-ok done src/a.py docs/readme.md
"$BIN" pr p-ok "$T1" "$B1" >/dev/null
[[ "$("$BIN" pr-status p-ok)" == status=pending* ]] || fail "pr-status of a pending request"
"$BIN" pr p-ok "$T1" "$B1" 2>/dev/null && fail "duplicate pending pr request accepted"
"$BIN" run
expect_pr p-ok opened
[[ "$(pr_result p-ok)" == *"url=https://github.com/owner/prrepo/pull/42"* ]] || fail "PR url not recorded"
[[ "$(prcalls)" == 1 ]] || fail "expected one agent pr call"
grep -qx 'arg=--draft' "$PRC" || fail "PR not opened as a draft"
grep -qx 'arg=--title=Add the thing' "$PRC" || fail "title not passed as --title="
grep -q '^arg=--body-file=' "$PRC" || fail "body not passed as --body-file="
[[ "$("$BIN" pr-status p-ok)" == *"status=opened"* ]] || fail "pr-status after run"
"$BIN" pr p-ok "$T1" "$B1" 2>/dev/null && fail "second PR for the same task accepted"
pass "pr: a done agent gets a draft PR with its title and body, and the URL comes back"

# not done, no commits, no such agent, not enabled, not sandbox, wrong branch
mkagent p-busy working src/b.py;      "$BIN" pr p-busy "$T1" "$B1" >/dev/null
mkagent p-empty done;                 "$BIN" pr p-empty "$T1" "$B1" >/dev/null
                                      "$BIN" pr p-ghost "$T1" "$B1" >/dev/null
mkagent p-needs needs-you src/c.py;   "$BIN" pr p-needs "$T1" "$B1" >/dev/null
mkagent p-host done src/d.py; sed -i 's/^MODE=sandbox/MODE=host/' "$A/state/p-host.env"; "$BIN" pr p-host "$T1" "$B1" >/dev/null
mkagent p-branch done src/e.py; sed -i 's#^BRANCH=.*#BRANCH=main#' "$A/state/p-branch.env"; "$BIN" pr p-branch "$T1" "$B1" >/dev/null
mkagent p-noconf done src/f.py; sed -i "s#^REPO=.*#REPO=$A/repos/noconf#" "$A/state/p-noconf.env"; "$BIN" pr p-noconf "$T1" "$B1" >/dev/null
mkagent p-outside done src/g.py; sed -i "s#^REPO=.*#REPO=/etc#" "$A/state/p-outside.env"; "$BIN" pr p-outside "$T1" "$B1" >/dev/null
before="$(prcalls)"; "$BIN" run
for t in p-busy p-empty p-ghost p-needs p-host p-branch p-noconf p-outside; do expect_pr "$t" rejected; done
[[ "$(prcalls)" == "$before" ]] || fail "a rejected pr request reached agent pr"
[[ "$(pr_result p-busy)" == *"not done"* && "$(pr_result p-empty)" == *"no commits"* ]] || fail "unhelpful pr rejection reasons"
pass "pr refuses unfinished agents, empty branches, unknown agents, other modes, branches and repos"

# CI and review config
i=0
for f in .github/workflows/ci.yml .github/dependabot.yml CODEOWNERS docs/CODEOWNERS .gitlab-ci.yml .circleci/config.yml Jenkinsfile .gitmodules; do
  i=$((i + 1)); mkagent "p-ci$i" done src/ok.py "$f"; "$BIN" pr "p-ci$i" "$T1" "$B1" >/dev/null
done
before="$(prcalls)"; "$BIN" run
for n in $(seq 1 $i); do expect_pr "p-ci$n" needs-manual-review; done
[[ "$(prcalls)" == "$before" ]] || fail "a CI-config change reached agent pr"
[[ "$(pr_result p-ci1)" == *".github/workflows/ci.yml"* && "$(pr_result p-ci1)" == *"agent pr p-ci1"* ]] || fail "manual-review result does not say what and how"
# deleting a workflow counts too (the host sees old and new paths)
mkdir -p "$H/.github"; echo w > "$H/.github/w.yml"; G add -A; G commit -qm "workflow on main"; BASE="$(G rev-parse HEAD)"
G checkout -q -b agent/p-del "$BASE"; G rm -q .github/w.yml; G commit -qm del; G checkout -q main
printf 'MODE=sandbox\nREPO=%s\nBRANCH=agent/p-del\nBASE_SHA=%s\n' "$H" "$BASE" > "$A/state/p-del.env"; echo "p-del prrepo[sb] done 1m x" >> "$T/statuses"
"$BIN" pr p-del "$T1" "$B1" >/dev/null; "$BIN" run; expect_pr p-del needs-manual-review
mkagent p-lookalike done src/github/x.yml .githubby/x docs/.github-notes.md; "$BIN" pr p-lookalike "$T1" "$B1" >/dev/null; "$BIN" run
expect_pr p-lookalike opened
pass "pr stops for workflow, CODEOWNERS, other CI config and deletions, and only for those"

# hostile title and body are data, never code
printf -- '--title=x $(touch %s/pwned2)\n' "$T" > "$T/title4"
mkagent p-hostile done src/h.py; "$BIN" pr p-hostile "$T/title4" "$B1" >/dev/null; "$BIN" run
expect_pr p-hostile opened; [[ ! -e "$T/pwned2" ]] || fail "title was executed"
grep -qF -- "arg=--title=--title=x \$(touch $T/pwned2)" "$PRC" || fail "title not passed verbatim after --title="
pass "pr passes hostile titles verbatim, with no shell involved"

# agent pr failure, retry after a rejection replaces the stale result
mkagent p-fail done src/i.py; "$BIN" pr p-fail "$T1" "$B1" >/dev/null; FAKE_PR_FAIL=1 "$BIN" run
expect_pr p-fail failed; [[ "$(pr_result p-fail)" == *boom* ]] || fail "agent pr error not recorded"
"$BIN" pr p-fail "$T1" "$B1" >/dev/null
[[ "$("$BIN" pr-status p-fail)" == status=pending* ]] || fail "a retry shows the stale result instead of pending"
"$BIN" run; expect_pr p-fail opened
mkagent p-retry working src/j.py; "$BIN" pr p-retry "$T1" "$B1" >/dev/null; "$BIN" run; expect_pr p-retry rejected
sed -i 's/^p-retry prrepo\[sb\] working/p-retry prrepo[sb] done/' "$T/statuses"
"$BIN" pr p-retry "$T1" "$B1" >/dev/null; "$BIN" run; expect_pr p-retry opened
pass "pr records failures, and a retry replaces the old result"

# a finished agent whose tmux session is gone is still done (state/<task>.d/status says so)
mkagent p-gone gone src/n.py; mkdir -p "$A/state/p-gone.d"
echo "working 1" > "$A/state/p-gone.d/status"; "$BIN" pr p-gone "$T1" "$B1" >/dev/null; "$BIN" run
expect_pr p-gone rejected
echo "done 1" > "$A/state/p-gone.d/status"; "$BIN" pr p-gone "$T1" "$B1" >/dev/null; "$BIN" run
expect_pr p-gone opened
mkagent p-gone2 gone src/o.py; mkdir -p "$A/state/p-gone2.d"; ln -s "$T/secret" "$A/state/p-gone2.d/status"
"$BIN" pr p-gone2 "$T1" "$B1" >/dev/null; "$BIN" run; expect_pr p-gone2 rejected
pass "pr treats a gone agent as done only when its own status file says done"

# diff
mkagent d-ok working src/k.py
"$BIN" diff d-ok >/dev/null; [[ "$("$BIN" diff-status d-ok)" == status=pending* ]] || fail "diff-status pending"
"$BIN" run
d="$(cat "$A/inbox/results/d-ok.diff.result")"
[[ "$d" == *"status=ok"* && "$d" == *"== patch"* && "$d" == *"+++ b/src/k.py"* ]] || fail "diff result missing the patch: $d"
[[ "$("$BIN" diff-status d-ok --wait 2)" == *"status=ok"* ]] || fail "diff-status --wait"
mkagent d-none done;  "$BIN" diff d-none >/dev/null
"$BIN" diff d-ghost >/dev/null
mkagent d-host working src/l.py; sed -i 's/^MODE=sandbox/MODE=host/' "$A/state/d-host.env"; "$BIN" diff d-host >/dev/null
"$BIN" run
[[ "$(cat "$A/inbox/results/d-none.diff.result")" == *"status=failed"* ]] || fail "diff of an empty branch"
[[ "$(cat "$A/inbox/results/d-ghost.diff.result")" == *"status=rejected"* ]] || fail "diff of an unknown agent"
[[ "$(cat "$A/inbox/results/d-host.diff.result")" == *"status=rejected"* ]] || fail "diff of a non-sandbox agent"
[[ "$("$BIN" diff-status nobody)" == status=unknown ]] || fail "diff-status of nothing"
pass "diff returns the patch for a sandbox agent and refuses everything else"

# pr and diff requests are not mistaken for launch requests, and launches still work beside them
"$BIN" submit good alongside "$P" >/dev/null; mkagent p-both done src/m.py; "$BIN" pr p-both "$T1" "$B1" >/dev/null; INBOX_MAX_ACTIVE=99 "$BIN" run
expect_status alongside launched; expect_pr p-both opened
pass "launch, pr and diff requests are processed side by side"

echo "all inbox tests passed"
