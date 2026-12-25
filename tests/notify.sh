#!/usr/bin/env bash
# Test for bin/agent-notify with a fake sink and a fake curl (no network). Temp dirs only.
set -euo pipefail

BIN="${NOTIFY_BIN:-$(cd "$(dirname "$0")/.." && pwd)/bin/agent-notify}"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export AGENTS_HOME="$T/agents" AGENT_NOTIFY_STATE="$T/ns" AGENT_NOTIFY_CONF="$T/conf"
A="$AGENTS_HOME"; GOT="$T/got"; CURLS="$T/curls"
mkdir -p "$A/state" "$A/inbox/results" "$T/bin"
: > "$GOT"; : > "$CURLS"; : > "$A/inbox/log"

cat > "$T/sink" <<EOF
#!/usr/bin/env bash
printf '%s|%s|%s\n' "\$3" "\$1" "\$2" >> "$GOT"
EOF
chmod +x "$T/sink"
cat > "$T/bin/curl" <<EOF
#!/usr/bin/env bash
{ for a in "\$@"; do printf '%s\n' "\$a"; done; echo ---; } >> "$CURLS"
EOF
chmod +x "$T/bin/curl"; export PATH="$T/bin:$PATH"
printf 'NOTIFY_CMD=%s\n' "$T/sink" > "$T/conf"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   - $*"; }
n() { grep -c . "$GOT" || true; }
once() { "$BIN" once; }
ev() { printf '2026-11-27 10:00:00 %s %-10s %s\n' "$2" "$3" "${4:-}" >> "$A/state/$1.d/events"; }  # ev <dir-task> <name> <event> [msg]
mkagent() { mkdir -p "$A/state/$1.d"; echo "done 1" > "$A/state/$1.d/status"; }

# --- the first pass baselines: history is not replayed -----------------------------------------
mkagent old-one; ev old-one old-one done
printf '2026-11-25 10:00:00 oldtask launched: x\n2026-11-25 10:00:01 oldtask.pr.result failed: x\n' >> "$A/inbox/log"
once; [[ "$(n)" == 0 ]] || fail "first pass replayed history: $(cat "$GOT")"
pass "the first pass baselines and sends nothing for old events"

# --- agent events ------------------------------------------------------------------------------
mkagent t1; : > "$A/state/t1.d/events"; once      # a new agent appearing after the baseline starts at offset 0
ev t1 t1 done; once
[[ "$(n)" == 1 && "$(cat "$GOT")" == "done|t1: done|"* ]] || fail "done not notified once: $(cat "$GOT")"
pass "a done event notifies once, titled with the task"

ev t1 t1 needs-you 'needs permission: rm -rf build'; once
tail -1 "$GOT" | grep -q '^needs-you|t1: needs you|needs permission: rm -rf build$' || fail "needs-you: $(tail -1 "$GOT")"
pass "a needs-you event carries the agent's message"

before="$(n)"; ev t1 t1 done; once
[[ "$(n)" == "$before" ]] || fail "a duplicate within 30 s was sent"
pass "duplicates within 30 s are dropped"

mkagent t1b; : > "$A/state/t1b.d/events"; once
ev t1b t1b timed-out 'stopped after 8h (limit 8h) while working; the clone is kept: agent diff t1b'; once
tail -1 "$GOT" | grep -q '^timed-out|t1b: hit its time limit|stopped after 8h (limit 8h) while working' || fail "timed-out: $(tail -1 "$GOT")"
pass "a timed-out event notifies, with the agent's message"

# partial line: not read until it is complete
mkagent t2; : > "$A/state/t2.d/events"; once
printf '2026-11-27 10:00:00 t2 done' >> "$A/state/t2.d/events"; before="$(n)"; once
[[ "$(n)" == "$before" ]] || fail "half-written line was processed"
printf '          \n' >> "$A/state/t2.d/events"; once
[[ "$(n)" == $((before + 1)) ]] || fail "completed line not processed"
pass "a half-written line waits until it is complete"

# hostile content
mkagent t3; : > "$A/state/t3.d/events"; once
ev t3 other-name needs-you $'line1\nESC\e[31mred\e[0m \x01\x07 '"$(head -c 400 /dev/zero | tr '\0' z)"
once
last="$(tail -1 "$GOT")"
[[ "$last" == "needs-you|t3: needs you|"* ]] || fail "task name must come from the directory, got: $last"
[[ "$last" != *$'\e'* && "$last" != *$'\a'* ]] || fail "control characters leaked"
(( ${#last} < 260 )) || fail "message not truncated (${#last})"
ev t3 t3 rm-rf-everything; ev t3 t3 working; before="$(n)"; once
[[ "$(n)" == "$before" ]] || fail "unknown event words were notified"
pass "agent text is stripped and truncated, the name comes from the directory, unknown events are ignored"

ln -s "$T/conf" "$A/state/t3.d/link"; mkagent t4; rm -f "$A/state/t4.d/events"; ln -s "$T/conf" "$A/state/t4.d/events"; before="$(n)"; once
[[ "$(n)" == "$before" ]] || fail "a symlinked events file was read"
pass "a symlinked events file is ignored"

# --- rate limit --------------------------------------------------------------------------------
for i in 1 2 3 4 5 6 7 8; do mkagent "r$i"; : > "$A/state/r$i.d/events"; done; once
for i in 1 2 3 4 5 6 7 8; do ev "r$i" "r$i" done; done
before="$(n)"; once
(( $(n) - before == 6 )) || fail "expected 5 notifications plus one summary, got $(( $(n) - before ))"
tail -1 "$GOT" | grep -q '^more|3 more agent events|' || fail "summary: $(tail -1 "$GOT")"
pass "one pass sends at most 5 notifications, then one summary"

# --- inbox outcomes ----------------------------------------------------------------------------
mkdir -p "$A/inbox/results"; printf 'status=opened\nurl=https://github.com/o/r/pull/7\ndetail=draft PR opened\n' > "$A/inbox/results/pr-a.pr.result"
{ echo '2026-11-27 11:00:00 pr-a.pr.result opened: draft PR opened'
  echo '2026-11-27 11:00:01 pr-b.pr.result failed: agent pr exited 1: boom'
  echo '2026-11-27 11:00:02 pr-c.pr.result needs-manual-review: changes .github/workflows/ci.yml'
  echo '2026-11-27 11:00:03 pr-d.pr.result rejected: agent is not done'
  echo '2026-11-27 11:00:04 launch-a launched: repo=x'
  echo '2026-11-27 11:00:05 launch-b failed: agent new exited 3'
  echo '2026-11-27 11:00:06 pr-e.diff.result ok: agent diff of pr-e'
  echo '2026-11-27 11:00:07 Bad_Name.pr.result failed: x'; } >> "$A/inbox/log"
: > "$GOT"; rm -f "$T"/ns/last.*; once
grep -q '^pr-opened|PR opened: pr-a|https://github.com/o/r/pull/7$' "$GOT" || fail "PR opened with url: $(cat "$GOT")"
grep -q '^pr-failed|PR failed: pr-b|agent pr exited 1: boom$' "$GOT" || fail "PR failed"
grep -q '^pr-review|PR needs your review: pr-c|changes .github/workflows/ci.yml$' "$GOT" || fail "needs-manual-review"
grep -q '^pr-failed|PR refused: pr-d|' "$GOT" || fail "PR rejected"
grep -q '^launch-failed|Launch failed: launch-b|' "$GOT" || fail "launch failed"
[[ "$(n)" == 5 ]] || fail "launched, diff results and bad names must not notify: $(cat "$GOT")"
pass "inbox outcomes: PR opened (with URL), failed, refused, needs review, and failed launches; not routine ones"

# --- agent-review verdicts ------------------------------------------------------------------------
mkdir -p "$A/review"
{ echo '2026-11-27 12:00:00 rv-a pr-requested: tests passed; draft PR requested from agent-inbox'
  echo '2026-11-27 12:00:01 rv-b tests-failed: tests exited 2; log: /x/rv-b.test.log'
  echo '2026-11-27 12:00:02 rv-c manual-review: changes CI or review config (.github/workflows/ci.yml)'
  echo '2026-11-27 12:00:03 rv-d error: podman not found'
  echo '2026-11-27 12:00:04 rv-e no-commits: finished with no commits'
  echo "2026-11-27 12:00:04 rv-f incomplete: agent reported 'blocked'; not tested"
  echo '2026-11-27 12:00:04 rv-g no-outcome: agent finished without writing an outcome'
  echo '2026-11-27 12:00:05 Bad_Name tests-failed: x'; } >> "$A/review/log"
: > "$GOT"; rm -f "$T"/ns/last.*; once
grep -q '^review-failed|Tests failed: rv-b|tests exited 2' "$GOT" || fail "review tests-failed: $(cat "$GOT")"
grep -q '^pr-review|Needs your review: rv-c|' "$GOT" || fail "review manual-review"
grep -q '^review-failed|Review error: rv-d|podman not found$' "$GOT" || fail "review error"
grep -q '^review-failed|Agent did not finish: rv-f|' "$GOT" || fail "review incomplete"
grep -q '^review-failed|Agent gave no outcome: rv-g|' "$GOT" || fail "review no-outcome"
[[ "$(n)" == 5 ]] || fail "pr-requested, no-commits and bad names must not notify: $(cat "$GOT")"
pass "review verdicts: tests failed, needs review and errors notify; pr-requested and no-commits do not"
echo '2026-11-27 12:01:00 rv-v verify-failed: verify exited 1 (FAIL asan); log: /x/rv-v.verify.log' >> "$A/review/log"
: > "$GOT"; once
grep -q '^review-failed|Verify failed: rv-v|verify exited 1' "$GOT" || fail "review verify-failed: $(cat "$GOT")"
[[ "$(n)" == 1 ]] || fail "only the new verdict should notify: $(cat "$GOT")"
pass "a verify-failed verdict notifies"


# --- stuck agents ------------------------------------------------------------------------------
mkagent s1; echo "working 1" > "$A/state/s1.d/status"
mkagent s2; echo "working $(date +%s)" > "$A/state/s2.d/status"
mkagent s3; echo "done 1" > "$A/state/s3.d/status"
: > "$GOT"; rm -f "$T"/ns/last.*; once
[[ "$(n)" == 1 ]] && grep -q '^stuck|s1 may be stuck|' "$GOT" || fail "stuck detection: $(cat "$GOT")"
rm -f "$T"/ns/last.*; once; [[ "$(n)" == 1 ]] || fail "a stall was reported twice"
echo "working 2" > "$A/state/s1.d/status"; rm -f "$T"/ns/last.*; once
[[ "$(n)" == 2 ]] || fail "a new stall of the same agent was not reported"
printf 'STALL_MINUTES=0\n' >> "$T/conf"; echo "working 3" > "$A/state/s1.d/status"; rm -f "$T"/ns/last.*; once
[[ "$(n)" == 2 ]] || fail "STALL_MINUTES=0 should disable stall checks"
sed -i '/STALL_MINUTES/d' "$T/conf"
pass "a long-silent working agent is reported once per stall, and not when active, done, or disabled"

# --- host agents' events.log -------------------------------------------------------------------
printf '2026-11-27 12:00:00 hosty          done       \n' >> "$A/events.log"; : > "$GOT"; rm -f "$T"/ns/last.*
once; [[ "$(n)" == 0 ]] && true  # first sight of events.log baselines it
printf '2026-11-27 12:05:00 hosty          done       \n' >> "$A/events.log"; once
grep -q '^done|hosty: done|' "$GOT" || fail "host events.log not read: $(cat "$GOT")"
pass "host agents' events.log is watched too"

# --- channels ----------------------------------------------------------------------------------
: > "$CURLS"; : > "$GOT"
"$BIN" test >/dev/null; grep -q '^test|agent-notify test|' "$GOT" || fail "test did not go through NOTIFY_CMD"
[[ ! -s "$CURLS" ]] || fail "curl was called without NTFY_URL configured"
pass "nothing goes to the network unless NTFY_URL is configured"

echo 'sekret-token' > "$T/tok"; chmod 600 "$T/tok"
printf 'NTFY_URL=https://ntfy.example/topic-123\nNTFY_TOKEN_FILE=%s\n' "$T/tok" > "$T/conf"
mkagent n1; : > "$A/state/n1.d/events"; once; ev n1 n1 needs-you 'approve?'; : > "$CURLS"; once
grep -qx 'https://ntfy.example/topic-123' "$CURLS" && grep -qx 'Title: n1: needs you' "$CURLS" \
  && grep -qx 'Priority: high' "$CURLS" && grep -qx 'Authorization: Bearer sekret-token' "$CURLS" \
  && grep -qx 'approve?' "$CURLS" || fail "ntfy request wrong: $(cat "$CURLS")"
ev n1 n1 done; : > "$CURLS"; once; grep -qx 'Priority: default' "$CURLS" || fail "done should be default priority"
grep -rq 'sekret-token' "$A/notify.log" && fail "token leaked into the log"
pass "ntfy: topic URL, title, priority and bearer token are sent; the token is never logged"

# --- agent-notify ntfy <url> -------------------------------------------------------------------
printf '# keep me\nSTALL_MINUTES=30\nNTFY_URL=https://old.example/x\n' > "$T/conf"; : > "$CURLS"
"$BIN" ntfy https://ntfy.example/new-topic >/dev/null
[[ "$(grep -c '^NTFY_URL=' "$T/conf")" == 1 ]] && grep -qx 'NTFY_URL=https://ntfy.example/new-topic' "$T/conf" \
  && grep -qx '# keep me' "$T/conf" && grep -qx 'STALL_MINUTES=30' "$T/conf" || fail "ntfy did not update the config cleanly: $(cat "$T/conf")"
[[ "$(stat -c %a "$T/conf")" == 600 ]] || fail "config not private"
grep -qx 'https://ntfy.example/new-topic' "$CURLS" && grep -qx 'Title: agent-notify test' "$CURLS" || fail "ntfy did not send a test"
before="$(cat "$T/conf")"; "$BIN" ntfy 'not a url' 2>/dev/null && fail "bad ntfy url accepted"; [[ "$(cat "$T/conf")" == "$before" ]] || fail "bad url changed the config"
rm -f "$T/conf"; "$BIN" ntfy https://ntfy.example/fresh >/dev/null; grep -qx 'NTFY_URL=https://ntfy.example/fresh' "$T/conf" || fail "ntfy with no config file"
pass "agent-notify ntfy <url> saves the channel, keeps other settings, and sends a test"

# --- config validation -------------------------------------------------------------------------
for bad in 'NTFY_URL=ftp://x' 'NTFY_URL=https://a b' 'NOTIFY_CMD=relative/sink' "NOTIFY_CMD=$T/sink --flag" 'STALL_MINUTES=abc' 'EVIL=$(touch pwn)' 'NTFY_TOKEN_FILE=rel'; do
  echo "$bad" > "$T/conf"; "$BIN" once 2>/dev/null && fail "accepted config: $bad"
done
[[ ! -e pwn ]] || fail "config was executed"
rm -f "$T/conf"; "$BIN" once || fail "a missing config must be fine (log only)"
pass "bad config is refused and never executed; no config means log only"

# --- CI on the PRs the inbox opened ---------------------------------------------------------------------
# A fake `gh`: pr view, pr checks and run view answer from files, and every call is counted.
printf 'NOTIFY_CMD=%s\n' "$T/sink" > "$T/conf"; rm -f "$A"/inbox/results/*.pr.result; rm -f "$T"/ns/ci.*
export AGENT_NOTIFY_CI_INTERVAL=0 AGENT_NOTIFY_CI_DIR="$T/ci"
GHCALLS="$T/gh-calls"; : > "$GHCALLS"
cat > "$T/bin/gh" <<GHEOF
#!/usr/bin/env bash
echo "\$1 \$2" >> "$GHCALLS"
case "\$1 \$2" in
  "pr view") cat "$T/gh-view" ;;
  "pr checks") cat "$T/gh-checks"; exit 8 ;;
  "run view") cat "$T/gh-log" ;;
esac
GHEOF
chmod +x "$T/bin/gh"
ghn() { grep -c "^$1" "$GHCALLS" || true; }
view() { printf '{"state":"%s","headRefOid":"%s"}\n' "$1" "$2" > "$T/gh-view"; }
SHA1=1111111111111111111111111111111111111111; SHA2=2222222222222222222222222222222222222222
U=https://github.com/o/r/pull/7
printf 'status=opened\nurl=%s\n' "$U" > "$A/inbox/results/cinew.pr.result"
printf 'status=opened\nurl=%s\n' "https://evil.example/o/r/pull/7" > "$A/inbox/results/cibad.pr.result"
printf 'status=failed\ndetail=x\n' > "$A/inbox/results/cifailed.pr.result"
reset() { : > "$GOT"; rm -f "$T"/ns/last.*; }

view OPEN $SHA1
echo '[{"name":"build-test (clang-18)","bucket":"pass","link":"x"},{"name":"asan","bucket":"pending","link":"x"}]' > "$T/gh-checks"
reset; once
[[ "$(n)" == 0 ]] || fail "notified while a check was still running: $(cat "$GOT")"
[[ "$(ghn 'pr view')" -ge 1 ]] || fail "the fake gh was never called"
pass "CI: nothing is said while checks are still running"

printf '%s\n' '[{"name":"build-test (clang-18)","bucket":"fail","link":"https://github.com/o/r/actions/runs/9/job/55"},{"name":"format","bucket":"pass","link":"y"}]' > "$T/gh-checks"
J=$'build-test (clang-18)\tConfigure\t'
printf '%s\n' "${J}2026-12-13T22:34:58.9Z -- Running vcpkg install - done" "${J}2026-12-13T22:34:59.4Z CMake Error at tests/CMakeLists.txt:24 (add_dependencies):" "${J}2026-12-13T22:34:59.4Z   The dependency target \"dantes-bt\" of target \"dantes_tests\" does not exist." "${J}2026-12-13T22:34:59.4Z CMake Generate step failed." $'ESC\x1b[31mred' > "$T/gh-log"
reset; once
[[ "$(n)" == 1 ]] || fail "expected one CI failure ping: $(cat "$GOT")"
grep -q '^ci-failed|CI failed: cinew|build-test (clang-18) | ' "$GOT" || fail "failure ping: $(cat "$GOT")"
grep -q 'The dependency target "dantes-bt"' "$GOT" || fail "the error message (the line after the 'CMake Error at ...:' header) should be in the ping: $(cat "$GOT")"
! grep -q '2026-12-13T22' "$GOT" || fail "the timestamp prefix was not stripped from the ping: $(cat "$GOT")"
[[ "$(wc -c < "$GOT")" -lt 220 ]] || fail "ping is too long for a phone: $(cat "$GOT")"
grep -q "$T/ci/cinew.log" "$GOT" || fail "the ping does not say where the log is"
grep -q 'dantes-bt' "$T/ci/cinew.log" && grep -q 'Generate step failed' "$T/ci/cinew.log" || fail "log not saved: $(cat "$T/ci/cinew.log")"
grep -q $'\x1b' "$T/ci/cinew.log" && fail "control characters were kept in the saved log"
grep -qx 'verdict=fail' "$T/ci/cinew.status" || fail "status file: $(cat "$T/ci/cinew.status")"
pass "CI: a failed PR gets one ping with the job, the first error and the saved log; the log is cleaned"

reset; once; once
[[ "$(n)" == 0 ]] || fail "the same failure on the same commit was reported again"
pass "CI: the same failing commit is not reported twice"

view OPEN $SHA2; reset; once
[[ "$(n)" == 1 ]] && grep -q '^ci-failed|' "$GOT" || fail "a new failing commit should be reported: $(cat "$GOT")"
pass "CI: a new commit that still fails is reported again"

echo '[{"name":"build-test (clang-18)","bucket":"pass","link":"x"},{"name":"format","bucket":"skipping","link":"y"}]' > "$T/gh-checks"
reset; once
grep -q '^ci-passed|CI green: cinew|' "$GOT" || fail "green not reported: $(cat "$GOT")"
[[ ! -e "$T/ci/cinew.log" ]] || fail "a stale failure log was kept after CI went green"
pass "CI: when every check passes you get one ping, and the old failure log is removed"

view MERGED $SHA2; reset; once
before="$(ghn 'pr view')"; once; once
[[ "$(n)" == 0 && "$(ghn 'pr view')" == "$before" ]] || fail "a merged PR was polled again (view calls $before -> $(ghn 'pr view'))"
pass "CI: a merged or closed PR stops being polled"

# only valid GitHub PR URLs from a PR the inbox actually opened; never asks gh about anything else
grep -q 'evil' "$GHCALLS" && fail "gh was called for a bad URL"
pass "CI: bad URLs and PRs that failed to open are ignored"

# rate limit: with a real interval the later passes do not call gh again
export AGENT_NOTIFY_CI_INTERVAL=3600; rm -f "$T"/ns/ci.last "$T"/ns/ci.*.closed "$T"/ns/ci.cinew; : > "$GHCALLS"; view OPEN $SHA1
once; c1="$(ghn 'pr view')"; once; once
[[ "$c1" -ge 1 && "$(ghn 'pr view')" == "$c1" ]] || fail "CI polling ignored CI_INTERVAL ($c1 -> $(ghn 'pr view'))"
pass "CI: polling GitHub is rate-limited to CI_INTERVAL"

echo "all notify tests passed"
