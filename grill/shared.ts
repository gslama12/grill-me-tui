// What the Stop hook (hook.ts) and the grill TUI (tui.ts) send each other over a Unix socket,
// one JSON object per line.
//   hook -> TUI: {type: "round", ...Round} or {type: "close"} (grilling ended: a session TUI quits,
//                a manual one stays open and waits for the next session)
//   TUI -> hook: {type: "answers", text} or {type: "chat"} (the user wants to talk in chat), or
//                {type: "busy"} and the TUI closes the connection (it is serving another round)
import { lstatSync, mkdirSync } from "node:fs";

export type Question = {
  title: string;
  body: string;
  recommendation: string;
  reason?: string; // why Claude recommends it
  alternatives?: string[];
};

// What Claude writes in its grill block.
export type Round = { round?: number; questions?: Question[] };

// One private directory per user. The path depends only on the user id, not on $TMPDIR or
// $XDG_RUNTIME_DIR: the hook and a `grill` started by hand may have different environments, and
// must find each other. GRILL_SOCKET_DIR is for tests.
export const SOCKET_DIR = process.env.GRILL_SOCKET_DIR || `/tmp/claude-grill-${process.getuid!()}`;

// Creates SOCKET_DIR, and throws unless only this user can use it: /tmp is shared, so another
// user could have made it first to read rounds or send their own answers. Call it before
// listening, connecting or writing there.
export function ensureSocketDir() {
  try {
    mkdirSync(SOCKET_DIR, { recursive: true, mode: 0o700 });
  } catch {} // lstat below says what is wrong
  const stat = lstatSync(SOCKET_DIR);
  if (!stat.isDirectory()) throw new Error(`${SOCKET_DIR} is not a directory (symlinks are refused)`);
  if (stat.uid !== process.getuid!()) throw new Error(`${SOCKET_DIR} belongs to another user`);
  if (stat.mode & 0o077) throw new Error(`${SOCKET_DIR} is open to other users, run: chmod 700 ${SOCKET_DIR}`);
}

// A TUI opened for one session listens on <session>.sock. One the user starts with plain
// `grill` listens on any.sock and serves every session.
export const socketPath = (session: string) => `${SOCKET_DIR}/${session}.sock`;
