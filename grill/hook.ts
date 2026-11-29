#!/usr/bin/env bun
// Stop hook for /grill and /grill-docs. When Claude's last message ends a round with a grill block, it sends
// the round to the grill TUI (opening one in a terminal split if none is running, see launchers.ts),
// waits for the answers and hands them back to Claude so it can write the next round.
// Without a grill block it closes the session's TUI, if there is one, and lets Claude stop.
import { connect, type Socket } from "node:net";
import { existsSync, unlinkSync } from "node:fs";
import { launch } from "./launchers.ts";
import { ensureSocketDir, socketPath, type Round } from "./shared.ts";

const input = await Bun.stdin.json().catch(() => ({}));
const session = String(input.session_id ?? "").replace(/[^A-Za-z0-9-]/g, "");
const message = String(input.last_assistant_message ?? "");
const source = [...message.matchAll(/```grill[ \t]*\n([\s\S]*?)\n```/g)].at(-1)?.[1];

// Makes Claude continue, with `reason` as what it reads next.
function keepGoing(reason: string): never {
  console.log(JSON.stringify({ decision: "block", reason }));
  process.exit(0);
}

function tryConnect(path: string): Promise<Socket | null> {
  return new Promise((resolve) => {
    if (!existsSync(path)) return resolve(null);
    const socket = connect(path);
    const failed = (error: NodeJS.ErrnoException) => {
      // Nothing listens: left behind by a TUI that crashed. Any other error leaves the socket alone.
      if (error.code === "ECONNREFUSED" || error.code === "ENOENT") {
        try {
          unlinkSync(path);
        } catch {}
      }
      resolve(null);
    };
    socket.once("error", failed);
    socket.once("connect", () => {
      socket.off("error", failed).on("error", () => {});
      resolve(socket);
    });
  });
}

type Reply = { type: string; text?: string };

function readReply(socket: Socket): Promise<Reply | null> {
  return new Promise((resolve) => {
    let buffer = "";
    socket.on("data", (chunk) => {
      buffer += chunk;
      const end = buffer.indexOf("\n");
      if (end < 0) return;
      try {
        resolve(JSON.parse(buffer.slice(0, end)));
      } catch {
        resolve(null);
      }
    });
    socket.on("close", () => resolve(null));
    socket.on("error", () => resolve(null));
  });
}

async function waitForTui(path: string): Promise<Socket | null> {
  for (let i = 0; i < 50; i++) {
    const socket = await tryConnect(path);
    if (socket) return socket;
    await Bun.sleep(100);
  }
  return null;
}

if (!session) process.exit(0);

// Only a session the user started with /grill or /grill-docs gets the TUI. Claude Code records "/grill" at the
// start of a message as a command tag, and later in a message as a skill_mention attachment.
// Installed as a plugin, the skills are named "grill:grill" and "grill:grill-docs". Names match
// exactly, never /grill-me or /grill-with-docs.
async function typedGrill(): Promise<boolean> {
  const names = ["grill", "grill:grill", "grill-docs", "grill:grill-docs"];
  const transcript = await Bun.file(String(input.transcript_path ?? "")).text().catch(() => "");
  return transcript.split("\n").some((line) => {
    try {
      const entry = JSON.parse(line);
      if (entry.type === "attachment") return entry.attachment?.type === "skill_mention" && names.includes(entry.attachment.skillName);
      return entry.type === "user" && typeof entry.message?.content === "string" &&
        names.some((name) => entry.message.content.includes(`<command-name>/${name}</command-name>`));
    } catch {
      return false;
    }
  });
}

// Grilling is over: close the session's own TUI, or tell a manual `grill` (any.sock) that this
// session is done, so it stops waiting for a next round. Only for /grill and /grill-docs sessions, since every
// other session's Stop passes through here too.
if (!source) {
  try {
    ensureSocketDir();
  } catch {
    process.exit(0); // nothing in there can be trusted, so there is no TUI to close
  }
  const own = await tryConnect(socketPath(session));
  const socket = own ?? (existsSync(socketPath("any")) && (await typedGrill()) ? await tryConnect(socketPath("any")) : null);
  socket?.end(JSON.stringify({ type: "close" }) + "\n");
  process.exit(0);
}

const typed = await typedGrill();
if (!typed) {
  keepGoing(
    "The user didn't type /grill or /grill-docs in this session, so the grill TUI stays closed. Ask this round again " +
      "in the grilling skill's markdown format, and don't write grill blocks in this session.",
  );
}

let round: Round;
try {
  round = JSON.parse(source);
} catch (error) {
  keepGoing(`The grill block is not valid JSON (${(error as Error).message}). Write the round again.`);
}

// What is wrong with the round, if anything, so the TUI only ever gets the shape it draws.
function problem(round: any): string | null {
  if (!round || typeof round !== "object" || Array.isArray(round)) return 'The grill block must be a JSON object with a "questions" array.';
  if (!Array.isArray(round.questions) || !round.questions.length) return 'The grill block needs a non-empty "questions" array.';
  for (const [i, q] of round.questions.entries()) {
    const name = `Question ${i + 1}`;
    if (!q || typeof q !== "object" || Array.isArray(q)) return `${name} in the grill block must be an object.`;
    for (const field of ["title", "body", "recommendation"]) {
      if (typeof q[field] !== "string" || !q[field].trim()) return `${name} in the grill block needs "${field}" as a non-empty string.`;
    }
    if (q.reason !== undefined && typeof q.reason !== "string") return `${name} in the grill block has a "reason" that is not a string.`;
    if (q.alternatives !== undefined && !(Array.isArray(q.alternatives) && q.alternatives.every((a: unknown) => typeof a === "string"))) {
      return `${name} in the grill block has "alternatives" that is not an array of strings.`;
    }
  }
  return null;
}
const wrong = problem(round);
if (wrong) keepGoing(`${wrong} Write the round again.`);

// Sends the round to a TUI. undefined: there is none; {type: "busy"}: it is serving another round;
// null: it went away without answering.
async function ask(socket: Socket | null): Promise<Reply | null | undefined> {
  if (!socket) return undefined;
  socket.write(JSON.stringify({ ...round, type: "round" }) + "\n");
  const reply = await readReply(socket);
  socket.destroy();
  return reply;
}

try {
  ensureSocketDir();
} catch (error) {
  keepGoing(
    `The grill TUI's socket directory is not safe to use: ${(error as Error).message}. Tell the user this. Then ` +
      "ask this round again in the grilling skill's markdown format, and keep that format for the rest of the session.",
  );
}

const busy = (reply: Reply | null | undefined) => reply?.type === "busy";
const ownBusy =
  "This session's grill TUI is busy with another round (two Stop hooks may be installed), so it can't take this one. " +
  "Ask this round in the grilling skill's markdown format.";

let reply = await ask(await tryConnect(socketPath(session)));
if (busy(reply)) keepGoing(ownBusy);
// A manual `grill` busy with another session's round: open this session's own split instead.
let anyBusy = false;
if (reply === undefined) {
  reply = await ask(await tryConnect(socketPath("any")));
  if (busy(reply)) [anyBusy, reply] = [true, undefined];
}
if (reply === undefined && launch([process.execPath, `${import.meta.dir}/tui.ts`, "--session", session])) {
  reply = await ask(await waitForTui(socketPath(session)));
  if (busy(reply)) keepGoing(ownBusy);
}
if (reply === undefined) {
  keepGoing(
    anyBusy
      ? "The `grill` running in another terminal is busy with another session's round, and no grill TUI could open " +
          "in a split here (it opens in herdr, tmux, Zellij, WezTerm, kitty or iTerm2). " +
          "Ask this round in the grilling skill's markdown format."
      : "No grill TUI could open (it opens in a split in herdr, tmux, Zellij, WezTerm, kitty or iTerm2, " +
          "and no `grill` is running in another terminal). " +
          "Ask this round again in the grilling skill's markdown format, and keep that format for the rest of the session.",
  );
}

// No reply (the TUI was closed) or "chat": let Claude stop so the user can type in chat.
if (reply?.type === "answers" && reply.text) keepGoing(reply.text);
process.exit(0);
