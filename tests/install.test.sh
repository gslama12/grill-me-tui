#!/bin/sh
# Tests for install.sh and uninstall.sh, on a copy of this repo with a throwaway HOME and
# CLAUDE_CONFIG_DIR. Run with `sh tests/install.test.sh`; SH=dash (bash, zsh) picks the shell
# the scripts run in. Needs bun.

repo=$(cd -P "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/grill-install-test.XXXXXX")
tmp=$(cd -P "$tmp" && pwd)
trap 'rm -rf "$tmp"' EXIT INT TERM
SH=${SH:-sh}
pass=0
fail=0

# check <name> <command...>: passes if the command succeeds.
check() {
  name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}

clone() {
  mkdir -p "$1"
  cp -R "$repo/install.sh" "$repo/uninstall.sh" "$repo/scripts" "$repo/grill" "$repo/skills" "$1"
}

# new <name>: a fresh HOME and config dir.
new() {
  home=$tmp/$1/home
  cfg=$tmp/$1/cfg
  mkdir -p "$home" "$cfg"
}

# run <script> [args]: runs it with that HOME and config dir; output in $out, exit code in $code.
run() {
  out=$(HOME=$home CLAUDE_CONFIG_DIR=$cfg "$SH" "$@" 2>&1)
  code=$?
}

points_to() { [ "$(readlink "$1")" = "$2" ]; }
says() { case $out in *"$1"*) ;; *) return 1 ;; esac; }
no_links() { [ -z "$(find "$home" "$cfg" -type l)" ]; }

clone "$tmp/a"
clone "$tmp/b"

# Install, again, uninstall.
new basic
run "$tmp/a/install.sh"
check "install" [ "$code" = 0 ]
check "install links the clone" points_to "$cfg/grill" "$tmp/a/grill"
run "$tmp/a/install.sh"
check "install again, no backups" [ ! -e "$cfg/grill-backups" ]
run "$tmp/a/uninstall.sh"
check "uninstall" [ "$code" = 0 ]
check "uninstall removes the links" no_links

# The clone where a link goes.
for at in grill skills/grill skills/grill-docs/sub; do
  new "inside-$(echo "$at" | tr / -)"
  clone "$cfg/$at"
  run "$cfg/$at/install.sh"
  check "clone at <config>/$at: refused" [ "$code" = 1 ]
  check "clone at <config>/$at: says nothing changed" says "Nothing was changed"
  check "clone at <config>/$at: clone untouched" [ -f "$cfg/$at/grill/hook.sh" ]
  check "clone at <config>/$at: no settings" [ ! -e "$cfg/settings.json" ]
  check "clone at <config>/$at: no links" no_links
done

# uninstall when settings.json can't be changed.
for how in comment readonly nobun; do
  new "un-$how"
  run "$tmp/a/install.sh"
  case $how in
    comment) printf '// note\n' >>"$cfg/settings.json" ;;
    readonly) chmod 444 "$cfg/settings.json" ;;
  esac
  before=$(ls "$cfg"; cat "$cfg/settings.json")
  if [ "$how" = nobun ]; then
    out=$(HOME=$home CLAUDE_CONFIG_DIR=$cfg PATH=/usr/bin:/bin "$(command -v "$SH")" "$tmp/a/uninstall.sh" 2>&1)
    code=$?
  else
    run "$tmp/a/uninstall.sh"
  fi
  check "uninstall, $how: fails" [ "$code" != 0 ]
  check "uninstall, $how: says nothing changed" says "othing was changed"
  check "uninstall, $how: settings and backups unchanged" [ "$(ls "$cfg"; cat "$cfg/settings.json")" = "$before" ]
  check "uninstall, $how: links kept" points_to "$cfg/grill" "$tmp/a/grill"
done

# Links into another clone and dangling links are replaced without a backup.
new relink
run "$tmp/a/install.sh"
rm "$cfg/skills/grill" && ln -s "$tmp/gone/skills/grill" "$cfg/skills/grill"
run "$tmp/b/install.sh"
check "second clone: install" [ "$code" = 0 ]
check "second clone: links moved over" points_to "$cfg/grill" "$tmp/b/grill"
check "dangling link replaced" points_to "$cfg/skills/grill" "$tmp/b/skills/grill"
check "no backups for our own or dangling links" [ ! -e "$cfg/grill-backups" ]
check "nothing extra in skills/" [ "$(ls "$cfg/skills" | tr '\n' ' ')" = "grill grill-docs " ]

# The user's own files are moved out of skills/.
new own
mkdir -p "$cfg/grill" "$cfg/skills/grill" "$cfg/mine" "$home/.local/bin"
echo 1 >"$cfg/grill/f"
echo 2 >"$cfg/skills/grill/f"
echo 3 >"$cfg/mine/f"
echo 4 >"$home/.local/bin/grill"
ln -s ../mine "$cfg/skills/grill-docs"
run "$tmp/a/install.sh"
check "own files: install" [ "$code" = 0 ]
check "own files: nothing extra in skills/" [ "$(ls "$cfg/skills" | tr '\n' ' ')" = "grill grill-docs " ]
check "own files: all four backed up" [ "$(cat "$cfg"/grill-backups/grill.*/f "$cfg"/grill-backups/skills-grill.*/f \
  "$cfg"/grill-backups/skills-grill-docs.*/f "$cfg"/grill-backups/bin-grill.* | tr '\n' ' ')" = "1 2 3 4 " ]

# Run through symlinks, and with CDPATH set.
new symlink
ln -s "$tmp/a/install.sh" "$tmp/abs-install"
ln -s abs-install "$tmp/rel-install"
ln -s a/uninstall.sh "$tmp/rel-uninstall"
run "$tmp/rel-install"
check "install through symlinks" points_to "$cfg/grill" "$tmp/a/grill"
run "$tmp/rel-uninstall"
check "uninstall through a symlink" no_links

new cdpath
cd "$tmp" || exit 1
out=$(HOME=$home CLAUDE_CONFIG_DIR=$cfg CDPATH=.:$tmp "$SH" a/install.sh 2>&1)
check "install with CDPATH set" points_to "$cfg/grill" "$tmp/a/grill"
out=$(HOME=$home CLAUDE_CONFIG_DIR=$cfg CDPATH=.:$tmp "$SH" a/uninstall.sh 2>&1)
check "uninstall with CDPATH set" no_links
cd / || exit 1

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
