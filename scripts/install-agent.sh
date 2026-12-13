#!/usr/bin/env bash
# Install bin/agent to ~/.local/bin, copy the sandbox image sources to ~/agents/sandbox,
# and run first-time setup (directories, default allowlist, Claude Code hooks).
# Also re-installs the companion tools (agent-inbox, -next, -notify, -review) that are already
# installed, each through its own installer, so `agent update` doesn't leave them stale. A tool
# that was never installed is left alone: install it once with scripts/install-<tool>.sh.
# Safe to re-run; backs up settings.json.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
agents_home="${AGENTS_HOME:-$HOME/agents}"

mkdir -p "$HOME/.local/bin" "$agents_home"
install -m 755 "$root/bin/agent" "$HOME/.local/bin/agent"
rm -rf "$agents_home/sandbox"
cp -r "$root/sandbox" "$agents_home/sandbox"
if src="$(git -C "$root" remote get-url origin 2>/dev/null)"; then echo "$src" > "$agents_home/source"; fi
"$HOME/.local/bin/agent" setup

# Companion tools. inbox first: the others expect it. Keep going if one fails so the rest are still
# refreshed, but then leave 'version' alone, so the next 'agent update' tries again and the failure
# can't hide behind an up-to-date version.
failed=()
for tool in inbox next notify review; do
  if [[ -x "$HOME/.local/bin/agent-$tool" && -f "$root/scripts/install-$tool.sh" ]]; then
    echo "re-installing agent-$tool"
    bash "$root/scripts/install-$tool.sh" || failed+=("agent-$tool")
  fi
done
if (( ${#failed[@]} )); then
  echo "FAILED to re-install: ${failed[*]}; the recorded version is unchanged, so 'agent update' will retry" >&2
  exit 1
fi

# Record what is installed, for 'agent update'. Last, so it only says so once everything is.
if rev="$(git -C "$root" rev-parse HEAD 2>/dev/null)"; then echo "$rev" > "$agents_home/version"; fi
echo "installed: $HOME/.local/bin/agent (sandbox sources in $agents_home/sandbox)"
echo "for --sandbox agents: agent image build && agent token set"
