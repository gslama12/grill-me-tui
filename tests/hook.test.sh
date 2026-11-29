#!/bin/sh
# Tests for the Stop hook (grill/hook.sh -> grill/hook.ts): feeds it fake Stop input and checks
# what it prints. Run from anywhere with `sh tests/hook.test.sh`. Needs bun; opens no terminal
# split (the terminal variables are removed, so the hook falls back to the markdown format).

repo=$(cd -P "$(dirname "$0")/.." && pwd)
hook=$repo/grill/hook.sh
# In /tmp: a socket's path must stay under about 100 characters.
tmp=$(mktemp -d /tmp/grill-hook-test.XXXXXX)
# The tests' own socket directory, so a running grill is neither used nor disturbed.
export GRILL_SOCKET_DIR="$tmp/sock"
pass=0
fail=0
ids=
listener=

cleanup() {
  [ -n "$listener" ] && kill "$listener" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT INT TERM

# A hook run like Claude Code's, but with no terminal to open a split in.
no_terminal() {
  env -u HERDR_ENV -u HERDR_PANE_ID -u TMUX -u TMUX_PANE -u ZELLIJ -u WEZTERM_PANE -u KITTY_WINDOW_ID \
    -u ITERM_SESSION_ID TERM_PROGRAM=none "$@"
}

# check <name> <expected stdout> <actual stdout> <exit code>
check() {
  if [ "$3" = "$2" ] && [ "$4" = 0 ]; then
    pass=$((pass + 1))
    echo "ok   $1"
  else
    fail=$((fail + 1))
    echo "FAIL $1"
    echo "     expected (exit 0): $2"
    echo "     got (exit $4): $3"
  fi
}

# json_string <text>: <text> as a JSON string literal.
json_string() {
  printf '%s' "$1" | bun -e 'process.stdout.write(JSON.stringify(await Bun.stdin.text()))'
}

# input <session> <transcript> <message>: the Stop hook's stdin.
input() {
  printf '{"session_id":"%s","transcript_path":"%s","last_assistant_message":%s}' "$1" "$2" "$(json_string "$3")"
}

# A unique session id per case, so no running TUI is reused.
new_id() {
  id=grilltest-$$-$1
  ids="$ids $id"
}

block() {
  printf '{"decision":"block","reason":%s}' "$(json_string "$1")"
}

# Transcripts.
printf '%s\n' '{"type":"user","message":{"role":"user","content":"plan the cache"}}' >"$tmp/plain.jsonl"
printf '%s\n' '{"type":"user","message":{"role":"user","content":"<command-message>grill</command-message>\n<command-name>/grill</command-name>\n<command-args>the cache</command-args>"}}' >"$tmp/command.jsonl"
{
  printf '%s\n' '{"type":"user","message":{"role":"user","content":"plan the cache, then /grill"}}'
  printf '%s\n' '{"type":"attachment","attachment":{"type":"skill_mention","skillName":"grill"}}'
} >"$tmp/mention.jsonl"
printf '%s\n' '{"type":"attachment","attachment":{"type":"skill_mention","skillName":"grilling"}}' >"$tmp/other-mention.jsonl"
# The same two forms when installed as a plugin, and lookalikes that must not count.
printf '%s\n' '{"type":"user","message":{"role":"user","content":"<command-message>grill:grill</command-message>\n<command-name>/grill:grill</command-name>\n<command-args>the cache</command-args>"}}' >"$tmp/plugin-command.jsonl"
printf '%s\n' '{"type":"attachment","attachment":{"type":"skill_mention","skillName":"grill:grill"}}' >"$tmp/plugin-mention.jsonl"
for name in grill-me grill:grill-me other:grill grill-with-docs grill-docsx grill:grill-docsx; do
  printf '{"type":"user","message":{"role":"user","content":"<command-name>/%s</command-name>"}}\n' "$name"
  printf '{"type":"attachment","attachment":{"type":"skill_mention","skillName":"%s"}}\n' "$name"
done >"$tmp/lookalikes.jsonl"

printf '%s\n' '{"type":"user","message":{"role":"user","content":"<command-message>grill-docs</command-message>\n<command-name>/grill-docs</command-name>\n<command-args>the cache</command-args>"}}' >"$tmp/docs-command.jsonl"
printf '%s\n' '{"type":"attachment","attachment":{"type":"skill_mention","skillName":"grill:grill-docs"}}' >"$tmp/docs-mention.jsonl"

round='```grill
{"round":1,"questions":[{"title":"Storage","body":"Where do sessions live?","recommendation":"SQLite","alternatives":["Redis"]}]}
```'
message="Round 1.

$round"

not_typed="The user didn't type /grill or /grill-docs in this session, so the grill TUI stays closed. Ask this round again in the grilling skill's markdown format, and don't write grill blocks in this session."
no_tui="No grill TUI could open (it opens in a split in herdr, tmux, Zellij, WezTerm, kitty or iTerm2, and no \`grill\` is running in another terminal). Ask this round again in the grilling skill's markdown format, and keep that format for the rest of the session."
no_bun="Bun is not installed, so the grill TUI can't open. Ask this round again in the grilling skill's markdown format, and keep that format for the rest of the session."

new_id plain
out=$(input "$id" "$tmp/command.jsonl" "All done, no questions." | no_terminal "$hook"); code=$?
check "no grill block: exits 0, no output" "" "$out" $code

new_id invalid
out=$(input "$id" "$tmp/command.jsonl" 'x
```grill
{"questions": [oops]}
```' | no_terminal "$hook"); code=$?
# The parser's own message varies with the bun version: only the text around it is checked.
case $out in
  '{"decision":"block","reason":"The grill block is not valid JSON ('?*'). Write the round again."}') got=ok ;;
  *) got=$out ;;
esac
check "invalid JSON in grill block" ok "$got" $code

new_id empty
out=$(input "$id" "$tmp/command.jsonl" 'x
```grill
{"round":1,"questions":[]}
```' | no_terminal "$hook"); code=$?
check "empty questions" "$(block 'The grill block needs a non-empty "questions" array. Write the round again.')" "$out" $code

new_id missing
out=$(input "$id" "$tmp/command.jsonl" 'x
```grill
{"round":1}
```' | no_terminal "$hook"); code=$?
check "no questions key" "$(block 'The grill block needs a non-empty "questions" array. Write the round again.')" "$out" $code

new_id nogrill
out=$(input "$id" "$tmp/plain.jsonl" "$message" | no_terminal "$hook"); code=$?
check "no /grill in transcript" "$(block "$not_typed")" "$out" $code

new_id othermention
out=$(input "$id" "$tmp/other-mention.jsonl" "$message" | no_terminal "$hook"); code=$?
check "skill_mention of another skill is not /grill" "$(block "$not_typed")" "$out" $code

new_id notranscript
out=$(input "$id" "$tmp/does-not-exist.jsonl" "$message" | no_terminal "$hook"); code=$?
check "missing transcript counts as no /grill" "$(block "$not_typed")" "$out" $code

new_id command
out=$(input "$id" "$tmp/command.jsonl" "$message" | no_terminal "$hook"); code=$?
check "/grill command tag, no terminal: markdown fallback" "$(block "$no_tui")" "$out" $code

new_id mention
out=$(input "$id" "$tmp/mention.jsonl" "$message" | no_terminal "$hook"); code=$?
check "/grill skill_mention, no terminal: markdown fallback" "$(block "$no_tui")" "$out" $code

new_id plugincommand
out=$(input "$id" "$tmp/plugin-command.jsonl" "$message" | no_terminal "$hook"); code=$?
check "/grill:grill command tag (plugin), no terminal: markdown fallback" "$(block "$no_tui")" "$out" $code

new_id pluginmention
out=$(input "$id" "$tmp/plugin-mention.jsonl" "$message" | no_terminal "$hook"); code=$?
check "grill:grill skill_mention (plugin), no terminal: markdown fallback" "$(block "$no_tui")" "$out" $code

new_id docscommand
out=$(input "$id" "$tmp/docs-command.jsonl" "$message" | no_terminal "$hook"); code=$?
check "/grill-docs command tag, no terminal: markdown fallback" "$(block "$no_tui")" "$out" $code

new_id docsmention
out=$(input "$id" "$tmp/docs-mention.jsonl" "$message" | no_terminal "$hook"); code=$?
check "grill:grill-docs skill_mention (plugin), no terminal: markdown fallback" "$(block "$no_tui")" "$out" $code

new_id lookalikes
out=$(input "$id" "$tmp/lookalikes.jsonl" "$message" | no_terminal "$hook"); code=$?
check "/grill-me, /other:grill, /grill-with-docs, /grill-docsx and the like are not counted" "$(block "$not_typed")" "$out" $code

out=$(input "" "$tmp/command.jsonl" "$message" | no_terminal "$hook"); code=$?
check "no session id: exits 0, no output" "" "$out" $code

# Rounds that would crash the TUI: each is refused with what is wrong.
# bad_round <name> <grill block JSON> <expected reason>
bad_round() {
  new_id "bad$((pass + fail))"
  out=$(input "$id" "$tmp/command.jsonl" "x
\`\`\`grill
$2
\`\`\`" | no_terminal "$hook"); code=$?
  check "invalid round: $1" "$(block "$3 Write the round again.")" "$out" $code
}
bad_round "null" 'null' 'The grill block must be a JSON object with a "questions" array.'
bad_round "array" '[1]' 'The grill block must be a JSON object with a "questions" array.'
bad_round "questions is a string" '{"questions":"abc"}' 'The grill block needs a non-empty "questions" array.'
bad_round "question is a number" '{"questions":[1,2]}' 'Question 1 in the grill block must be an object.'
bad_round "empty question" '{"questions":[{}]}' 'Question 1 in the grill block needs "title" as a non-empty string.'
bad_round "blank title" '{"questions":[{"title":" ","body":"b","recommendation":"r"}]}' 'Question 1 in the grill block needs "title" as a non-empty string.'
bad_round "numeric body" '{"questions":[{"title":"t","body":5,"recommendation":"r"}]}' 'Question 1 in the grill block needs "body" as a non-empty string.'
bad_round "no recommendation in question 2" '{"questions":[{"title":"t","body":"b","recommendation":"r"},{"title":"t","body":"b"}]}' 'Question 2 in the grill block needs "recommendation" as a non-empty string.'
bad_round "numeric reason" '{"questions":[{"title":"t","body":"b","recommendation":"r","reason":1}]}' 'Question 1 in the grill block has a "reason" that is not a string.'
bad_round "alternatives is a number" '{"questions":[{"title":"t","body":"b","recommendation":"r","alternatives":5}]}' 'Question 1 in the grill block has "alternatives" that is not an array of strings.'
bad_round "alternatives is a string" '{"questions":[{"title":"t","body":"b","recommendation":"r","alternatives":"XY"}]}' 'Question 1 in the grill block has "alternatives" that is not an array of strings.'
bad_round "alternative is a number" '{"questions":[{"title":"t","body":"b","recommendation":"r","alternatives":["a",2]}]}' 'Question 1 in the grill block has "alternatives" that is not an array of strings.'

out=$(printf '' | no_terminal "$hook"); code=$?
check "empty stdin: exits 0, no output" "" "$out" $code
out=$(printf 'not json' | no_terminal "$hook"); code=$?
check "non-JSON stdin: exits 0, no output" "" "$out" $code

# Fake TUIs, on a copy of grill/ whose sockets live in a private directory, never /tmp/claude-grill.
cp -R "$repo/grill" "$tmp/grill"
sed -i.bak "s|^export const SOCKET_DIR = .*|export const SOCKET_DIR = \"$tmp/sock\";|" "$tmp/grill/shared.ts"
mkdir -p "$tmp/sock"
private_hook=$tmp/grill/hook.sh
# fake.ts <socket> <busy|echo|garbage|stale>: busy refuses like a busy TUI; echo answers with the
# type of the message it got; garbage answers a line that isn't JSON; stale exits leaving its socket.
cat >"$tmp/fake.ts" <<'FAKE'
import { createServer } from "node:net";
const [path, mode] = process.argv.slice(2);
createServer((socket) => {
  socket.on("error", () => {});
  if (mode === "busy") return socket.resume().end('{"type":"busy"}\n');
  socket.setEncoding("utf8");
  let buffer = "";
  socket.on("data", (chunk) => {
    buffer += chunk;
    if (!buffer.includes("\n")) return;
    const type = JSON.parse(buffer.slice(0, buffer.indexOf("\n"))).type;
    socket.end(mode === "garbage" ? "{garbage\n" : JSON.stringify({ type: "answers", text: `got ${type}` }) + "\n");
  });
}).listen(path, () => mode === "stale" && process.exit(0));
FAKE
# fake <name> <mode>: starts fake.ts on $tmp/sock/<name>.sock and waits for its socket.
fake() {
  bun "$tmp/fake.ts" "$tmp/sock/$1.sock" "$2" &
  fake_pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -S "$tmp/sock/$1.sock" ] && return; sleep 0.1; done
}
stop_fake() { kill "$fake_pid" 2>/dev/null; wait "$fake_pid" 2>/dev/null; rm -f "$tmp/sock/"*.sock; }

fake any busy
out=$(input busytest "$tmp/command.jsonl" "$message" | no_terminal "$private_hook"); code=$?
check "busy manual grill, no terminal: says it is busy" "$(block "The \`grill\` running in another terminal is busy with another session's round, and no grill TUI could open in a split here (it opens in herdr, tmux, Zellij, WezTerm, kitty or iTerm2). Ask this round in the grilling skill's markdown format.")" "$out" $code
[ -S "$tmp/sock/any.sock" ]; check "busy manual grill keeps its socket" "" "" $?
stop_fake

fake busytest busy
out=$(input busytest "$tmp/command.jsonl" "$message" | no_terminal "$private_hook"); code=$?
check "busy session TUI: says it is busy" "$(block "This session's grill TUI is busy with another round (two Stop hooks may be installed), so it can't take this one. Ask this round in the grilling skill's markdown format.")" "$out" $code
[ -S "$tmp/sock/busytest.sock" ]; check "busy session TUI keeps its socket" "" "" $?
stop_fake

fake busytest echo
out=$(input busytest "$tmp/command.jsonl" 'x
```grill
{"type":"close","questions":[{"title":"t","body":"b","recommendation":"r"}]}
```' | no_terminal "$private_hook"); code=$?
check "a \"type\" key in the block doesn't change the message type" "$(block "got round")" "$out" $code
stop_fake

fake busytest garbage
out=$(input busytest "$tmp/command.jsonl" "$message" | no_terminal "$private_hook"); code=$?
check "reply that isn't JSON: exits 0, no output" "" "$out" $code
stop_fake

fake any stale
out=$(input staletest "$tmp/command.jsonl" "$message" | no_terminal "$private_hook"); code=$?
check "socket nobody listens on: markdown fallback" "$(block "$no_tui")" "$out" $code
[ ! -e "$tmp/sock/any.sock" ]; check "socket nobody listens on is removed" "" "" $?
stop_fake

# Without bun: a PATH without it and a HOME without ~/.bun.
if [ -x /opt/homebrew/bin/bun ] || [ -x /usr/local/bin/bun ]; then
  echo "skip bun missing: bun is installed in /opt/homebrew/bin or /usr/local/bin, which hook.sh always checks"
else
  mkdir -p "$tmp/home"
  new_id nobun
  in=$(input "$id" "$tmp/command.jsonl" "$message")
  out=$(printf '%s' "$in" | no_terminal env -u BUN_INSTALL HOME="$tmp/home" PATH=/usr/bin:/bin /bin/sh "$hook"); code=$?
  check "bun missing, grill block: markdown fallback" "$(block "$no_bun")" "$out" $code
  in=$(input "$id" "$tmp/command.jsonl" "All done.")
  out=$(printf '%s' "$in" | no_terminal env -u BUN_INSTALL HOME="$tmp/home" PATH=/usr/bin:/bin /bin/sh "$hook"); code=$?
  check "bun missing, no grill block: exits 0, no output" "" "$out" $code
fi

# The socket directory.
mode() { ls -ld "$1" | cut -c1-10; }

new_id dirmode
rm -rf "$GRILL_SOCKET_DIR"
out=$(input "$id" "$tmp/command.jsonl" "$message" | no_terminal "$hook"); code=$?
check "socket dir is created private" "drwx------" "$(mode "$GRILL_SOCKET_DIR")" $code

# A fake grill that answers every round, as another user's could in a directory they control.
mkdir -m 700 "$tmp/fake"
bun -e 'require("node:net").createServer((s) => s.on("data", () => s.end(`{"type":"answers","text":"INJECTED"}\n`))
  .on("error", () => {})).listen(process.argv[1])' "$tmp/fake/any.sock" &
listener=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -S "$tmp/fake/any.sock" ] && break; sleep 0.1; done

# refused <dir> <why>: what the hook prints for a round when <dir> is unsafe.
refused() {
  block "The grill TUI's socket directory is not safe to use: $1 $2. Tell the user this. Then ask this round again in the grilling skill's markdown format, and keep that format for the rest of the session."
}
# unsafe <name> <dir> <why>: the hook and the TUI both refuse <dir>.
unsafe() {
  new_id "$1"
  out=$(input "$id" "$tmp/command.jsonl" "$message" | GRILL_SOCKET_DIR=$2 no_terminal "$hook"); code=$?
  check "$1: hook falls back to markdown" "$(refused "$2" "$3")" "$out" $code
  out=$(input "$id" "$tmp/command.jsonl" "All done." | GRILL_SOCKET_DIR=$2 no_terminal "$hook"); code=$?
  check "$1: no grill block, exits 0, no output" "" "$out" $code
  out=$(GRILL_SOCKET_DIR=$2 bun "$repo/grill/tui.ts" --session "$id" </dev/null 2>&1); code=$?
  check "$1: TUI exits 1 with a message" "1 grill: $2 $3" "$code $out" 0
}

new_id fake
out=$(input "$id" "$tmp/command.jsonl" "$message" | GRILL_SOCKET_DIR=$tmp/fake no_terminal "$hook"); code=$?
check "private dir: the grill listening there is used" "$(block INJECTED)" "$out" $code

ln -s "$tmp/fake" "$tmp/link"
unsafe symlink "$tmp/link" "is not a directory (symlinks are refused)"
chmod 755 "$tmp/fake"
unsafe openmode "$tmp/fake" "is open to other users, run: chmod 700 $tmp/fake"
: >"$tmp/file"
unsafe notdir "$tmp/file" "is not a directory (symlinks are refused)"
if [ "$(id -u)" != 0 ]; then
  unsafe otherowner /usr "belongs to another user"
fi

for id in $ids; do
  [ -e "$GRILL_SOCKET_DIR/$id.sock" ] && { fail=$((fail + 1)); echo "FAIL socket left behind: $id.sock"; }
done

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
