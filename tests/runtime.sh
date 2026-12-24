#!/usr/bin/env bash
# Test for the sandbox runtime limit in bin/agent, with a fake `podman` (no containers, no API usage) and a real
# tmux and git. Covers: the --timeout flag, the duration parser, what happens when the container ends at the
# limit while the agent was working vs. idle-and-done, and a normal or early exit. Temp dirs only.
set -euo pipefail

AGENT_BIN="${AGENT_BIN:-$(cd "$(dirname "$0")/.." && pwd)/bin/agent}"
T="$(mktemp -d)"
export AGENTS_HOME="$T/agents"
export HOME="$T/home"; mkdir -p "$HOME"
export PATH="$T/bin:$PATH"
export AGENT_GIT_NAME="Test Agent" AGENT_GIT_EMAIL="test-agent@example.invalid"
A="$AGENT_BIN"
mkdir -p "$T/bin"

cleanup() {
  for n in rt-a rt-b rt-c rt-d rt-e rt-f; do "$A" rm "$n" --force >/dev/null 2>&1 || true; done
  tmux kill-server >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   - $*"; }

# Fake podman: records `run` arguments; how the "container" ends is set per test in $T/podman-mode:
#   exit0         ends at once with status 0
#   timeout       sleeps for the --timeout value, then ends with 137 (what a killed container reports)
#   sleep         runs until killed (an agent that is still working)
cat > "$T/bin/podman" <<EOT
#!/usr/bin/env bash
case "\$1 \$2" in
  "image exists"|"secret exists"|"rm -f") exit 0 ;;
esac
[[ "\$1" == run ]] || exit 0
{ for a in "\$@"; do echo "arg=\$a"; done; echo ---; } >> "$T/podman-calls"
secs=""; prev=""
for a in "\$@"; do [[ "\$prev" == --timeout ]] && secs="\$a"; prev="\$a"; done
case "\$(cat "$T/podman-mode" 2>/dev/null || echo exit0)" in
  timeout) sleep "\${secs:-1}"; exit 137 ;;
  sleep) exec sleep 600 ;;
  *) exit 0 ;;
esac
EOT
chmod +x "$T/bin/podman"
: > "$T/podman-calls"

git init -q "$T/repo"
git -C "$T/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$T/repo" branch -M main

last_run() { awk 'BEGIN{RS="---\n"} END{printf "%s", $0}' "$T/podman-calls"; }
timeout_arg() { last_run | awk -F= '/^arg=--timeout$/ { getline; sub("arg=", ""); print; exit }'; }
events() { cat "$AGENTS_HOME/state/$1.d/events" 2>/dev/null || true; }
status_word() { awk '{ print $1 }' "$AGENTS_HOME/state/$1.d/status"; }
# podman runs inside the tmux session, a moment after `agent new` returns: wait until this run is recorded.
runs() { grep -c '^---$' "$T/podman-calls" || true; }
new() {
  local before; before="$(runs)"
  echo exit0 > "$T/podman-mode"; "$A" new --sandbox "$@" >/dev/null
  for _ in $(seq 100); do [[ "$(runs)" -gt "$before" ]] && return 0; sleep 0.1; done
  fail "podman was never run for: $*"
}

# --- the flag and the parser ------------------------------------------------------------------------------------
new "$T/repo" rt-a 'task'
[[ "$(timeout_arg)" == 28800 ]] || fail "default limit should be --timeout 28800 (8h), got '$(timeout_arg)'"
grep -qx 'MAX_RUNTIME=28800' "$AGENTS_HOME/state/rt-a.env" || fail "limit not recorded in the state file"
new --max-runtime 90m "$T/repo" rt-b 'task'; [[ "$(timeout_arg)" == 5400 ]] || fail "90m: got '$(timeout_arg)'"
new --max-runtime 45 "$T/repo" rt-c 'task';  [[ "$(timeout_arg)" == 45 ]] || fail "45: got '$(timeout_arg)'"
AGENT_SANDBOX_MAX_RUNTIME=2h new "$T/repo" rt-d 'task'; [[ "$(timeout_arg)" == 7200 ]] || fail "env 2h: got '$(timeout_arg)'"
new --max-runtime 0 "$T/repo" rt-e 'task'
[[ -z "$(timeout_arg)" ]] || fail "0 should mean no --timeout flag, got '$(timeout_arg)'"
for bad in 8d 1.5h -5 abc 99999999 720001h; do
  out="$("$A" new --sandbox --max-runtime "$bad" "$T/repo" rt-bad 'task' 2>&1 || true)"
  [[ "$out" == *"bad max runtime"* ]] || fail "'$bad' should be rejected, got: $out"
  [[ ! -e "$AGENTS_HOME/state/rt-bad.env" ]] || fail "'$bad': an agent was created anyway"
done
out="$("$A" new --max-runtime 1h "$T/repo" rt-nosb x 2>&1 || true)"
[[ "$out" == *"only applies to --sandbox"* ]] || fail "--max-runtime without --sandbox: $out"
pass "podman gets --timeout (default 8h, per agent, or from the environment; 0 = none); bad durations are refused before anything is created"

# --- what the exit handler does -------------------------------------------------------------------------------
# set_started <name> <seconds ago>; run_exit <name> <exit code>
set_started() { sed -i.bak "s/^STARTED=.*/STARTED=$(( $(date +%s) - $2 ))/" "$AGENTS_HOME/state/$1.env"; rm -f "$AGENTS_HOME/state/$1.env.bak"; }
run_exit() { "$A" sandbox-exit "$1" "$2"; }
echo "working $(date +%s)" > "$AGENTS_HOME/state/rt-b.d/status"

set_started rt-b 5400; run_exit rt-b 137
[[ "$(status_word rt-b)" == timed-out ]] || fail "a working agent killed at its limit should be 'timed-out', is '$(status_word rt-b)'"
[[ "$(events rt-b)" == *" rt-b "*"timed-out"*"stopped after 1h (limit 1h) while working"*"agent diff rt-b"* ]] || fail "event: $(events rt-b)"
pass "killed at the limit while working: status timed-out and an event naming the limit"

echo "done $(date +%s)" > "$AGENTS_HOME/state/rt-c.d/status"
set_started rt-c 45; run_exit rt-c 137
[[ "$(status_word rt-c)" == done && -z "$(events rt-c)" ]] || fail "an idle, finished agent reaped at the limit should stay quiet: $(status_word rt-c) / $(events rt-c)"
pass "reaped at the limit after finishing: stays done, no event"

echo "needs-you $(date +%s)" > "$AGENTS_HOME/state/rt-d.d/status"
set_started rt-d 7200; run_exit rt-d 137
[[ "$(status_word rt-d)" == timed-out && "$(events rt-d)" == *"while needs-you"* ]] || fail "needs-you at the limit: $(events rt-d)"
pass "killed at the limit while waiting on you: timed-out"

echo "working $(date +%s)" > "$AGENTS_HOME/state/rt-a.d/status"
set_started rt-a 600; run_exit rt-a 137
[[ "$(status_word rt-a)" == working && -z "$(events rt-a)" ]] || fail "an early kill (OOM, crash) is not a timeout: $(status_word rt-a) / $(events rt-a)"
set_started rt-a 30000; run_exit rt-a 0
[[ "$(status_word rt-a)" == working && -z "$(events rt-a)" ]] || fail "a clean exit is not a timeout"
echo "working $(date +%s)" > "$AGENTS_HOME/state/rt-e.d/status"
set_started rt-e 99999; run_exit rt-e 137
[[ "$(status_word rt-e)" == working && -z "$(events rt-e)" ]] || fail "an agent with no limit can't time out"
run_exit no-such-agent 137; run_exit 'Bad Name' 137; run_exit rt-a notanumber
pass "an early kill, a clean exit, no limit, unknown names and junk arguments are ignored"

# --- end to end: the tmux session calls the handler when the container ends --------------------------------------
echo timeout > "$T/podman-mode"
"$A" new --sandbox --max-runtime 3 "$T/repo" rt-f 'task' >/dev/null
for _ in $(seq 1 40); do [[ "$(status_word rt-f)" == timed-out ]] && break; sleep 0.5; done
[[ "$(status_word rt-f)" == timed-out ]] || fail "the tmux session did not report the timeout (status '$(status_word rt-f)')"
[[ "$(events rt-f)" == *"timed-out"* ]] || fail "no event from the live session: $(events rt-f)"
pass "a container that dies at its limit is reported by the tmux session itself"

echo "all runtime tests passed"
