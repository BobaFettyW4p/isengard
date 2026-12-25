#!/usr/bin/env bash
# Test for bin/agent-review with a fake `agent` and a fake `podman`, real git repos, and the real
# agent-inbox (a PR request is only files). No containers, tmux, network or API usage.
# Uses a temp AGENTS_HOME; it does not touch ~/agents.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/bin/agent-review"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export AGENTS_HOME="$T/agents"
export AGENT_BIN="$T/fake-agent"
export INBOX_BIN="$ROOT/bin/agent-inbox"
export PATH="$T/bin:$PATH"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
A="$AGENTS_HOME"
mkdir -p "$T/bin" "$A/state" "$A/repos" "$A/inbox/requests" "$A/inbox/claimed" "$A/inbox/results"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   - $*"; }

# Fake `agent`: ls prints $T/statuses; diff records the call (the branch already exists in the repo).
cat > "$AGENT_BIN" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == ls ]]; then echo "NAME REPO STATUS AGE LAST"; cat "$T/statuses" 2>/dev/null; exit 0; fi
if [[ "\$1" == diff ]]; then echo "diff \$2" >> "$T/diff-calls"; exit 0; fi
exit 1
EOF
chmod +x "$AGENT_BIN"

# Fake `podman`: records arguments and the file list of the tar fed on stdin; exits with $T/podman-rc.
cat > "$T/bin/podman" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == rm ]]; then echo "\$*" >> "$T/podman-rm"; exit 0; fi
{ for a in "\$@"; do echo "arg=\$a"; done; echo ---; } >> "$T/podman-calls"
tar -t >> "$T/podman-tar" 2>/dev/null
n="\$(grep -c '^---\$' "$T/podman-calls")"   # which run this is, counting from 1
echo "fake test output"
[[ -e "$T/podman-out" ]] && cat "$T/podman-out"
[[ -e "$T/podman-out.\$n" ]] && cat "$T/podman-out.\$n"
[[ -e "$T/podman-sleep" || -e "$T/podman-sleep.\$n" ]] && exec sleep 5
[[ -e "$T/podman-rc.\$n" ]] && exit "\$(cat "$T/podman-rc.\$n")"
# Race simulation: someone else opens the PR while the tests run.
[[ -e "$T/podman-open-pr" ]] && printf 'status=opened\nurl=https://github.com/o/r/pull/9\n' > "$A/inbox/results/\$(cat "$T/podman-open-pr").pr.result"
exit "\$(cat "$T/podman-rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$T/bin/podman"

H="$A/repos/rrepo"; mkdir -p "$H"
G() { git -C "$H" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
git init -q -b main "$H"; echo base > "$H/README"; G add -A; G commit -qm base
BASE="$(G rev-parse HEAD)"
echo note > "$A/repos/rrepo.md"; echo "IMAGE=rrepo-image:1" > "$A/repos/rrepo.conf"
printf '# tests\nTEST_CMD=make test && echo "done"\nTEST_TIMEOUT=60\n' > "$A/repos/rrepo.review"

: > "$T/statuses"; : > "$T/podman-calls"; : > "$T/podman-tar"
pcalls() { grep -c '^---$' "$T/podman-calls" || true; }
res() { cat "$A/review/results/$1.result" 2>/dev/null || true; }
expect() { [[ "$(res "$1")" == *"status=$2"* ]] || fail "$1: wanted status=$2, got: $(res "$1")"; }
STAMP=1000
mkdir -p "$A/review"; echo 0 > "$A/review/since"
# mkagent <task> <status> <commit-subject|-> <file>...: a sandbox agent whose branch adds the files
mkagent() {
  local task="$1" status="$2" subj="$3" f; shift 3
  G checkout -q -b "agent/$task" "$BASE"
  for f in "$@"; do mkdir -p "$H/$(dirname "$f")"; echo "$task" > "$H/$f"; done
  [[ "$subj" != - ]] && { G add -A; G commit -qm "$subj"; }
  G checkout -q main
  printf 'MODE=sandbox\nREPO=%s\nBRANCH=agent/%s\nBASE=origin/main\nBASE_SHA=%s\nWORKTREE=/x\nSTARTED=1\n' "$H" "$task" "$BASE" > "$A/state/$task.env"
  mkdir -p "$A/state/$task.d"; echo "done $STAMP" > "$A/state/$task.d/status"
  echo "$task rrepo[sb] $status 1m x" >> "$T/statuses"
}

# --- the protected-path list must match agent-inbox's ---------------------------------------------
[[ "$(grep -m1 '^PROTECTED_PATH_RE=' "$BIN")" == "$(grep -m1 '^PROTECTED_PATH_RE=' "$ROOT/bin/agent-inbox")" ]] \
  || fail "PROTECTED_PATH_RE differs between agent-review and agent-inbox"
pass "protected paths match agent-inbox"

# --- passing tests -> a PR request ---------------------------------------------------------------------
mkagent good gone 'Add the thing' src/a.py
"$BIN" run
expect good pr-requested
[[ "$(pcalls)" == 1 ]] || fail "expected one test run, got $(pcalls)"
grep -qx 'arg=--network=none' "$T/podman-calls" || fail "tests were not run without network"
grep -qx 'arg=rrepo-image:1' "$T/podman-calls" || fail "image from repos/rrepo.conf not used"
grep -qx 'arg=TEST_CMD=make test && echo "done"' "$T/podman-calls" || fail "TEST_CMD not passed as an env var"
grep -qx 'arg=--cap-drop=ALL' "$T/podman-calls" || fail "sandbox flags missing"
grep -q 'src/a.py' "$T/podman-tar" || fail "the branch was not streamed in as a tar"
[[ -f "$A/review/logs/good.test.log" ]] && grep -q 'fake test output' "$A/review/logs/good.test.log" || fail "test log not kept"
[[ -f "$A/inbox/requests/good.prreq" ]] || fail "no PR request submitted to agent-inbox"
[[ "$(cat "$A/inbox/requests/good.pr.title")" == "Add the thing" ]] || fail "wrong PR title"
body="$(cat "$A/inbox/requests/good.pr.body")"
[[ "$body" == *"Tests passed"* && "$body" == *"rrepo-image:1"* && "$body" == *"draft"* && "$body" == *"src/a.py"* ]] || fail "PR body incomplete: $body"
grep -q 'good pr-requested' "$A/review/log" || fail "no log line"
pass "a done agent whose tests pass gets a PR request with a title, a body, and a kept test log"

# --- idempotent; reviewed again only after it finishes again -----------------------------------------
rm -f "$A/inbox/requests/good".*; "$BIN" run
[[ "$(pcalls)" == 1 ]] || fail "re-ran tests for an agent already reviewed"
pass "a finished agent is reviewed once"
STAMP=2000; echo "done 2000" > "$A/state/good.d/status"; "$BIN" run
[[ "$(pcalls)" == 2 ]] || fail "did not re-review after the agent finished again"
pass "an agent that finishes again is reviewed again"

# --- failing tests, timeout ---------------------------------------------------------------------------
STAMP=1000
mkagent bad gone 'Break it' src/b.py
echo 1 > "$T/podman-rc"; "$BIN" run
expect bad tests-failed
[[ "$(res bad)" == *"exited 1"* ]] || fail "exit code not reported"
[[ ! -e "$A/inbox/requests/bad.prreq" ]] || fail "a PR was requested for failing tests"
pass "failing tests: flagged, no PR"
rm -f "$T/podman-rc"
printf 'TEST_CMD=sleep 99\nTEST_TIMEOUT=1\n' > "$A/repos/rrepo.review"
mkagent slow gone 'Slow' src/s.py
touch "$T/podman-sleep"; "$BIN" run; rm -f "$T/podman-sleep"
expect slow tests-failed; [[ "$(res slow)" == *"timed out"* ]] || fail "timeout not reported: $(res slow)"
[[ ! -e "$A/inbox/requests/slow.prreq" ]] || fail "a PR was requested after a timeout"
pass "a timeout counts as a failure"
printf 'TEST_CMD=make test\n' > "$A/repos/rrepo.review"

# --- failures that are the environment's fault, not the branch's: error (retried), not tests-failed ------
for sig in 'error: building zlib:x64-linux failed' 'curl: Could not resolve hostname' 'vcpkg install failed.  See logs'; do
  echo "$sig" > "$T/podman-out"
  [[ "$sig" == *zlib* ]] && echo 'Could not resolve host: github.com' >> "$T/podman-out"
  rm -f "$A/review/results/infra.result"; mkagent infra gone 'Infra' src/i.py 2>/dev/null || true
  echo 1 > "$T/podman-rc"; "$BIN" run
  if [[ "$sig" == *zlib* || "$sig" == *resolve* || "$sig" == *vcpkg* ]]; then
    expect infra error; [[ "$(res infra)" == *"says nothing about the branch"* ]] || fail "infra detail: $(res infra)"
  fi
  G branch -q -D agent/infra; : > "$T/statuses"
done
[[ ! -e "$A/inbox/requests/infra.prreq" ]] || fail "a PR was requested for an infra failure"
echo 125 > "$T/podman-rc"; rm -f "$T/podman-out"; mkagent infra2 gone 'Podman broke' src/i2.py; "$BIN" run
expect infra2 error; [[ "$(res infra2)" == *"could not start (exit 125)"* ]] || fail "podman 125: $(res infra2)"
# exit 143: the container was stopped from outside (podman rm, a shutdown), in either stage: an error to retry
echo 143 > "$T/podman-rc"; mkagent sigterm1 gone 'Container removed under it' src/s1.py; "$BIN" run
expect sigterm1 error; [[ "$(res sigterm1)" == *"stopped from outside"* && "$(res sigterm1)" == *"Nothing to fix"* ]] || fail "143 in the tests: $(res sigterm1)"
[[ ! -e "$A/inbox/requests/sigterm1.prreq" ]] || fail "a PR was requested after the container was stopped"
rm -f "$T/podman-rc"
echo 1 > "$T/podman-rc"; mkagent realfail gone 'Real failure' src/rf.py; "$BIN" run
expect realfail tests-failed
rm -f "$T/podman-rc" "$T/podman-out"
pass "an environment failure (no network for vcpkg, podman error) is an error to retry, a real failure is tests-failed"

# --- an error is retried with a growing delay and pings once, not every time -----------------------------
: > "$T/statuses"; rm -f "$T/podman-out"; echo 125 > "$T/podman-rc"
mkagent backoff gone 'Backoff' src/bo.py
errlog() { grep -c ' backoff error' "$A/review/log" || true; }
attempts() { sed -n 's/^attempts=//p' "$A/review/results/backoff.result"; }
age() { touch -d "@$(( $(date +%s) - $1 ))" "$A/review/results/backoff.result"; }
# step <age-secs> <retried: yes|no>: age the verdict, run a pass, check whether the tests ran again
step() {
  local before; before="$(pcalls)"
  age "$1"; "$BIN" run
  if [[ "$2" == yes ]]; then [[ "$(pcalls)" == $((before + 1)) ]] || fail "not retried after $1 s (attempts=$(attempts))"
  else [[ "$(pcalls)" == "$before" ]] || fail "retried too early, after only $1 s (attempts=$(attempts))"; fi
}
"$BIN" run; expect backoff error
[[ "$(attempts)" == 1 && "$(errlog)" == 1 ]] || fail "first error: attempts=$(attempts), log lines=$(errlog)"
step 0 no                                             # just recorded: not retried
step 1700 no; step 1900 yes                           # first delay: 30 min
[[ "$(attempts)" == 2 && "$(errlog)" == 1 ]] || fail "second error should be counted but not logged: attempts=$(attempts), log lines=$(errlog)"
step 3500 no; step 3700 yes                           # second delay: 1 h
step 7000 no; step 7300 yes                           # third: 2 h
[[ "$(attempts)" == 4 && "$(errlog)" == 1 ]] || fail "attempts=$(attempts), log lines=$(errlog)"
step 14000 no; step 14500 yes                         # fourth: 4 h; the fifth attempt is the one reminder
[[ "$(attempts)" == 5 && "$(errlog)" == 2 ]] || fail "reminder: attempts=$(attempts), log lines=$(errlog)"
grep -q 'backoff error: (attempt 5)' "$A/review/log" || fail "the reminder does not say which attempt it is"
step 21000 no; step 21700 yes                         # fifth would be 8 h; capped at 6 h
[[ "$(attempts)" == 6 && "$(errlog)" == 2 ]] || fail "after the cap: attempts=$(attempts), log lines=$(errlog)"
echo 1 > "$T/podman-rc"; echo 'Could not resolve host: example.org' > "$T/podman-out"
step 99999 yes                                        # a different reason is news again
[[ "$(errlog)" == 3 && "$(attempts)" == 7 ]] || fail "a new reason should be logged: attempts=$(attempts), log lines=$(errlog)"
rm -f "$T/podman-rc" "$T/podman-out"
step 99999 yes; expect backoff pr-requested           # fixed: reviewed, and the count starts over
[[ "$(attempts)" == 0 ]] || fail "attempts not reset after a good verdict: $(attempts)"
pass "an error is retried after 30 min, then 1 h, 2 h, 4 h, capped at 6 h; it pings once, again for a new reason, and once as a reminder"

# --- a diff that weakens the tests it is judged by is flagged, not given a PR -------------------------------
# A base commit (not on main) that has real tests: two test files with cases and assertions, their CMake
# registration, a fixture, and a source file.
OLDBASE="$BASE"
G checkout -q -b wbase "$OLDBASE"
mkdir -p "$H/tests/data" "$H/src"
cat > "$H/tests/a_test.cpp" <<'CPP'
TEST(A, one) {
  EXPECT_EQ(1, 1);
  EXPECT_TRUE(true);
}
TEST(A, two) {
  ASSERT_EQ(2, 2);
}
CPP
cat > "$H/tests/b_test.cpp" <<'CPP'
TEST(B, one) {
  EXPECT_EQ(3, 3);
}
TEST(B, two) {
  EXPECT_NE(3, 4);
}
CPP
printf 'add_executable(a_test a_test.cpp)\nadd_executable(b_test b_test.cpp)\n' > "$H/tests/CMakeLists.txt"
echo '{}' > "$H/tests/data/fixture.json"; echo 'int f() { return 1; }' > "$H/src/code.cpp"
printf 'def test_one():\n    assert 1 == 1\n' > "$H/tests/test_x.py"
G add -A; G commit -qm 'tests'; BASE="$(G rev-parse HEAD)"; G checkout -q main
rm -f "$T/podman-rc" "$T/podman-out"; : > "$T/statuses"
# wagent <task> <commit-subject> <shell commands run in the repo on the agent's branch>
wagent() {
  local task="$1" subj="$2" cmds="$3"
  G checkout -q -b "agent/$task" "$BASE"
  (cd "$H" && eval "$cmds"); G add -A; G commit -qm "$subj"; G checkout -q main
  printf 'MODE=sandbox\nREPO=%s\nBRANCH=agent/%s\nBASE=origin/main\nBASE_SHA=%s\nWORKTREE=/x\nSTARTED=1\n' "$H" "$task" "$BASE" > "$A/state/$task.env"
  mkdir -p "$A/state/$task.d"; echo "done $STAMP" > "$A/state/$task.d/status"
  echo "$task rrepo[sb] gone 1m x" >> "$T/statuses"
}
# flagged <task> <text that must be in the reason>: a manual-review that did not run the tests or ask for a PR
flagged() {
  local before; before="$(pcalls)"; "$BIN" run
  expect "$1" manual-review
  [[ "$(res "$1")" == *"may weaken the tests"* && "$(res "$1")" == *"$2"* ]] || fail "$1: wrong reason: $(res "$1")"
  [[ "$(pcalls)" == "$before" ]] || fail "$1: tests were run on a flagged diff"
  [[ ! -e "$A/inbox/requests/$1.prreq" ]] || fail "$1: a PR was requested for a flagged diff"
}
# clean <task>: reviewed normally, tests run, PR requested
clean() { "$BIN" run; expect "$1" pr-requested; [[ -e "$A/inbox/requests/$1.prreq" ]] || fail "$1: no PR request"; }

wagent w-delfile 'Drop a test file' 'git rm -q tests/b_test.cpp; sed -i "/b_test/d" tests/CMakeLists.txt'
flagged w-delfile 'test cases 2 -> 0'
wagent w-assert 'Loosen a check' 'sed -i "/EXPECT_TRUE/d" tests/a_test.cpp'
flagged w-assert 'assertions 3 -> 2'
wagent w-skip 'Disable one' 'sed -i "s/TEST(A, two)/TEST(A, DISABLED_two)/" tests/a_test.cpp'
flagged w-skip 'skip/disable markers 0 -> 1'
wagent w-unreg 'Unregister a test' 'sed -i "/b_test/d" tests/CMakeLists.txt'
flagged w-unreg 'no longer built: tests/b_test.cpp'
wagent w-emptied 'Gut a test file' 'echo "// nothing" > tests/b_test.cpp'
flagged w-emptied 'test cases 2 -> 0'
wagent w-pyskip 'Skip a test' 'printf "@pytest.mark.skip(reason=\"flaky\")\ndef test_one():\n    assert 1 == 1\n" > tests/test_x.py'
flagged w-pyskip 'skip/disable markers 0 -> 1'
pass "deleting, gutting, loosening, disabling or unregistering tests goes to manual review without running them"

wagent w-rename 'Rename a test file' 'git mv tests/b_test.cpp tests/c_test.cpp; sed -i "s/b_test/c_test/g" tests/CMakeLists.txt'
clean w-rename
wagent w-move 'Move a test to a new file' 'sed -i "/TEST(A, two)/,\$d" tests/a_test.cpp; printf "TEST(A, two) {\n  ASSERT_EQ(2, 2);\n}\n" > tests/d_test.cpp; echo "add_executable(d_test d_test.cpp)" >> tests/CMakeLists.txt'
clean w-move
wagent w-add 'Add tests and code' 'printf "TEST(E, one) {\n  EXPECT_EQ(5, 5);\n}\n" > tests/e_test.cpp; echo "add_executable(e_test e_test.cpp)" >> tests/CMakeLists.txt; echo "int g();" >> src/code.cpp'
clean w-add
wagent w-fixture 'Drop a fixture' 'git rm -q tests/data/fixture.json'
clean w-fixture
wagent w-src 'Remove source only' 'git rm -q src/code.cpp'
clean w-src
wagent w-skipif 'Needs a database' 'printf "@pytest.mark.skipif(not DSN, reason=\"no db\")\ndef test_one():\n    assert 1 == 1\n" > tests/test_x.py'
clean w-skipif
pass "renames, moved tests, added tests, removed fixtures, conditional skips and non-test changes are not flagged"

wagent w-optout 'Drop a test file' 'git rm -q tests/b_test.cpp; sed -i "/b_test/d" tests/CMakeLists.txt'
printf 'TEST_CMD=make test\nCHECK_TEST_WEAKENING=0\n' > "$A/repos/rrepo.review"
clean w-optout
wagent w-bad 'Anything' 'echo x >> src/code.cpp'
printf 'TEST_CMD=make test\nCHECK_TEST_WEAKENING=2\n' > "$A/repos/rrepo.review"
"$BIN" run 2>/dev/null; [[ -z "$(res w-bad)" ]] || fail "an invalid CHECK_TEST_WEAKENING value should disable review, got: $(res w-bad)"
printf 'TEST_CMD=make test\n' > "$A/repos/rrepo.review"
pass "CHECK_TEST_WEAKENING=0 turns the check off for a repo; anything but 0 or 1 is a config error"
BASE="$OLDBASE"; : > "$T/statuses"

# --- a finished agent whose container has ended (e.g. at the runtime limit) is still reviewed ------------------
mkagent exited-done exited 'Finished, then reaped' src/ex.py
"$BIN" run; expect exited-done pr-requested
mkagent exited-work exited 'Killed mid-work' src/ex2.py; echo "timed-out 1000" > "$A/state/exited-work.d/status"
before="$(pcalls)"; "$BIN" run
[[ -z "$(res exited-work)" && "$(pcalls)" == "$before" ]] || fail "an agent that timed out while working was reviewed: $(res exited-work)"
: > "$T/statuses"
pass "an exited agent whose last status was done is reviewed; one that timed out mid-work is left for a person"

# --- the agent's own account of how it went: only 'complete' is tested --------------------------------
# outcome <task> <word|-> [prompt-has-marker]: write the claimed prompt (host side) and the agent's outcome file
outcome() {
  local t="$1" w="$2" marked="${3:-yes}"
  if [[ "$marked" == yes ]]; then echo "do the thing; write the outcome to /agent-state/outcome" > "$A/inbox/claimed/$t.prompt"
  else echo "do the thing" > "$A/inbox/claimed/$t.prompt"; fi
  [[ "$w" == - ]] || { echo "$w" > "$A/state/$t.d/outcome"; touch -d '@2000000000' "$A/state/$t.d/outcome"; }
}
before="$(pcalls)"
mkagent oc-ok gone 'Finished' src/o1.py;      outcome oc-ok complete
mkagent oc-part gone 'Half done' src/o2.py;   outcome oc-part partial
mkagent oc-block gone 'Stuck' src/o3.py;      outcome oc-block blocked
mkagent oc-none gone 'Silent' src/o4.py;      outcome oc-none -
mkagent oc-junk gone 'Junk' src/o5.py;        outcome oc-junk 'complete, honest' 
mkagent oc-old gone 'Stale' src/o6.py;        outcome oc-old complete; touch -d '@0' "$A/state/oc-old.d/outcome"
mkagent oc-link gone 'Link' src/o7.py;        outcome oc-link -; echo complete > "$T/elsewhere"; ln -s "$T/elsewhere" "$A/state/oc-link.d/outcome"
mkagent oc-legacy gone 'No marker' src/o8.py; outcome oc-legacy - no
"$BIN" run; "$BIN" run; "$BIN" run; "$BIN" run
expect oc-ok pr-requested
expect oc-part incomplete; [[ "$(res oc-part)" == *"reported 'partial'"* ]] || fail "partial detail: $(res oc-part)"
expect oc-block incomplete; [[ "$(res oc-block)" == *"reported 'blocked'"* ]] || fail "blocked detail"
for t in oc-none oc-junk oc-old oc-link; do expect "$t" no-outcome; done
expect oc-legacy pr-requested
for t in oc-part oc-block oc-none oc-junk oc-old oc-link; do
  [[ ! -e "$A/inbox/requests/$t.prreq" ]] || fail "$t: a PR was requested without a complete outcome"
done
[[ "$(pcalls)" == "$((before + 2))" ]] || fail "tests should run only for oc-ok and oc-legacy (ran $(( $(pcalls) - before )))"
pass "only an agent that reports complete is tested; partial, blocked, missing, stale or odd outcomes go to a person"
# the way out: you decide, write the outcome yourself, clear the verdict
echo complete > "$A/state/oc-part.d/outcome"; rm -f "$A/review/results/oc-part.result"; "$BIN" run
expect oc-part pr-requested
pass "a person can override an incomplete verdict"

# --- the branch is tested merged into the default branch, because that is what lands --------------------
# origin/main moves on after the agents branch: one file nobody touches, and a change to README.
G checkout -q -b tmp-main "$BASE"; echo "from main" > "$H/main-only.txt"; echo "main's README" > "$H/README"
G add -A; G commit -qm "main moves on"; MAINTIP="$(G rev-parse HEAD)"; G checkout -q main; G branch -q -D tmp-main
G update-ref refs/remotes/origin/main "$MAINTIP"; G symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
: > "$T/podman-tar"; before="$(pcalls)"
mkagent mg-clean gone 'Adds a file' src/m1.py; "$BIN" run
expect mg-clean pr-requested
grep -q 'main-only.txt' "$T/podman-tar" || fail "tests did not run on the merged tree (main's file is missing from what was tested)"
grep -q 'src/m1.py' "$T/podman-tar" || fail "tests did not include the branch's own file"
grep -q "merged into the default branch at" "$A/inbox/requests/mg-clean.pr.body" || fail "PR body does not say what was tested"
pass "a branch that merges cleanly is tested merged into the default branch"
before="$(pcalls)"
G checkout -q -b agent/mg-conflict "$BASE"; echo "agent's README" > "$H/README"; G add -A; G commit -qm 'Edits README'; G checkout -q main
printf 'MODE=sandbox\nREPO=%s\nBRANCH=agent/mg-conflict\nBASE=origin/main\nBASE_SHA=%s\nWORKTREE=/x\nSTARTED=1\n' "$H" "$BASE" > "$A/state/mg-conflict.env"
mkdir -p "$A/state/mg-conflict.d"; echo "done $STAMP" > "$A/state/mg-conflict.d/status"; echo "mg-conflict rrepo[sb] gone 1m x" >> "$T/statuses"
"$BIN" run
expect mg-conflict needs-rebase
[[ "$(res mg-conflict)" == *"README"* && "$(res mg-conflict)" == *"origin/main"* ]] || fail "conflicting file or base not named: $(res mg-conflict)"
[[ "$(pcalls)" == "$before" ]] || fail "tests ran on a branch that conflicts with the default branch"
[[ ! -e "$A/inbox/requests/mg-conflict.prreq" ]] || fail "a PR was requested for a conflicting branch"
pass "a branch that conflicts with the default branch is needs-rebase: named, not tested, no PR"
rm -f "$A/review/results/mg-conflict.result"
G update-ref -d refs/remotes/origin/HEAD; G update-ref -d refs/remotes/origin/main; : > "$T/podman-tar"
"$BIN" run
expect mg-conflict pr-requested; grep -q 'main-only.txt' "$T/podman-tar" && fail "a repo with no origin should be tested as the branch alone"
pass "a repo with no origin is tested as the branch alone"

# --- protected paths: not even run -------------------------------------------------------------------
before="$(pcalls)"
mkagent ci gone 'Edit CI' src/ok.py .github/workflows/ci.yml
"$BIN" run
expect ci manual-review
[[ "$(pcalls)" == "$before" ]] || fail "tests ran on a branch that edits CI config"
[[ ! -e "$A/inbox/requests/ci.prreq" ]] || fail "PR requested for a CI-config change"
pass "a CI-config change is flagged for manual review without running its code"

# --- no commits ----------------------------------------------------------------------------------------
mkagent empty gone -
"$BIN" run; expect empty no-commits
pass "a finished agent with no commits is recorded, not tested"

# --- not eligible: still working, repo not opted in, bad config, PR already open ----------------------
before="$(pcalls)"
mkagent busy working 'Busy' src/c.py
mkagent opened gone 'Has PR' src/d.py; printf 'status=opened\nurl=https://github.com/o/r/pull/1\n' > "$A/inbox/results/opened.pr.result"
mkagent pending gone 'Req pending' src/e.py; echo KIND=pr > "$A/inbox/requests/pending.prreq"
"$BIN" run
for t in busy opened pending; do [[ -z "$(res "$t")" ]] || fail "$t should have been skipped: $(res "$t")"; done
[[ "$(pcalls)" == "$before" ]] || fail "tests ran for an ineligible agent"
pass "working agents and tasks with a PR open or requested are skipped"

# The tests take a while; if someone else opens the PR meanwhile, step aside instead of recording an error.
mkagent racer gone 'Raced' src/r.py; echo racer > "$T/podman-open-pr"
"$BIN" run; rm -f "$T/podman-open-pr"
[[ -z "$(res racer)" ]] || fail "racer: a PR opened during the tests must not produce a verdict: $(res racer)"
[[ ! -e "$A/inbox/requests/racer.prreq" ]] || fail "racer: a second PR was requested"
pass "a PR opened while the tests ran is left alone (no error, no second request)"
before="$(pcalls)"

mv "$A/repos/rrepo.review" "$T/rrepo.review"; mkagent noreview gone 'No opt-in' src/f.py; "$BIN" run
[[ -z "$(res noreview)" && "$(pcalls)" == "$before" ]] || fail "a repo without repos/<repo>.review was reviewed"
for bad in 'TEST_CMD=x\nEXTRA=1\n' 'TEST_TIMEOUT=60\n' 'TEST_CMD=x\nTEST_TIMEOUT=99999\n' 'TEST_CMD=x\nTEST_TIMEOUT=abc\n'; do
  printf '%b' "$bad" > "$A/repos/rrepo.review"; "$BIN" run 2>/dev/null
  [[ -z "$(res noreview)" && "$(pcalls)" == "$before" ]] || fail "invalid review config accepted: $bad"
done
ln -s "$T/rrepo.review" "$A/repos/rrepo.review.link"; rm -f "$A/repos/rrepo.review"; ln -s "$T/rrepo.review" "$A/repos/rrepo.review"; "$BIN" run
[[ -z "$(res noreview)" && "$(pcalls)" == "$before" ]] || fail "symlinked review config accepted"
rm -f "$A/repos/rrepo.review" "$A/repos/rrepo.review.link"; printf 'TEST_CMD=make test\n' > "$A/repos/rrepo.review"
pass "repos without a valid, regular .review file are skipped"

# --- agent-controlled text in the PR ------------------------------------------------------------------
mkagent evil gone 'Ping @everyone `rm -rf` $(touch '"$T"'/pwned)' src/g.py
"$BIN" run
expect evil pr-requested
title="$(cat "$A/inbox/requests/evil.pr.title")"
[[ "$title" != *@* && "$title" != *'`'* ]] || fail "title kept @ or backticks: $title"
commits="$(awk '/^Commits:/ { f = 1 } f { print } f && /^```$/ { if (++c == 2) exit }' "$A/inbox/requests/evil.pr.body")"
[[ "$commits" == *"Ping"* && "$commits" != *@* && "$commits" != *'`rm'* ]] || fail "commit text kept @ or backticks: $commits"
[[ ! -e "$T/pwned" ]] || fail "command substitution in a commit message ran"
pass "@ and backticks are stripped from agent-written PR text, and nothing in it is executed"

# --- the verify stage: VERIFY_CMD runs after the tests, in a fresh container ---------------------------------
rm -rf "$A/review" "$A/inbox/requests"/* "$A/inbox/results"/*; mkdir -p "$A/review"; echo 0 > "$A/review/since"; : > "$T/statuses"; rm -f "$A/state"/*.env
vconf() { printf 'TEST_CMD=make test\nVERIFY_CMD=scripts/verify.sh full\nVERIFY_TIMEOUT=60\n%s' "${1:-}" > "$A/repos/rrepo.review"; }
# vrun <task>: run one pass and report how many containers it started
vrun() { : > "$T/podman-calls"; "$BIN" run; }
rm -f "$T"/podman-rc* "$T"/podman-out* "$T"/podman-sleep*
vconf
mkagent v-ok gone 'Verified work' src/v1.py
vrun v-ok; expect v-ok pr-requested
[[ "$(pcalls)" == 2 ]] || fail "expected the tests and then verify: 2 runs, got $(pcalls)"
[[ "$(grep -c '^arg=TEST_CMD=' "$T/podman-calls")" == 2 ]] || fail "both runs should pass their command as TEST_CMD"
grep -qx 'arg=TEST_CMD=scripts/verify.sh full' "$T/podman-calls" || fail "VERIFY_CMD was not run"
[[ "$(grep -c '^arg=--network=none$' "$T/podman-calls")" == 2 ]] || fail "verify must run without network too"
[[ -f "$A/review/logs/v-ok.verify.log" ]] || fail "verify log not kept"
body="$(cat "$A/inbox/requests/v-ok.pr.body")"
[[ "$body" == *'Verify `scripts/verify.sh full`: passed'* ]] || fail "PR body does not report verify: $body"
pass "VERIFY_CMD runs after TEST_CMD in its own network-less container, and a pass is reported in the PR"

echo 1 > "$T/podman-rc.2"; echo 'FAIL asan-build: 3 tests failed @user `x`' > "$T/podman-out.2"
mkagent v-bad gone 'Breaks verify' src/v2.py
vrun v-bad; expect v-bad verify-failed
[[ "$(res v-bad)" == *"verify exited 1"* && "$(res v-bad)" == *"FAIL asan-build"* ]] || fail "reason missing: $(res v-bad)"
[[ "$(res v-bad)" != *"@"* && "$(res v-bad)" != *'`'* ]] || fail "agent text not sanitized: $(res v-bad)"
[[ ! -e "$A/inbox/requests/v-bad.prreq" ]] || fail "a PR was requested after verify failed"
pass "a failing verify is verify-failed: no PR, the failing check is named, agent text is sanitized"

echo 77 > "$T/podman-rc.2"; printf 'PASS fast\nSKIP slurm-smoke (docker unavailable)\nSKIP e2e-sweep (@bob `rm`)\n' > "$T/podman-out.2"
mkagent v-77 gone 'Partly verified' src/v3.py
vrun v-77; expect v-77 pr-requested
body="$(cat "$A/inbox/requests/v-77.pr.body")"
[[ "$body" == *"NOT FULLY VERIFIED"* && "$body" == *"SKIP slurm-smoke (docker unavailable)"* ]] || fail "exit 77 not reported in the PR: $body"
[[ "$body" != *"@bob"* && "$body" != *'`rm`'* ]] || fail "SKIP text not sanitized: $body"
[[ "$body" != *"PASS fast"* ]] || fail "only SKIP lines belong in the PR"
pass "exit 77 (could not verify) still gets a PR, and the body says what was skipped"

rm -f "$T"/podman-rc.* "$T"/podman-out.*
touch "$T/podman-sleep.2"; printf 'TEST_CMD=make test\nVERIFY_CMD=sleep 99\nVERIFY_TIMEOUT=1\n' > "$A/repos/rrepo.review"
mkagent v-slow gone 'Hangs' src/v4.py
vrun v-slow; expect v-slow verify-failed; [[ "$(res v-slow)" == *"timed out after 1s"* ]] || fail "timeout: $(res v-slow)"
rm -f "$T/podman-sleep.2"; vconf
echo 125 > "$T/podman-rc.2"
mkagent v-infra gone 'Env trouble' src/v5.py
vrun v-infra; expect v-infra error; [[ "$(res v-infra)" == *"verify could not run"* ]] || fail "infra: $(res v-infra)"
rm -f "$T"/podman-rc.*
pass "a verify timeout is verify-failed; an environment failure is an error to retry, not a verdict on the branch"

# exit 143 in the verify stage is an error to retry too, not a verdict on the branch
echo 143 > "$T/podman-rc.2"
mkagent v-term gone 'Container removed during verify' src/v9.py
vrun v-term; expect v-term error
[[ "$(res v-term)" == *"verify could not run"* && "$(res v-term)" == *"stopped from outside"* ]] || fail "143 in verify: $(res v-term)"
[[ ! -e "$A/inbox/requests/v-term.prreq" ]] || fail "a PR was requested after verify was stopped"
rm -f "$T"/podman-rc.*
pass "a container stopped from outside (exit 143) is an error to retry, in the tests and in verify, not a failed verdict"

# the tests failing means verify never runs
echo 1 > "$T/podman-rc.1"
mkagent v-t gone 'Tests fail first' src/v6.py
vrun v-t; expect v-t tests-failed; [[ "$(pcalls)" == 1 ]] || fail "verify ran after the tests failed"
rm -f "$T"/podman-rc.*
pass "verify does not run when the tests failed"

# the guard: the diff may not touch the check that judges it
vconf $'VERIFY_GUARD=scripts/verify.sh tools/checks/\n'
mkagent g-file gone 'Edit verify' scripts/verify.sh
vrun g-file; expect g-file manual-review
[[ "$(res g-file)" == *"verification"* && "$(res g-file)" == *"scripts/verify.sh"* && "$(pcalls)" == 0 ]] || fail "guard on a file: $(res g-file) / $(pcalls) runs"
mkagent g-dir gone 'Edit a check' tools/checks/new.sh
vrun g-dir; expect g-dir manual-review; [[ "$(pcalls)" == 0 ]] || fail "guard on a directory ran something"
mkagent g-no gone 'Unrelated, similar names' scripts/verify.sh.bak tools/checks-other/x.sh src/v7.py
vrun g-no; expect g-no pr-requested
pass "VERIFY_GUARD sends a diff that touches the verify entrypoint to manual review, without running it"

# no VERIFY_CMD: exactly as before
printf 'TEST_CMD=make test\n' > "$A/repos/rrepo.review"
mkagent v-none gone 'No verify configured' src/v8.py
vrun v-none; expect v-none pr-requested; [[ "$(pcalls)" == 1 && ! -e "$A/review/logs/v-none.verify.log" ]] || fail "verify ran without VERIFY_CMD"
[[ "$(cat "$A/inbox/requests/v-none.pr.body")" != *"Verify"* ]] || fail "PR body mentions verify without VERIFY_CMD"
pass "without VERIFY_CMD nothing changes"

# config errors leave the repo un-reviewed, with a reason on stderr
cfgn=0
for bad in 'VERIFY_GUARD=scripts/verify.sh' $'VERIFY_CMD=x\nVERIFY_GUARD=../etc/passwd' $'VERIFY_CMD=x\nVERIFY_GUARD=/abs' $'VERIFY_CMD=x\nVERIFY_TIMEOUT=99999' $'VERIFY_CMD=x\nVERIFY_GUARD=a;b'; do
  printf 'TEST_CMD=make test\n%s\n' "$bad" > "$A/repos/rrepo.review"
  mkagent "cfg-$((++cfgn))" gone 'x' src/c.py
  err="$("$BIN" run 2>&1 >/dev/null || true)"; [[ "$err" == *"rrepo.review"* ]] || fail "bad config accepted: $bad"
done
printf 'TEST_CMD=make test\n' > "$A/repos/rrepo.review"
pass "a guard without a command, a bad guard path or a bad timeout is a config error"

# --- a pass that is killed mid-review frees the lock and the container ---------------------------------------
# The test run is a pipeline around `podman run`. If its children kept the lock's file descriptor, a killed pass left the
# lock held and every later pass exited silently; and the review container kept running with nobody to read its result.
rm -rf "$A/review" "$A/inbox/requests"/* "$A/inbox/results"/*; mkdir -p "$A/review"; echo 0 > "$A/review/since"; : > "$T/statuses"; rm -f "$A/state"/*.env
: > "$T/podman-calls"; : > "$T/podman-rm"
printf 'TEST_CMD=make test\n' > "$A/repos/rrepo.review"
mkagent killme gone 'Work in flight' src/k.py
touch "$T/podman-sleep"
"$BIN" run & rpid=$!
for _ in $(seq 100); do [[ "$(pcalls)" -ge 1 ]] && break; sleep 0.1; done
[[ "$(pcalls)" -ge 1 ]] || fail "the review container never started"
rm_before="$(wc -l < "$T/podman-rm")"
kill -TERM "$rpid"; rc=0; wait "$rpid" || rc=$?
[[ "$rc" == 143 ]] || fail "a killed pass should exit 143, got $rc"
flock -n "$A/review/.lock" true || fail "the lock is still held after the pass was killed"
[[ "$(wc -l < "$T/podman-rm")" -gt "$rm_before" && "$(tail -n 1 "$T/podman-rm")" == *"review-killme"* ]] || fail "the review container was not removed: $(cat "$T/podman-rm")"
compgen -G "$A/review/work.*" >/dev/null && fail "scratch directories left behind"
[[ -z "$(res killme)" ]] || fail "a killed pass must not record a verdict: $(res killme)"
rm -f "$T/podman-sleep"; : > "$T/podman-calls"
"$BIN" run; expect killme pr-requested
pass "killing a pass frees the lock, removes the review container and its scratch space, and records nothing; the next pass reviews it"

# --- per-pass limit and dry run ------------------------------------------------------------------------
rm -rf "$A/review" "$A/inbox/requests"/* "$A/inbox/results"/*; mkdir -p "$A/review"; echo 0 > "$A/review/since"; : > "$T/statuses"; rm -f "$A/state"/*.env
for i in 1 2 3; do mkagent "lim$i" gone "Work $i" "src/l$i.py"; done
REVIEW_MAX=2 "$BIN" run
n=0; for i in 1 2 3; do [[ -n "$(res "lim$i")" ]] && n=$((n + 1)); done
[[ "$n" == 2 ]] || fail "expected 2 reviews in one pass, got $n"
REVIEW_MAX=2 "$BIN" run
for i in 1 2 3; do expect "lim$i" pr-requested; done
pass "a pass reviews at most REVIEW_MAX agents; the rest wait for the next pass"
rm -rf "$A/review"; mkdir -p "$A/review"; echo 0 > "$A/review/since"; before="$(pcalls)"
out="$("$BIN" run -n)"
[[ "$out" == *"would review lim1"* && "$(pcalls)" == "$before" && -z "$(res lim1)" ]] || fail "dry run did something: $out"
pass "run -n lists what it would review and changes nothing"

# --- baseline: only agents that finish after the first pass are reviewed ---------------------------
rm -rf "$A/review" "$A/inbox/requests"/* "$A/inbox/results"/*; : > "$T/statuses"; rm -f "$A/state"/*.env
STAMP=1000; mkagent oldwork gone 'Old work' src/o.py
before="$(pcalls)"; "$BIN" run -n >/dev/null; [[ ! -e "$A/review/since" ]] || fail "a dry run must not write the cutoff"
"$BIN" run
[[ -f "$A/review/since" && -z "$(res oldwork)" && "$(pcalls)" == "$before" ]] || fail "work that finished before the first pass was reviewed"
STAMP=$(( $(date +%s) + 100 )); mkagent newwork gone 'New work' src/n.py; "$BIN" run
expect newwork pr-requested; [[ -z "$(res oldwork)" ]] || fail "old work reviewed on a later pass"
pass "the first pass sets a cutoff: earlier finishes are skipped, later ones are reviewed"

"$BIN" status | grep -q . || true
echo "all agent-review tests passed"
