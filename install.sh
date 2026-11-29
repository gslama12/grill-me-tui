#!/bin/sh
# Installs /grill and /grill-docs from this clone: symlinks the hook, TUI and skills into the Claude Code config
# dir (${CLAUDE_CONFIG_DIR:-~/.claude}) and adds the Stop hook to its settings.json.
# Safe to run again, e.g. after moving the clone. Undo with ./uninstall.sh.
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
bin=$HOME/.local/bin
stamp=$(date +%Y%m%d-%H%M%S)

if ! command -v bun >/dev/null 2>&1; then
  echo "error: bun is not installed (grill runs on Bun). Install it, then run ./install.sh again:" >&2
  echo "  brew install oven-sh/bun/bun" >&2
  echo "  or: curl -fsSL https://bun.sh/install | bash" >&2
  echo "  (see https://bun.sh)" >&2
  exit 1
fi
# A clone that is, or is inside, a path to be linked would be moved aside and linked to itself.
dir=$repo
while :; do
  for target in "$config/grill" "$config/skills/grill" "$config/skills/grill-docs" "$bin/grill"; do
    if [ ! -L "$target" ] && [ "$dir" -ef "$target" ]; then
      echo "error: this clone ($repo) is in the way: install.sh puts a link at $target." >&2
      echo "Nothing was changed. Move the clone elsewhere, e.g. to ~/.local/share/grill-me-tui, and run" >&2
      echo "install.sh from there." >&2
      exit 1
    fi
  done
  [ "$dir" = / ] && break
  dir=$(dirname "$dir")
done
mkdir -p "$config"
config=$(cd "$config" && pwd)

# link <target> <source>: makes <target> a symlink to <source>, moving anything else there aside.
link() {
  if [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]; then
    echo "ok       $1"
    return
  fi
  mkdir -p "$(dirname "$1")"
  if [ -e "$1" ] || [ -L "$1" ]; then
    mv "$1" "$1.bak.$stamp"
    echo "moved    $1 -> $1.bak.$stamp"
  fi
  ln -s "$2" "$1"
  echo "linked   $1 -> $2"
}

# Settings first: if settings.json is invalid JSON, nothing else is touched.
bun "$repo/scripts/settings.ts" install "$config/settings.json" "$config/grill/hook.sh"
link "$config/grill" "$repo/grill"
link "$config/skills/grill" "$repo/skills/grill"
link "$config/skills/grill-docs" "$repo/skills/grill-docs"
link "$bin/grill" "$repo/grill/tui.ts"

warned=
if [ ! -f "$config/skills/grilling/SKILL.md" ] && [ ! -f "$HOME/.agents/skills/grilling/SKILL.md" ]; then
  echo
  echo "warning: the grilling skill, which /grill and /grill-docs build on, is not installed. Install it with:"
  echo "  npx skills add mattpocock/skills --skill grilling -g -a claude-code -y"
  warned=1
fi
if [ ! -f "$config/skills/domain-modeling/SKILL.md" ] && [ ! -f "$HOME/.agents/skills/domain-modeling/SKILL.md" ]; then
  echo
  echo "warning: the domain-modeling skill is not installed. Only /grill-docs needs it. Install it with:"
  echo "  npx skills add mattpocock/skills --skill domain-modeling -g -a claude-code -y"
  warned=1
fi
# The plugin brings its own Stop hook: with both, two hooks would answer every round. Claude Code
# lists installed plugins in installed_plugins.json, and a disabled one as false in settings.json.
plugin=grill@grill-me-tui
if grep -qF "\"$plugin\"" "$config/plugins/installed_plugins.json" 2>/dev/null &&
  ! grep -q "\"$plugin\"[[:space:]]*:[[:space:]]*false" "$config/settings.json"; then
  echo
  echo "warning: the grill plugin is installed too, so every round would run two Stop hooks. Use one or"
  echo "the other: remove the plugin with 'claude plugin uninstall $plugin', or run ./uninstall.sh."
  warned=1
fi
case ":$PATH:" in
  *":$bin:"*) ;;
  *)
    echo
    echo "warning: $bin is not on your PATH, so the 'grill' command won't be found. Add this line"
    echo "to your shell profile (~/.zshrc, ~/.bashrc, ...) and open a new terminal:"
    echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
    warned=1
    ;;
esac

echo
echo "grill is installed${warned:+ (see the warnings above)}. Next steps:"
echo "  1. Restart Claude Code, or start a new session, so it loads the hook and the skills."
echo "  2. Type /grill (or /grill-docs, to also write docs) followed by the plan or design to grill."
