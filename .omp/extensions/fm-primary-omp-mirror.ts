// Dialog-mirror writer for the omp (Oh My Pi) primary: records what the captain
// said and what main answered, for the supervision host's headless engine
// (docs/supervision-host.md "The dialog mirror", bin/fm-host-mirror.sh).
//
// omp has two code-owned turn surfaces, and this file uses exactly those:
//   - `input` fires for every user prompt at ingress (RPC prompt, steer, and
//     follow_up with source "rpc"; the composer with source "interactive")
//     with the verbatim text. Programmatic sendMessage/sendUserMessage never
//     emit it, so Firstmate's hidden wakes, the session-start digest, and the
//     turn-end guard continuation cannot reach this writer as captain text.
//   - `session_stop` carries last_assistant_message, the settled turn's final
//     assistant message.
// Neither handler alters, blocks, or compels anything: both return nothing.
//
// Paseo-hosted primary. Paseo delivers prompts from other agents, agent
// notifications, change-request updates, and schedule fires through the same
// `input` surface, each marked with a trailing
// `<paseo-message kind="..." message-id="..." length="N"/>` (Paseo's
// agent-messages envelope). Text the captain typed arrives unmarked, or marked
// kind="user-message". Only that is captain dialog: every other kind is dropped,
// and so is text that carries marker syntax but does not parse as a whole,
// because Paseo always marks reserved syntax in a person's prompt, so a broken
// marker is never the captain's own text.
//
// Every entry goes through one in-process queue, so a captain line always lands
// before the reply to it, and each waits until this omp process owns the fleet
// lock: the session-start runner takes the lock after session_start, so a
// first prompt can arrive before it. The wait is bounded; an entry still
// without a lock then is dropped, and a lock held by another live process drops
// it at once. The writer is a real child of omp (never omp's in-process
// shell), with the dialog on stdin and never in an argument list.
import { spawn, spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

type ExtensionAPI = {
  on?: (event: string, handler: (event: any, ctx: any) => unknown) => void;
};

type LockOwnership = "owned" | "missing" | "other";
type MirrorEntry = { event: "input" | "session_stop"; text: string; id: string };

const extensionDir = dirname(fileURLToPath(import.meta.url));
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const lockWaitMs = Number(process.env.FM_OMP_MIRROR_LOCK_WAIT_MS) || 300_000;
const lockPollMs = 250;

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === lockPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

function paseoAgentHost(
  env: NodeJS.ProcessEnv = process.env,
  argv: readonly string[] = process.argv,
): boolean {
  if (!env.PASEO_AGENT_ID) return false;
  const flag = argv.indexOf("--mode");
  const mode = flag >= 0 ? argv[flag + 1] : argv.find((arg) => arg.startsWith("--mode="))?.slice("--mode=".length);
  return mode === "rpc-ui" || mode === "rpc";
}

// Paseo's marker grammar (@getpaseo/server agent-messages/envelope.js):
// markers are read from the end, each claiming `length` characters before it.
const MARKER_START = "\n\n<paseo-message ";
const MARKER_PATTERN = /^<paseo-message((?:\s+[a-z-]+="[^"<>]*")+)\/>$/;
const RESERVED_SYNTAX = /<paseo-(?:message|system)\b/;
const MARKED_KINDS = new Set(["user-message", "agent-message", "agent-notification", "change-request-update", "schedule"]);

function unescapeXml(value: string): string | null {
  if (/[<>]|&(?!amp;|lt;|gt;|quot;|apos;)/.test(value)) return null;
  return value.replace(/&(amp|lt|gt|quot|apos);/g, (_, entity: string) =>
    ({ amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" })[entity] as string);
}

function parseAttributes(raw: string): Map<string, string> | null {
  const attributes = new Map<string, string>();
  for (const match of raw.matchAll(/\s+([a-z-]+)="([^"<>]*)"/g)) {
    const value = unescapeXml(match[2]);
    if (value === null || attributes.has(match[1])) return null;
    attributes.set(match[1], value);
  }
  return attributes;
}

type PaseoPart = { kind: string; id: string; text: string };

function parsePaseoMarked(text: string): PaseoPart[] | null {
  const parts: PaseoPart[] = [];
  let rest = text.replace(/\n+$/, "");
  while (rest) {
    const markerStart = rest.lastIndexOf(MARKER_START);
    if (markerStart < 0) return null;
    const marker = MARKER_PATTERN.exec(rest.slice(markerStart + 2));
    const attributes = marker ? parseAttributes(marker[1]) : null;
    const length = attributes?.get("length");
    const kind = attributes?.get("kind") ?? "";
    const id = attributes?.get("message-id") ?? "";
    if (!attributes || !length || !/^\d+$/.test(length) || !id || !MARKED_KINDS.has(kind)) return null;
    if (kind === "user-message" && (attributes.has("source-agent-id") || attributes.has("event"))) return null;
    const bodyStart = markerStart - Number(length);
    if (bodyStart < 0) return null;
    parts.unshift({ kind, id, text: rest.slice(bodyStart, markerStart) });
    rest = rest.slice(0, bodyStart);
    const previous = rest.replace(/\n+$/, "");
    if (previous === rest && rest) return null;
    rest = previous;
  }
  return parts.length ? parts : null;
}

// The captain's dialog inside one Paseo prompt.
export function captainParts(text: string): Array<{ id: string; text: string }> {
  if (!RESERVED_SYNTAX.test(text)) return [{ id: "", text }];
  const parts = parsePaseoMarked(text);
  if (!parts) return [];
  return parts.filter((part) => part.kind === "user-message").map((part) => ({ id: part.id, text: part.text }));
}

function assistantText(message: unknown): string {
  if (typeof message === "string") return message;
  const content = (message as { content?: unknown } | null)?.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .filter((block) => block && typeof block === "object" && (block as { type?: unknown }).type === "text")
    .map((block) => String((block as { text?: unknown }).text ?? ""))
    .join("\n");
}

function isMain(ctx: any): boolean {
  const kind = ctx?.agent?.kind;
  return kind === undefined || kind === "main";
}

const sleep = (ms: number) => new Promise<void>((done) => setTimeout(done, ms));

async function waitForLock(): Promise<boolean> {
  const deadline = Date.now() + lockWaitMs;
  for (;;) {
    const owner = lockOwnership();
    if (owner === "owned") return true;
    if (owner === "other" || Date.now() >= deadline) return false;
    await sleep(lockPollMs);
  }
}

function writeEntry(entry: MirrorEntry): Promise<void> {
  return new Promise((done) => {
    let child;
    try {
      child = spawn("bash", [`${root}/bin/fm-host-mirror.sh`, "hook", "omp"], { stdio: ["pipe", "ignore", "ignore"] });
    } catch {
      done();
      return;
    }
    child.on("error", () => done());
    child.on("close", () => done());
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify({ hook_event_name: entry.event, text: entry.text, id: entry.id }));
  });
}

export default function (pi: ExtensionAPI) {
  if (process.env.FM_TASK_ID) return;
  const paseoHost = paseoAgentHost();
  let queue: Promise<void> = Promise.resolve();
  const enqueue = (entry: MirrorEntry): void => {
    queue = queue.then(async () => {
      try {
        if (await waitForLock()) await writeEntry(entry);
      } catch {
        // The mirror is advisory: a lost entry degrades attended wakes to main.
      }
    });
  };

  pi.on?.("input", (event, ctx) => {
    if (!isMain(ctx)) return undefined;
    if (event?.source !== "rpc" && event?.source !== "interactive") return undefined;
    const text = typeof event.text === "string" ? event.text : "";
    if (!text) return undefined;
    const parts = paseoHost ? captainParts(text) : [{ id: "", text }];
    for (const part of parts) enqueue({ event: "input", text: part.text, id: part.id });
    return undefined;
  });

  pi.on?.("session_stop", (event, ctx) => {
    if (!isMain(ctx)) return undefined;
    const text = assistantText(event?.last_assistant_message);
    if (!text) return undefined;
    const sessionId = String(event?.session_id ?? "");
    const turnId = String(event?.turn_id ?? "");
    enqueue({ event: "session_stop", text, id: sessionId && turnId ? `${sessionId}:${turnId}` : "" });
    return undefined;
  });
}
