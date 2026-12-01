#!/usr/bin/env bash
# Install agent-review and its systemd user timer. Run on the host, after scripts/install-inbox.sh.
# Safe to re-run. The timer reviews nothing until a repo opts in with ~/agents/repos/<repo>.review:
#   TEST_CMD=ctest --test-dir build        run with `bash -c` inside the repo's inbox image, in the branch root
#   TEST_TIMEOUT=1800                      optional, seconds (at most 7200)
# Check what it would pick up first with: agent-review run -n
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
unit_dir="$HOME/.config/systemd/user"

command -v podman >/dev/null || echo "note: podman not found; agent-review runs tests in a container"
[[ -x "$HOME/.local/bin/agent-inbox" ]] || echo "note: agent-inbox is not installed; run scripts/install-inbox.sh"
mkdir -p "$HOME/.local/bin" "$unit_dir"
install -m 755 "$root/bin/agent-review" "$HOME/.local/bin/agent-review"
install -m 644 "$root"/systemd/agent-review.{service,timer} "$unit_dir/"
systemctl --user daemon-reload
systemctl --user enable --now agent-review.timer

echo "installed agent-review; timer: $(systemctl --user is-active agent-review.timer)"
shopt -s nullglob
opted=("$HOME"/agents/repos/*.review)
if (( ${#opted[@]} )); then
  echo "reviewing repos: $(for f in "${opted[@]}"; do basename "$f" .review; done | tr '\n' ' ')"
else
  echo "no repo has opted in yet: write TEST_CMD=<command> to ~/agents/repos/<repo>.review"
fi
