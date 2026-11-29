#!/usr/bin/env bun
// The grill TUI: shows a round one question at a time and sends the answers back to the Stop
// hook. Opened by the hook with --session for one Claude session, it closes when grilling ends.
// Started by hand as `grill`, it serves every session and keeps running.
import { connect, createServer, type Socket } from "node:net";
import { statSync, unlinkSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { ensureSocketDir, socketPath, type Round } from "./shared.ts";

const arg = (name: string) => {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 ? process.argv[i + 1] : undefined;
};
const session = arg("session");
const manual = !session;
const path = socketPath(session ?? "any");

type Item = {
  title: string;
  body: string;
  options: string[];
  reason?: string;
  prefill: string;
  kind: "question" | "extra";
};

let mode: "waiting" | "question" | "summary" = "waiting";
let items: Item[] = [];
let answers: string[] = [];
// Whether the user has edited an answer; until then, typing replaces its prefill.
let touched: boolean[] = [];
let index = 0;
let roundNo = 0;
let client: Socket | null = null;
let frame = 0;

const letter = (i: number) => String.fromCharCode(65 + i);
const bold = (s: string) => `\x1b[1m${s}\x1b[22m`;
const yellow = (s: string) => `\x1b[33m${s}\x1b[39m`;
// Colors of Claude Code's dark theme: its orange, and greys from light to dark.
const orange = (s: string) => `\x1b[38;2;215;119;87m${s}\x1b[39m`;
const light = (s: string) => `\x1b[38;5;248m${s}\x1b[39m`;
const darker = (s: string) => `\x1b[38;5;242m${s}\x1b[39m`;
const darkest = (s: string) => `\x1b[38;5;238m${s}\x1b[39m`;

// What an answer means: one option letter picks that option, anything else is the user's words.
function resolve(item: Item, raw: string): string | null {
  const text = raw.trim();
  if (!text) return null;
  const i = /^[a-z]$/i.test(text) ? text.toUpperCase().charCodeAt(0) - 65 : -1;
  if (i >= 0 && i < item.options.length) {
    return `${letter(i)}: ${item.options[i]}${i === 0 ? " (recommended)" : ""}`;
  }
  return `"${text}"`;
}

// The hook checks the round, but strings are forced anyway so no input can crash the TUI.
const str = (x: unknown) => String(x ?? "");

function startRound(round: Round) {
  roundNo = typeof round.round === "number" ? round.round : roundNo + 1;
  const questions = Array.isArray(round.questions) ? round.questions.filter((q) => q && typeof q === "object") : [];
  items = questions.map((q) => ({
    title: str(q.title),
    body: str(q.body),
    options: [str(q.recommendation), ...(Array.isArray(q.alternatives) ? q.alternatives.map(str) : [])],
    reason: q.reason == null ? undefined : str(q.reason),
    prefill: "A",
    kind: "question" as const,
  }));
  items.push({
    title: "Anything else?",
    body: "Anything else for this round that I haven't asked about?",
    options: [],
    prefill: "",
    kind: "extra",
  });
  answers = items.map((item) => item.prefill);
  touched = items.map(() => false);
  index = 0;
  mode = "question";
  render();
}

// The "Anything else?" note: empty (or "no") means nothing.
const extraNote = (answer: string | null) => (!answer || /^"no"$/i.test(answer) ? null : answer);

function answerText(): string {
  const lines = items.map((item, i) => {
    const answer = resolve(item, answers[i]);
    if (item.kind === "extra") return `Anything else: ${extraNote(answer) ?? "nothing"}`;
    return `Q${i + 1} ${item.title}: ${answer ?? "unanswered"}`;
  });
  return [
    `Grill answers for round ${roundNo} (A is your recommendation; quoted text is the user's own words):`,
    ...lines,
  ].join("\n");
}

function submit() {
  client?.end(JSON.stringify({ type: "answers", text: answerText() }) + "\n");
  client = null;
  mode = "waiting";
  render();
}

// Esc: the user wants to talk in chat, so Claude's turn ends and the TUI steps aside.
function toChat() {
  client?.end(JSON.stringify({ type: "chat" }) + "\n");
  client = null;
  if (!manual) return quit();
  roundNo = 0;
  mode = "waiting";
  render();
}

const PAD = "  ";
const width = () => Math.max(20, Math.min((process.stdout.columns || 80) - 4, 100));

// Word-wraps text to the content width, keeping its own line breaks.
function wrap(text: string, max = width()): string[] {
  const lines: string[] = [];
  for (const paragraph of text.split("\n")) {
    let line = "";
    for (const word of paragraph.split(/\s+/).filter(Boolean)) {
      if (line && line.length + 1 + word.length > max) {
        lines.push(line);
        line = word;
      } else line = line ? `${line} ${word}` : word;
    }
    lines.push(line);
  }
  return lines;
}

// A shaded bar across the pane with the text centered and, during a round, a progress bar.
function header(text: string, progress?: number): string[] {
  const columns = process.stdout.columns || 80;
  const center = (length: number) => " ".repeat(Math.max(0, Math.floor((columns - length) / 2)));
  const row = (s: string, length = s.length) =>
    `\x1b[48;5;236m${s}${" ".repeat(Math.max(0, columns - length))}\x1b[49m`;
  const rows = ["", row(""), row(center(text.length) + text)];
  if (progress !== undefined) {
    const size = Math.min(40, columns - 4);
    const done = Math.round(progress * size);
    const bar = `\x1b[38;2;215;119;87m${"━".repeat(done)}\x1b[38;5;240m${"━".repeat(size - done)}\x1b[39m`;
    rows.push(row(center(size) + bar, center(size).length + size));
  }
  return [...rows, row(""), ""];
}

const separator = () => PAD + darkest("─".repeat(width()));
const SAVE = "\x1b7";
const RESTORE = "\x1b8";

// The pane's height. Everything drawn must fit in it, or the terminal scrolls the header away.
const rows = () => Math.max(8, process.stdout.rows || 24);

// The header, made smaller when the pane is short: without the blank rows, or only the text row.
function fitHeader(text: string, room: number, progress?: number): string[] {
  const full = header(text, progress);
  if (full.length <= room) return full;
  const bar = full.slice(1, -1).filter((row, i, all) => i !== 0 && i !== all.length - 1);
  return bar.length <= room ? bar : bar.slice(0, 1);
}

// Cuts lines to at most `max`, ending the last kept one with "…".
function cut(lines: string[], max: number): string[] {
  if (lines.length <= max) return lines;
  if (max <= 0) return [];
  return [...lines.slice(0, max - 1), `${lines[max - 1]} …`];
}

function render() {
  const write = (s: string) => process.stdout.write("\x1b[2J\x1b[H" + s);
  const height = rows();

  if (mode === "waiting") {
    const spinner = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"[frame % 10];
    const what = roundNo ? `Claude is preparing round ${roundNo + 1}…` : "Waiting for a grilling session…";
    const out = [...fitHeader("grill", height - 1), `${PAD}${orange(spinner)} ${light(what)}`];
    return write("\x1b[?25l" + out.join("\n"));
  }

  if (mode === "summary") {
    const footer = [separator(), PAD + darker("⏎ send to Claude · ← back · esc talk in chat")];
    // An answer as plain text, and the color of one that isn't an answer.
    const shown = (item: Item, i: number): [string, (s: string) => string] => {
      const answer = resolve(item, answers[i]);
      const plain = (s: string) => s;
      if (item.kind === "extra") {
        const note = extraNote(answer);
        return note ? [note, plain] : ["nothing", darker];
      }
      return answer ? [answer, plain] : ["unanswered", yellow];
    };
    const top = fitHeader(`grill · round ${roundNo} · summary`, height - footer.length - items.length, 1);
    const room = height - top.length - footer.length;
    // Each answer in full under its title when there's room, else one row each, else cut.
    let body = items.flatMap((item, i) => {
      const [text, paint] = shown(item, i);
      return [PAD + bold(item.title), ...wrap(text, width() - 2).map((line) => `${PAD}  ${paint(line)}`), ""];
    });
    if (body.length > room) {
      body = items.map((item, i) => {
        const [text, paint] = shown(item, i);
        const [first, ...rest] = wrap(text, Math.max(1, width() - item.title.length - 4));
        return `${PAD}${bold(item.title)}: ${paint(first)}${rest.length ? " …" : ""}`;
      });
      body = cut(body, room);
    }
    return write("\x1b[?25l" + [...top, ...body, ...footer].join("\n"));
  }

  const item = items[index];
  const chosen = answers[index].trim().toUpperCase();
  // Input line plus the separators and key help around it.
  const bottomRows = 4;
  const title = [PAD + bold(orange(item.title)), ""];
  const body = wrap(item.body).map((line) => PAD + line);
  const options: string[] = [];
  item.options.forEach((option, i) => {
    // The option the input picks is marked and drawn in orange, all of its lines.
    const picked = chosen === letter(i);
    const paint = (s: string) => (picked ? bold(orange(s)) : s);
    const [first, ...rest] = wrap(option, width() - 7);
    options.push(PAD + paint(`${picked ? "›" : " "} ${letter(i)}  ${first}`));
    for (const line of rest) options.push(PAD + paint(`     ${line}`));
  });
  const reason = item.reason ? [...wrap(`Suggestion: ${item.reason}`).map((line) => PAD + light(line)), ""] : [];
  const gap = (lines: string[]) => (lines.length ? [...lines, ""] : []);

  // What must stay: title, at least one body line, the options. The header shrinks first, then the
  // suggestion goes, then the body is cut.
  const minimum = title.length + 2 + gap(options).length + bottomRows;
  const top = fitHeader(
    `grill · round ${roundNo} · ${index + 1}/${items.length}`,
    height - minimum,
    (index + 1) / items.length,
  );
  let room = height - top.length - bottomRows - title.length - gap(options).length;
  const keepReason = reason.length + body.length + 1 <= room;
  if (keepReason) room -= reason.length;
  const out = [...top, ...title, ...gap(cut(body, room - 1)), ...gap(options), ...(keepReason ? reason : [])];
  out.push(separator());
  // The cursor is parked at the end of the input line while the help is drawn below it.
  const help = [separator(), PAD + darker("⏎ confirm · ← → previous/next · esc talk in chat")];
  write(out.join("\n") + `\n${PAD}› ${answers[index]}${SAVE}\n${help.join("\n")}${RESTORE}\x1b[?25h`);
}

function onKey(key: string) {
  if (key === "\x03") return mode === "waiting" ? quit() : toChat();
  if (key === "\x1b") return mode === "waiting" ? (manual ? undefined : quit()) : toChat();
  if (mode === "waiting") return;
  if (key === "\x1b[D" || key === "\x1bOD") {
    if (mode === "summary") mode = "question";
    else if (index > 0) index--;
  } else if (key === "\x1b[C" || key === "\x1bOC" || key === "\r") {
    if (mode === "summary") return key === "\r" ? submit() : undefined;
    if (index < items.length - 1) index++;
    else mode = "summary";
  } else if (mode === "question" && !key.startsWith("\x1b")) {
    // Typed or pasted text, a character at a time: pasted line breaks become spaces.
    for (const char of key.replace(/\r\n/g, " ")) {
      const erase = char === "\x7f" || char === "\b";
      const newline = char === "\r" || char === "\n";
      if (!erase && !newline && char < " ") continue;
      if (!touched[index]) {
        if (newline) continue;
        answers[index] = "";
        touched[index] = true;
      }
      // Backspace removes a whole code point, so an emoji doesn't leave half of itself behind.
      if (erase) answers[index] = Array.from(answers[index]).slice(0, -1).join("");
      else answers[index] += newline ? " " : char;
    }
  }
  render();
}

// The inode of the socket this TUI listens on, so it never removes one a newer TUI made.
let inode: number | undefined;

function quit(code = 0, note?: string): never {
  process.stdout.write("\x1b[?25h\x1b[2J\x1b[H");
  if (note) console.error(note);
  try {
    process.stdin.setRawMode(false);
  } catch {}
  try {
    if (inode !== undefined && statSync(path).ino === inode) unlinkSync(path);
  } catch {}
  // The launcher's command to focus Claude's pane again, a JSON argv.
  try {
    const [cmd, ...args] = JSON.parse(arg("return-focus") ?? "[]");
    if (cmd) spawnSync(cmd, args, { stdio: "ignore" });
  } catch {}
  process.exit(code);
}

// A bug must not leave the terminal hidden-cursor and raw, the socket behind, or Claude's pane unfocused.
process.on("uncaughtException", (error) => quit(1, `grill: ${error?.stack ?? error}`));

try {
  ensureSocketDir();
} catch (error) {
  console.error(`grill: ${(error as Error).message}`);
  process.exit(1);
}
// Another TUI answering on this path keeps it: this one exits. A socket nobody answers on is left over.
const taken = await new Promise<boolean>((resolve) => {
  const probe = connect(path);
  probe.once("connect", () => {
    probe.destroy();
    resolve(true);
  });
  probe.once("error", () => resolve(false));
});
if (taken) {
  console.error(`A grill TUI is already listening on ${path}.`);
  process.exit(1);
}
try {
  unlinkSync(path);
} catch {}

createServer((socket) => {
  socket.on("error", () => {});
  if (client) {
    // Busy with another session's round: say so, and read what the hook sends until it hangs up.
    socket.resume();
    return socket.end(JSON.stringify({ type: "busy" }) + "\n");
  }
  client = socket;
  let buffer = "";
  socket.setEncoding("utf8");
  socket.on("data", (chunk) => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, end);
      buffer = buffer.slice(end + 1);
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        continue; // not a message: ignored
      }
      if (!message || typeof message !== "object") continue;
      if (message.type === "round") startRound(message);
      if (message.type === "close") {
        if (!manual) quit();
        // A manual TUI stays open for the next session, and stops saying a round is coming.
        roundNo = 0;
        render();
      }
    }
  });
  socket.on("close", () => {
    if (client !== socket) return;
    client = null;
    // The hook went away mid-round: Claude was interrupted or the hook timed out.
    if (mode !== "waiting") {
      if (!manual) quit();
      mode = "waiting";
      render();
    }
  });
}).listen(path, () => {
  inode = statSync(path).ino;
});

process.stdin.setRawMode(true);
process.stdin.setEncoding("utf8");
process.stdin.on("data", onKey);
process.stdout.on("resize", render);
setInterval(() => {
  frame++;
  if (mode === "waiting") render();
}, 100);
render();
