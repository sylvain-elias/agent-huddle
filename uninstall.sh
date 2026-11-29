#!/bin/bash
# Removes everything install.sh added: the menu bar widget, its login item, its hooks and the VS Code helper.
# Hooks are taken out of ~/.claude and every ~/.claude-* config folder that has them (such as ~/.claude-work
# used with CLAUDE_CONFIG_DIR); a config folder elsewhere needs `CLAUDE_SETTINGS=<its settings.json> node
# hooks.mjs remove`. Your other Claude Code settings are left as they are.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL="com.agenthuddle.widget"
STATE="$HOME/.agent-huddle"
APP="$HOME/Applications/Agent Huddle.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
pkill -f "Agent Huddle.app/Contents/MacOS/AgentHuddle" 2>/dev/null
rm -f "$PLIST"
rm -rf "$APP"
echo "removed the menu bar widget and its login item"

# ~/.claude/settings.json, plus any ~/.claude-*/settings.json that runs our hook. A symlink to a file already
# in the list is skipped (hooks.mjs edits the file it points to, so the link stays a link).
real() { node -e 'try { console.log(require("fs").realpathSync(process.argv[1])) } catch { console.log(process.argv[1]) }' "$1" 2>/dev/null || echo "$1"; }
SETTINGS=("$HOME/.claude/settings.json")
SEEN="|$(real "$HOME/.claude/settings.json")|"
for f in "$HOME"/.claude-*/settings.json; do
  [[ -f "$f" ]] && grep -q ".agent-huddle/hook.js" "$f" || continue
  r="$(real "$f")"
  [[ "$SEEN" == *"|$r|"* ]] && continue
  SEEN+="$r|"
  SETTINGS+=("$f")
done
for f in "${SETTINGS[@]}"; do
  if command -v node >/dev/null; then
    CLAUDE_SETTINGS="$f" node "$HERE/hooks.mjs" remove
  else
    echo "Node.js not found: remove the entries that run .agent-huddle/hook.js from $f by hand"
  fi
done

CODE="$(command -v code || true)"
[[ -z "$CODE" && -x "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" ]] && CODE="/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
if [[ -n "$CODE" ]] && "$CODE" --list-extensions 2>/dev/null | grep -qi "^agent-huddle.agent-huddle$"; then
  "$CODE" --uninstall-extension agent-huddle.agent-huddle >/dev/null 2>&1 && echo "removed the VS Code helper"
fi
rm -rf "$HOME/.vscode/extensions"/agent-huddle.agent-huddle-* 2>/dev/null
defaults delete "$LABEL" 2>/dev/null   # the widget's saved settings: mute, account filter, one-row view

rm -rf "$STATE"
echo "Agent Huddle is uninstalled."
