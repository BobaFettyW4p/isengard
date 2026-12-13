#!/usr/bin/env bash
# Install agent-notify and its systemd user service. Run on the host, outside any Claude sandbox.
# Safe to re-run. Sends nothing anywhere until ~/.config/agent-notify.conf names a channel.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
unit_dir="$HOME/.config/systemd/user"
conf="$HOME/.config/agent-notify.conf"

mkdir -p "$HOME/.local/bin" "$unit_dir" "$HOME/.config"
install -m 755 "$root/bin/agent-notify" "$HOME/.local/bin/agent-notify"
install -m 644 "$root/systemd/agent-notify.service" "$unit_dir/"
if [[ ! -e "$conf" ]]; then
  cat > "$conf" <<'CONF'
# agent-notify channel. Uncomment one. See `agent-notify` (top of the script) for all keys.
#NTFY_URL=https://ntfy.example/pick-a-long-random-topic
#NTFY_TOKEN_FILE=/home/you/.config/agent-notify.token
#NOTIFY_CMD=/home/you/bin/my-notifier
#STALL_MINUTES=60
CONF
  chmod 600 "$conf"
  echo "wrote $conf (no channel configured yet: notifications go to ~/agents/notify.log only)"
fi
systemctl --user daemon-reload
systemctl --user enable agent-notify.service
# restart, not just start: the service is a long-running script, so an update needs it relaunched.
systemctl --user restart agent-notify.service
echo "installed agent-notify; service: $(systemctl --user is-active agent-notify.service)"
echo "try it: agent-notify test"
if [[ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)" != yes ]]; then
  echo "note: lingering is off, so the watcher stops when you log out; for a headless box run: loginctl enable-linger $USER"
fi
