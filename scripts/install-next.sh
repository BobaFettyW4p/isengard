#!/usr/bin/env bash
# Install agent-next and its systemd user timer. Run on the host, after scripts/install-inbox.sh.
# Safe to re-run. The timer does nothing until ~/.config/agent-next.conf names a plan:
#   NEXT_PLANS=dantes          # space-separated plan repos (base clones under ~/agents/repos)
#   NEXT_MAX=3                 # optional: fewer slots than the inbox cap
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
unit_dir="$HOME/.config/systemd/user"
conf="$HOME/.config/agent-next.conf"

command -v gh >/dev/null || echo "note: gh not found; agent-next needs it (with your login) to read PR state"
[[ -x "$HOME/.local/bin/agent-inbox" ]] || echo "note: agent-inbox is not installed; run scripts/install-inbox.sh"
mkdir -p "$HOME/.local/bin" "$unit_dir"
install -m 755 "$root/bin/agent-next" "$HOME/.local/bin/agent-next"
install -m 644 "$root"/systemd/agent-next.{service,timer} "$unit_dir/"
systemctl --user daemon-reload
systemctl --user enable --now agent-next.timer

echo "installed agent-next; timer: $(systemctl --user is-active agent-next.timer)"
if [[ -f "$conf" ]]; then
  echo "plans: $(sed -n 's/^NEXT_PLANS=//p' "$conf")"
else
  echo "no plans configured yet: write NEXT_PLANS=<plan-repo> to $conf (check first with: agent-next -n <plan-repo>)"
fi
