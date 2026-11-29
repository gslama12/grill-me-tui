#!/bin/sh
# Removes what ./install.sh added: the symlinks that point into this clone, the grill Stop hook
# and CLAUDE_CODE_STOP_HOOK_BLOCK_CAP (only if it is still "200"). Safe to run again.
set -eu
CDPATH=

# The clone this script is in, also when run through a symlink to it.
script=$0
while [ -L "$script" ]; do
  to=$(readlink "$script")
  case $to in
    /*) script=$to ;;
    *) script=$(dirname "$script")/$to ;;
  esac
done
repo=$(cd "$(dirname "$script")" && pwd -P)
config=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
if [ -d "$config" ]; then config=$(cd "$config" && pwd); fi

# unlink <target>: removes <target> if it is a symlink into this clone.
unlink_ours() {
  if [ -L "$1" ]; then
    case "$(readlink "$1")" in
      "$repo"/*)
        rm "$1"
        echo "removed  $1"
        return
        ;;
    esac
    echo "kept     $1 (points to $(readlink "$1"), not into $repo)"
  elif [ -e "$1" ]; then
    echo "kept     $1 (not a symlink)"
  fi
}

# Settings first: if they can't be changed, the links stay, so the Stop hook never points at nothing.
if command -v bun >/dev/null 2>&1; then
  bun "$repo/scripts/settings.ts" uninstall "$config/settings.json"
elif grep -q '/grill/hook\.' "$config/settings.json" 2>/dev/null; then
  echo "error: bun is not installed, so the Stop hook can't be removed from $config/settings.json." >&2
  echo "Nothing was changed. Install bun, or remove the hook that runs .../grill/hook.sh (and, if you" >&2
  echo "like, env.CLAUDE_CODE_STOP_HOOK_BLOCK_CAP) by hand, then run uninstall.sh again." >&2
  exit 1
fi

unlink_ours "$config/grill"
unlink_ours "$config/skills/grill"
unlink_ours "$config/skills/grill-docs"
unlink_ours "$HOME/.local/bin/grill"

echo
echo "grill is uninstalled. Restart Claude Code to unload the hook."
echo "The grilling skill was left in place; to remove it too: npx skills remove grilling -g -a claude-code -y"
