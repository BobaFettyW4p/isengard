#!/usr/bin/env bash
# Test for bin/agent-next with a fake `gh` and `agent`, a local bare "origin" for the plan, and the
# real agent-inbox (submit only writes files). No network, podman, tmux or API usage.
# Uses a temp AGENTS_HOME; it does not touch ~/agents.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NEXT="$ROOT/bin/agent-next"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export AGENTS_HOME="$T/agents"
export INBOX_BIN="$ROOT/bin/agent-inbox"
export AGENT_BIN="$T/fake-agent"
export PATH="$T/bin:$PATH"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
A="$AGENTS_HOME"
mkdir -p "$T/bin" "$A/state" "$A/inbox/requests" "$A/inbox/claimed" "$A/inbox/results"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   - $*"; }

# Fake `agent ls`: one header line, then whatever $T/ls holds.
cat > "$AGENT_BIN" <<EOF
#!/usr/bin/env bash
[[ "\$1" == ls ]] || exit 1
echo "NAME REPO STATUS AGE LAST"; cat "$T/ls" 2>/dev/null; exit 0
EOF
chmod +x "$AGENT_BIN"; : > "$T/ls"

# Fake gh: prints $T/prs-<basename of cwd> (lines "<STATE> <head>"); fails if $T/gh-fail exists.
cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
[[ -e "$T/gh-fail" ]] && { echo "gh: offline" >&2; exit 1; }
cat "$T/prs-\$(basename "\$PWD")" 2>/dev/null; exit 0
EOF
chmod +x "$T/bin/gh"
prs() { printf '%s\n' "$@" > "$T/prs-$REPO"; }

# Plan repo: a bare origin with tasks/, cloned as the plan's base clone.
card() {  # card <file> <front-matter lines...>
  local f="$T/src/tasks/$1"; shift
  { echo ---; printf '%s\n' "$@"; echo ---; echo "# card $f"; echo "Body with \$(not run) and \`ticks\`."; } > "$f"
}
git init -q --bare "$T/origin.git"
git init -q -b main "$T/src"; mkdir -p "$T/src/tasks"
echo "# The plan" > "$T/src/PLAN.md"
card _TEMPLATE.md 'id: x1' 'name: x1-template' 'repo: work' 'deps: []' 'kind: agent'
card A0-gate.md   'id: a0' 'name: a0-gate' 'repo: work' 'deps: []' 'kind: human' 'status: done'
card A1-first.md  'id: a1' 'name: a1-first' 'repo: work' 'deps: [a0]' 'kind: agent   # a comment'
card A2-second.md 'id: a2' 'name: a2-second' 'repo: work' 'deps: [a1]' 'kind: agent'
card A10-tenth.md 'id: a10' 'name: a10-tenth' 'repo: work' 'deps: []' 'kind: human-verify'
card B1-other.md  'id: b1' 'name: b1-other' 'repo: other' 'deps: []' 'kind: agent'
card B2-opt.md    'id: b2' 'name: b2-opt' 'repo: other' 'deps: []' 'kind: optional'
card B3-blk.md    'id: b3' 'name: b3-blk' 'repo: other' 'deps: [b1]' 'kind: blocked'
card B4-gate.md   'id: b4' 'name: b4-gate' 'repo: other' 'deps: []' 'kind: human'
card B5-after.md  'id: b5' 'name: b5-after' 'repo: other' 'deps: [b4, zz]' 'kind: agent'
card D1-claimedfail.md 'id: d1' 'name: d1-claimedfail' 'repo: work' 'deps: []' 'kind: optional'
card C1-badname.md 'id: c1' 'name: wrong-prefix' 'repo: work' 'deps: []' 'kind: agent'
git -C "$T/src" add -A; git -C "$T/src" commit -qm cards
git -C "$T/src" push -q "$T/origin.git" main
git -C "$T/origin.git" symbolic-ref HEAD refs/heads/main
mkdir -p "$A/repos"
git clone -q "$T/origin.git" "$A/repos/plan"
mkdir -p "$A/repos/work/.git" "$A/repos/other/.git"
for r in plan work other; do echo note > "$A/repos/$r.md"; echo "IMAGE=img" > "$A/repos/$r.conf"; done
: > "$T/prs-work"; : > "$T/prs-other"

state() {  # state <id>: the STATE column of the board
  awk -v id="$1" '$1 == id { print $2 }' "$T/out"
}
board() { "$NEXT" -n plan > "$T/out" 2>"$T/err" || { cat "$T/err" >&2; fail "board failed"; }; }

# --- board ----------------------------------------------------------------------------------
board
[[ "$(state a0)" == merged ]] || fail "human task with status: done should be merged"
[[ "$(state a1)" == ready ]] || fail "a1 (dep a0 done) should be ready, got $(state a1)"
[[ "$(state a2)" == waiting ]] || fail "a2 should wait on a1"
grep -q '^a2 .*needs: a1' "$T/out" || fail "waiting note should name a1"
[[ "$(state a10)" == ready ]] || fail "human-verify tasks are dispatchable"
[[ "$(state b2)" == optional && "$(state b3)" == blocked && "$(state b4)" == human ]] || fail "optional/blocked/human"
grep -q '^b5 .*needs: b4 zz?' "$T/out" || fail "b5 should wait on b4 and flag unknown dep zz"
[[ -z "$(state x1)" ]] || fail "_TEMPLATE.md must be skipped"
[[ -z "$(state c1)" ]] && grep -q "C1-badname.md: name must start with 'c1-'" "$T/err" || fail "bad name not rejected"
pass "board: done gates, deps, kinds, template and bad cards"
awk 'NR > 1 { print $1 }' "$T/out" | tr '\n' ' ' | grep -q '^a0 a1 a2 a10 ' || fail "cards should be in natural order (a2 before a10)"
pass "board: natural id order"
[[ -z "$(ls "$A/inbox/requests")" ]] || fail "-n must not submit"
pass "-n submits nothing"

# --- dispatch -------------------------------------------------------------------------------
NEXT_NO_FETCH=1 NEXT_MAX=2 "$NEXT" plan > "$T/out" 2>"$T/err"
[[ -f "$A/inbox/requests/a1-first.env" && -f "$A/inbox/requests/a10-tenth.env" ]] || fail "a1 and a10 should be submitted"
[[ ! -e "$A/inbox/requests/b1-other.env" ]] || fail "cap of 2 exceeded"
grep -q 'at the cap of 2' "$T/out" || fail "cap message missing"
grep -qx 'REPO=work' "$A/inbox/requests/a1-first.env" || fail "request repo"
P="$A/inbox/requests/a1-first.prompt"
grep -q 'task A1 of the "plan" plan' "$P" && grep -q 'branch agent/a1-first' "$P" || fail "preamble"
grep -qF '/agent-state/outcome' "$P" && grep -q "run echo WORD > /agent-state/outcome, where WORD is" "$P" && grep -q "'complete'" "$P" || fail "preamble must ask for an outcome report"
grep -q '^# card .*A1-first.md' "$P" && grep -q '^# The plan' "$P" || fail "prompt should hold the card and PLAN.md"
grep -qF 'Body with $(not run) and `ticks`.' "$P" || fail "card text must pass through verbatim"
pass "dispatch: ready tasks submitted up to the cap, with card and plan in the prompt"

NEXT_NO_FETCH=1 NEXT_MAX=2 "$NEXT" -n plan > "$T/out" 2>&1
[[ "$(state a1)" == running && "$(state a10)" == running ]] || fail "pending requests count as running"
NEXT_NO_FETCH=1 NEXT_MAX=3 "$NEXT" plan > "$T/out" 2>&1
[[ -f "$A/inbox/requests/b1-other.env" ]] || fail "one free slot (3 - 2 pending) should take b1"
NEXT_NO_FETCH=1 NEXT_MAX=3 "$NEXT" plan > "$T/out" 2>&1
envs=("$A"/inbox/requests/*.env); [[ ${#envs[@]} == 3 ]] || fail "rerun must not resubmit"
pass "pending requests use slots and are never resubmitted"

# Simulate the inbox launching a1 and a10, then a1's PR merging.
for t in a1-first a10-tenth b1-other; do
  rm "$A/inbox/requests/$t".*; printf 'status=launched\n' > "$A/inbox/results/$t.result"; : > "$A/state/$t.env"
done
printf 'a1-first work[sb] working 1m x\na10-tenth work[sb] done 1m x\n' > "$T/ls"
REPO=work prs "MERGED agent/a1-first" "OPEN agent/a10-tenth" "MERGED agent/a2x-unrelated"
board
[[ "$(state a1)" == merged ]] || fail "merged PR => merged"
[[ "$(state a10)" == review ]] || fail "open PR => review"
[[ "$(state a2)" == ready ]] || fail "a2 should be ready once a1 merged"
[[ "$(state b1)" == running ]] || fail "agent state file => running"
pass "merged and open PRs, and agent state, drive the board"

# Retries: a1's agent was later rm'd; b1 was removed without a PR => failed.
rm "$A/state/b1-other.env"
board
[[ "$(state b1)" == failed ]] || fail "launched then removed without a PR => failed, got $(state b1)"
grep -q 'retry with --retry b1' "$T/out" || fail "failed note"
NEXT_NO_FETCH=1 NEXT_MAX=9 "$NEXT" plan > "$T/out" 2>&1
[[ ! -e "$A/inbox/requests/b1-other-2.env" ]] || fail "failed tasks must not be retried on their own"
[[ -f "$A/inbox/requests/a2-second.env" ]] || fail "a2 should now be submitted"
NEXT_NO_FETCH=1 NEXT_MAX=9 "$NEXT" --retry b1 plan > "$T/out" 2>&1
[[ -f "$A/inbox/requests/b1-other-2.env" ]] || fail "--retry should submit b1 as b1-other-2"
grep -q 'branch agent/b1-other-2' "$A/inbox/requests/b1-other-2.prompt" || fail "retry prompt names the new branch"
NEXT_NO_FETCH=1 "$NEXT" --retry a2 plan > /dev/null 2>"$T/err" && fail "--retry of a non-failed task should fail"
grep -q 'not failed' "$T/err" || fail "--retry refusal message"
REPO=other prs "MERGED agent/b1-other-2"
board
[[ "$(state b1)" == merged ]] || fail "a merged retry branch counts for the task"
pass "failed tasks wait for --retry, which uses a fresh name; a merged retry counts"

# A launch that failed leaves its request in claimed/ for good; it must read as failed (and be retryable),
# not as running. Still in flight (no result yet) it must read as running.
: > "$A/inbox/claimed/d1-claimedfail.env"; : > "$A/inbox/claimed/d1-claimedfail.prompt"
board; [[ "$(state d1)" == running ]] || fail "a claimed request with no result yet is running, got $(state d1)"
printf 'status=failed\ndetail=agent new exited 1: command too long\n' > "$A/inbox/results/d1-claimedfail.result"
board; [[ "$(state d1)" == failed ]] || fail "a claimed request whose launch failed must read as failed, got $(state d1)"
NEXT_NO_FETCH=1 NEXT_MAX=9 "$NEXT" --retry d1 plan > "$T/out" 2>&1
[[ -f "$A/inbox/requests/d1-claimedfail-2.env" ]] || fail "--retry should resubmit a failed claimed launch: $(cat "$T/out")"
rm -f "$A/inbox/requests/d1-claimedfail-2".* "$A/inbox/claimed/d1-claimedfail".* "$A/inbox/results/d1-claimedfail.result"
pass "a failed launch left in claimed/ reads as failed and can be retried"

# gh failure: never dispatch on unknown PR state.
rm -f "$A/inbox/requests/"*; rm -f "$A/inbox/results/a2-second.result"
touch "$T/gh-fail"
NEXT_NO_FETCH=1 NEXT_MAX=9 "$NEXT" plan > "$T/out" 2>"$T/err" || true
[[ -z "$(ls "$A/inbox/requests")" ]] || fail "nothing may be submitted when gh fails"
grep -q 'gh pr list failed' "$T/err" || fail "gh failure should be reported"
rm "$T/gh-fail"
pass "gh failure blocks dispatch"

# Fetch: a new card pushed to origin shows up.
card A3-third.md 'id: a3' 'name: a3-third' 'repo: work' 'deps: []' 'kind: agent'
git -C "$T/src" add -A; git -C "$T/src" commit -qm more; git -C "$T/src" push -q "$T/origin.git" main
board
[[ "$(state a3)" == ready ]] || fail "cards come from origin after a fetch"
pass "cards are read from origin's default branch"

# The cap counts live work only: claimed requests with a result are history, not load.
rm -f "$A/inbox/requests/"*; : > "$T/ls"
for t in z1 z2 z3 z4 z5; do
  : > "$A/inbox/claimed/$t.env"; : > "$A/inbox/claimed/$t.prompt"; printf 'status=launched\n' > "$A/inbox/results/$t.result"
done
: > "$A/inbox/claimed/z1.prreq"; : > "$A/inbox/claimed/z1.pr.title"
NEXT_NO_FETCH=1 NEXT_MAX=2 "$NEXT" plan > "$T/out" 2>&1
[[ -f "$A/inbox/requests/a2-second.env" && -f "$A/inbox/requests/a3-third.env" ]] || fail "finished claimed requests must not use cap slots"
pass "cap: claimed requests that have a result are not counted"

rm -f "$A/inbox/requests/"* "$A/inbox/results/z4.result" "$A/inbox/results/z5.result"
NEXT_NO_FETCH=1 NEXT_MAX=2 "$NEXT" plan > "$T/out" 2>&1
[[ -z "$(ls "$A/inbox/requests")" ]] || fail "claimed requests without a result must count toward the cap"
grep -q 'at the cap of 2' "$T/out" || fail "cap message missing"
pass "cap: claimed requests without a result still count"
rm -f "$A/inbox/claimed/z"*

# Backpressure: open agent PRs in a repo hold that repo's new tasks, and only that repo's.
rm -f "$A/inbox/requests/"*; : > "$T/ls"
REPO=work prs "OPEN agent/q1-x" "OPEN agent/q2-x" "OPEN feature/not-an-agent" "MERGED agent/q3-x"
NEXT_NO_FETCH=1 NEXT_MAX=9 NEXT_MAX_OPEN=2 "$NEXT" plan > "$T/out" 2>&1
grep -q 'holding work: 2 open agent PRs (limit 2)' "$T/out" || fail "a repo at the open-PR limit should be held: $(cat "$T/out")"
[[ ! -e "$A/inbox/requests/a3-third.env" ]] || fail "held repo got new tasks"
grep -q 'holding work' "$A/next.log" || fail "hold should be logged"
NEXT_NO_FETCH=1 NEXT_MAX=9 NEXT_MAX_OPEN=3 "$NEXT" plan > "$T/out" 2>&1
[[ -f "$A/inbox/requests/a3-third.env" ]] || fail "below the limit (2 agent PRs of 3) should dispatch; non-agent and merged PRs don't count"
rm -f "$A/inbox/requests/"*
NEXT_NO_FETCH=1 NEXT_MAX=9 NEXT_MAX_OPEN=0 "$NEXT" plan > "$T/out" 2>&1
[[ -f "$A/inbox/requests/a3-third.env" ]] || fail "NEXT_MAX_OPEN=0 means no limit"
rm -f "$A/inbox/requests/"*
NEXT_NO_FETCH=1 NEXT_MAX_OPEN=x "$NEXT" -n plan > /dev/null 2>"$T/err" && fail "bad NEXT_MAX_OPEN accepted"
grep -q 'NEXT_MAX_OPEN must be a number' "$T/err" || fail "bad NEXT_MAX_OPEN message"
REPO=work prs
pass "backpressure: a repo with too many open agent PRs is held; other repos, merged and non-agent PRs are unaffected"

# Oversized prompt.
head -c 40000 /dev/zero | tr '\0' x > "$T/src/PLAN.md"
git -C "$T/src" commit -qam big; git -C "$T/src" push -q "$T/origin.git" main
NEXT_MAX=9 "$NEXT" plan > "$T/out" 2>"$T/err" || true
grep -q 'over the inbox limit' "$T/err" || fail "oversized prompt should be refused"
[[ ! -e "$A/inbox/requests/a3-third.env" ]] || fail "oversized prompt submitted"
pass "oversized prompts are refused before submit"

echo "all agent-next tests passed"
