// Firstmate turn-end guard, pre-tool seatbelts, and native session-start
// delivery for the omp (Oh My Pi) primary.
//
// A port of .pi/extensions/fm-primary-turnend-guard.ts with the turn-end
// mechanism replaced. Pi could only ASK for a follow-up after agent_settled;
// omp's session_stop hook is awaited before the session settles and can COMPEL
// a continuation, so "no turn ends blind" (docs/turnend-guard.md) is
// structurally enforced here rather than requested. Verified on omp 18.1.11:
// a { continue: true, additionalContext } return started a fresh agent loop,
// and the continuation's own session_stop carried stop_hook_active=true, which
// bin/fm-turnend-guard.sh reads exactly as it reads Claude's payload, bounding
// the guard to one forced continuation per turn (omp's own cap of 8
// consecutive continuations is the second backstop). session_stop does not
// fire for an interrupted turn or for task/subagent sessions, so a
// supervisor-initiated interrupt is deliberately unguarded (bin/fm-control.sh
// owns that postcondition).
//
// Session-start delivery: omp's session_start payload carries no reason field
// (verified: keys are `type` only), so the source is derived here, following
// the Cursor precedent in docs/sessionstart-nudge.md. The first session_start
// of the process is `startup` (or `resume` when the launch line named
// --continue/-c or --resume/-r); a later session_start in the same process is
// an in-process replacement (/new, /resume, /fork) and maps to `clear`, whose
// wrapper contract re-emits the digest only when this lock owner already
// completed a full startup; session_compact maps to `compact`. A later
// session_start for a session id that already started in this process is a
// re-activation of the same session (Paseo reconnects do this), not a
// replacement: it delivers nothing, since the model already holds the digest.
// before_agent_start returning { message } was verified to reach model context
// on omp 18.1.11 (the model quoted an injected marker back), so omp qualifies
// for the Run tier.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
// Shared with the Pi extensions; the owner resolves bin/fm-operational-input.sh
// relative to its own location, which is this same repository root.
import {
  classifyFirstmateCurrentOperationalText,
  encodeFirstmateOperationalInput,
} from "../../.pi/extensions/lib/fm-operational-input.ts";

// The omp extension API surface this file uses, declared locally: omp ships no
// separately installable type package and is a Pi fork whose event names match
// where they are used here.
type ExtensionAPI = {
  on?: (event: string, handler: (event: any, ctx: any) => unknown) => void;
  sendMessage?: (message: unknown) => void;
};

type LockOwnership = "owned" | "missing" | "other";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const marker = `${state}/.omp-turnend-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;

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

function markLoaded(): void {
  if (!existsSync(state) || lockOwnership() === "other") return;
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

const sessionstartDeliveryBytes = 512 * 1024;

type SessionStartContext = {
  sessionManager?: {
    getSessionId?: () => unknown;
  };
};

// The launch line is the only resume evidence omp offers an extension: its
// session_start payload has no reason and no header timestamp is guaranteed.
function launchResumeSource(): "resume" | undefined {
  const args = process.argv.slice(2);
  for (const arg of args) {
    if (
      arg === "-c" || arg === "--continue" ||
      arg === "-r" || arg === "--resume" || arg.startsWith("--resume=")
    ) return "resume";
  }
  return undefined;
}
const sessionstartTruncatedMarker =
  "\n\nOMP SESSION-START DELIVERY TRUNCATED - the digest exceeded 512 KiB. " +
  "Treat omitted context as unread and inspect the named files directly before acting on it.";
const sessionstartManualFallback =
  "Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.";
const sessionstartIneligibleExit = 3;
const sessionstartRetireTimeoutMs = 1000;

// One active generation owns native startup from child launch through context
// claim. Replacement activates first, serially retires every predecessor, and
// lets only the matching session id claim one persistent provider prerequisite.
type SessionstartSource = "startup" | "clear" | "resume" | "fork" | "compact";
type SessionstartResult =
  | { kind: "ready"; raw: string }
  | { kind: "empty" | "failed" | "ineligible" | "cancelled" };
type SessionstartMessage = {
  customType: "firstmate-sessionstart-nudge";
  content: string;
  display: false;
  details: { kind: "session-start" };
};
type SessionstartGeneration = {
  id: number;
  sessionId: string;
  source: SessionstartSource;
  stopping: boolean;
  delivered: boolean;
  child: ChildProcess | null;
  processGroupId: number | null;
  childClosed: boolean;
  childClose: Promise<void> | null;
  stopPromise: Promise<void> | null;
  result: Promise<SessionstartResult>;
};

let nextSessionstartGenerationId = 0;
let activeSessionstartGeneration: SessionstartGeneration | null = null;

function sessionIdFromContext(ctx: SessionStartContext): string {
  try {
    return String(ctx?.sessionManager?.getSessionId?.() ?? "");
  } catch {
    return "";
  }
}

function sessionstartGenerationIsLive(generation: SessionstartGeneration): boolean {
  return activeSessionstartGeneration === generation && !generation.stopping;
}

function signalSessionstartChild(child: ChildProcess, signal: NodeJS.Signals): void {
  const pid = child.pid;
  if (!pid) return;
  if (process.platform === "win32") {
    const args = ["/pid", String(pid), "/t"];
    if (signal === "SIGKILL") args.push("/f");
    spawnSync("taskkill", args, { stdio: "ignore" });
    return;
  }
  try {
    process.kill(-pid, signal);
  } catch {
    try {
      child.kill(signal);
    } catch {
    }
  }
}

function sessionstartProcessGroupAlive(processGroupId: number): boolean {
  try {
    process.kill(-processGroupId, 0);
    return true;
  } catch {
    return false;
  }
}

function waitForSessionstartProcessGroupExit(
  processGroupId: number,
  timeoutMs: number,
): Promise<void> {
  return new Promise((resolveWait) => {
    const startedAt = Date.now();
    const poll = (): void => {
      if (!sessionstartProcessGroupAlive(processGroupId) || Date.now() - startedAt >= timeoutMs) {
        resolveWait();
        return;
      }
      setTimeout(poll, 10);
    };
    poll();
  });
}

function waitForSessionstartClose(generation: SessionstartGeneration, timeoutMs: number): Promise<void> {
  if (generation.childClosed || !generation.childClose) return Promise.resolve();
  return new Promise((resolveWait) => {
    const timer = setTimeout(resolveWait, timeoutMs);
    void generation.childClose?.then(() => {
      clearTimeout(timer);
      resolveWait();
    });
  });
}

function stopSessionstartGeneration(generation: SessionstartGeneration): Promise<void> {
  if (generation.stopPromise) return generation.stopPromise;
  generation.stopping = true;
  generation.stopPromise = (async () => {
    const child = generation.child;
    if (process.platform === "win32") {
      if (!child || generation.childClosed) {
        await generation.result;
        return;
      }
      signalSessionstartChild(child, "SIGTERM");
      await waitForSessionstartClose(generation, sessionstartRetireTimeoutMs);
      if (!generation.childClosed) {
        signalSessionstartChild(child, "SIGKILL");
        await waitForSessionstartClose(generation, sessionstartRetireTimeoutMs);
      }
      return;
    }
    const processGroupId = generation.processGroupId;
    if (!child || !processGroupId) {
      await generation.result;
      return;
    }
    try {
      process.kill(-processGroupId, "SIGTERM");
    } catch {
    }
    await waitForSessionstartProcessGroupExit(processGroupId, sessionstartRetireTimeoutMs);
    if (sessionstartProcessGroupAlive(processGroupId)) {
      try {
        process.kill(-processGroupId, "SIGKILL");
      } catch {
      }
      await waitForSessionstartProcessGroupExit(processGroupId, sessionstartRetireTimeoutMs);
    }
  })();
  return generation.stopPromise;
}

function runSessionstartHook(generation: SessionstartGeneration): Promise<SessionstartResult> {
  return new Promise((resolveResult) => {
    let settled = false;
    let closeChild: () => void = () => {};
    const settle = (result: SessionstartResult): void => {
      if (settled) return;
      settled = true;
      resolveResult(result);
    };
    const supervised = process.platform !== "win32";
    const runner = `${root}/bin/fm-sessionstart-run.sh`;
    // The internal --pi-prerequisite mode is shared: it is the wrapper's
    // "silent exit 3 on an intentional stand-down" contract, not a Pi-only path.
    let child: ChildProcess;
    try {
      child = spawn(
        supervised ? "node" : runner,
        supervised
          ? [
              `${root}/.pi/extensions/lib/fm-sessionstart-supervisor.mjs`,
              runner,
              "--source",
              generation.source,
              "--pi-prerequisite",
            ]
          : ["--source", generation.source, "--pi-prerequisite"],
        {
          detached: supervised,
          stdio: supervised
            ? ["ignore", "pipe", "ignore", "ipc"]
            : ["ignore", "pipe", "ignore"],
        },
      );
    } catch {
      settle(generation.stopping ? { kind: "cancelled" } : { kind: "failed" });
      return;
    }
    generation.child = child;
    generation.processGroupId = child.pid ?? null;
    generation.childClose = new Promise<void>((resolveClose) => {
      closeChild = resolveClose;
    });
    const chunks: Buffer[] = [];
    let observedBytes = 0;
    let retainedBytes = 0;
    let truncated = false;
    let pendingCompletion: { code: number | null; bytes: number } | null = null;
    const unrefSupervisor = (): void => {
      if (!supervised) return;
      child.unref();
      child.channel?.unref?.();
      const stdout = child.stdout as (NodeJS.ReadableStream & { unref?: () => void }) | null;
      stdout?.unref?.();
    };
    const markClosed = (): void => {
      if (generation.childClosed) return;
      generation.childClosed = true;
      if (generation.child === child) generation.child = null;
      generation.processGroupId = null;
      closeChild();
    };
    const complete = (code: number | null): void => {
      unrefSupervisor();
      if (generation.stopping) {
        settle({ kind: "cancelled" });
        return;
      }
      if (code === sessionstartIneligibleExit) {
        settle({ kind: "ineligible" });
        return;
      }
      if (code !== 0) {
        settle({ kind: "failed" });
        return;
      }
      const raw = Buffer.concat(chunks).toString("utf8").trim();
      if (!raw) {
        settle({ kind: "empty" });
        return;
      }
      settle({
        kind: "ready",
        raw: truncated ? `${raw}${sessionstartTruncatedMarker}` : raw,
      });
    };
    const completePending = (): void => {
      if (!pendingCompletion || observedBytes < pendingCompletion.bytes) return;
      complete(pendingCompletion.code);
      pendingCompletion = null;
    };
    child.stdout?.on("data", (chunk: Buffer) => {
      observedBytes += chunk.length;
      if (retainedBytes >= sessionstartDeliveryBytes) {
        truncated = true;
        completePending();
        return;
      }
      const remaining = sessionstartDeliveryBytes - retainedBytes;
      const retained = chunk.length <= remaining ? chunk : chunk.subarray(0, remaining);
      chunks.push(retained);
      retainedBytes += retained.length;
      if (retained.length !== chunk.length) truncated = true;
      completePending();
    });
    if (supervised) {
      child.on("message", (message: unknown) => {
        const result = message as { type?: unknown; code?: unknown; bytes?: unknown };
        if (result.type !== "result" ||
            (typeof result.code !== "number" && result.code !== null) ||
            typeof result.bytes !== "number") return;
        pendingCompletion = { code: result.code, bytes: result.bytes };
        completePending();
      });
    }
    child.on("error", () => {
      markClosed();
      settle(generation.stopping ? { kind: "cancelled" } : { kind: "failed" });
    });
    child.on("close", (code) => {
      markClosed();
      if (supervised) {
        settle(generation.stopping ? { kind: "cancelled" } : { kind: "failed" });
        return;
      }
      complete(code);
    });
  });
}

function createSessionstartGeneration(
  source: SessionstartSource,
  sessionId: string,
): SessionstartGeneration {
  const previous = activeSessionstartGeneration;
  const generation: SessionstartGeneration = {
    id: ++nextSessionstartGenerationId,
    sessionId,
    source,
    stopping: false,
    delivered: false,
    child: null,
    processGroupId: null,
    childClosed: false,
    childClose: null,
    stopPromise: null,
    result: Promise.resolve({ kind: "cancelled" }),
  };
  activeSessionstartGeneration = generation;
  generation.result = (async (): Promise<SessionstartResult> => {
    if (previous) await stopSessionstartGeneration(previous);
    if (!sessionstartGenerationIsLive(generation)) return { kind: "cancelled" };
    return runSessionstartHook(generation);
  })();
  return generation;
}

function sessionstartMessage(
  generation: SessionstartGeneration,
  result: SessionstartResult,
): SessionstartMessage | undefined {
  let raw = result.kind === "ready" ? result.raw : "";
  if (!raw && result.kind === "failed") {
    raw = sessionstartManualFallback;
  } else if (!raw && ["startup", "clear", "compact"].includes(generation.source) &&
      result.kind === "empty") {
    raw = sessionstartManualFallback;
  }
  if (!raw) return undefined;
  try {
    // The wrapper already returns an encoded nudge on a context-preserving
    // open, so only an unencoded digest or fallback needs the marker added.
    const content = classifyFirstmateCurrentOperationalText(raw)
      ? raw
      : encodeFirstmateOperationalInput("session-start", raw);
    return {
      customType: "firstmate-sessionstart-nudge",
      content,
      display: false,
      details: { kind: "session-start" },
    };
  } catch {
    return undefined;
  }
}

async function claimSessionstartMessage(
  generation: SessionstartGeneration,
  ctx?: SessionStartContext,
): Promise<SessionstartMessage | undefined> {
  const result = await generation.result;
  if (!sessionstartGenerationIsLive(generation) || generation.delivered) return undefined;
  const currentSessionId = ctx ? sessionIdFromContext(ctx) : "";
  if (generation.sessionId && currentSessionId && generation.sessionId !== currentSessionId) {
    return undefined;
  }
  generation.delivered = true;
  return sessionstartMessage(generation, result);
}

// The shared guard reads stop_hook_active exactly as it does from Claude's
// payload: a true value allows the stop, which is what bounds omp to one
// forced continuation per turn.
function runGuard(stopHookActive: boolean): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const child = spawn(`${root}/bin/fm-turnend-guard.sh`, {
      stdio: ["pipe", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
    child.stdin.end(JSON.stringify({ stop_hook_active: stopHookActive }));
  });
}

// PreToolUse seatbelts (bin/fm-arm-pretool-check.sh, docs/arm-pretool-check.md;
// bin/fm-cd-pretool-check.sh, docs/cd-guard.md). Both piggyback on this same
// extension file so no extra -e flag is needed: omp auto-discovers this file
// for the turn-end guard, and pi.on("tool_call", ...) can block (verified on
// omp 18.1.2: returning {block: true, reason} refused the bash command and
// surfaced the reason verbatim to the model). Each owner script owns its own
// decision and is inert outside the real primary checkout.
function runChecker(script: string, command: string): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const child = spawn(`${root}/bin/${script}`, ["--command", command], {
      stdio: ["ignore", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
  });
}

function runPretoolCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-arm-pretool-check.sh", command);
}

function runCdCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-cd-pretool-check.sh", command);
}

// omp's bash tool runs a bare `bash`/`sh` (also behind `env`) inside its own
// process with a synthetic pid, so a lock-taking bin/ script started that way
// finds no omp in its ancestry and cannot prove it owns the session
// (docs/supervision-protocols/omp.md). A script run by path, or through an
// absolute shell path, is a real child process and is not touched. `-n` is a
// syntax check that takes no lock.
function commandWords(command: string): string[][] {
  const segments: string[][] = [];
  let words: string[] = [];
  let word = "";
  let inWord = false;
  let quote = "";
  const endWord = (): void => {
    if (inWord) words.push(word);
    word = "";
    inWord = false;
  };
  const endSegment = (): void => {
    endWord();
    if (words.length > 0) segments.push(words);
    words = [];
  };
  for (let i = 0; i < command.length; i += 1) {
    const ch = command[i];
    if (quote) {
      if (ch === quote) quote = "";
      else if (ch === "\\" && quote === '"' && i + 1 < command.length) word += command[++i];
      else word += ch;
    } else if (ch === "'" || ch === '"') {
      quote = ch;
      inWord = true;
    } else if (ch === "\\" && i + 1 < command.length) {
      word += command[++i];
      inWord = true;
    } else if (ch === ";" || ch === "|" || ch === "&" || ch === "\n" || ch === "(" || ch === ")") {
      endSegment();
    } else if (ch === " " || ch === "\t") {
      endWord();
    } else {
      word += ch;
      inWord = true;
    }
  }
  endSegment();
  return segments;
}

function bareShellBinScript(command: string): string | null {
  for (const words of commandWords(command)) {
    let i = 0;
    while (i < words.length) {
      const w = words[i];
      if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(w) || w === "command" || w === "exec" || w === "time") {
        i += 1;
      } else if (w === "env") {
        i += 1;
        while (i < words.length && (words[i].startsWith("-") || /^[A-Za-z_][A-Za-z0-9_]*=/.test(words[i]))) {
          i += words[i] === "-u" || words[i] === "-C" || words[i] === "-S" ? 2 : 1;
        }
      } else {
        break;
      }
    }
    if (words[i] !== "bash" && words[i] !== "sh") continue;
    const args = words.slice(i + 1);
    let syntaxOnly = false;
    for (const arg of args) {
      if (arg === "--") continue;
      if (arg === "-c") break;
      if (arg.startsWith("-")) {
        if (!arg.startsWith("--") && arg.includes("n")) syntaxOnly = true;
        continue;
      }
      if (!syntaxOnly && /(^|\/)bin\/fm-[^/]+$/.test(arg)) return arg;
      break;
    }
  }
  return null;
}

// Delegation guard (docs/subagent-guard.md): bin/fm-subagent-pretool-check.sh
// owns the scope test, the FM_ALLOW_SUBAGENT escape, and the deny text; this
// file only decides which omp tool calls reach it. omp's own `task` tool runs
// helper agents inside the primary's process, and in a Paseo-hosted primary the
// Paseo MCP tools create agents, schedules, heartbeats, and workspaces that the
// fleet records never see. Observing or stopping existing work stays allowed.
//
// Agent types whose work is a read-only lookup: scout and security-reviewer
// carry an explicit tool list with no edit, write, or bash tool; reviewer adds
// bash; the caveman plugin's investigator and reviewer carry no tool list and
// are read-only by their prompt. Any other type, including the default `task`
// agent when none is named, can edit.
const readOnlyTaskAgents = new Set([
  "scout",
  "reviewer",
  "security-reviewer",
  "cavecrew-investigator",
  "cavecrew-reviewer",
]);
// Paseo tools that start runnable work. The name is the bare tool name; an MCP
// prefix is stripped by delegationToolName. send_agent_prompt is the one
// conditional member: it reaches a worker this home already spawned.
const paseoDelegationTools = new Set([
  "create_agent",
  "send_agent_prompt",
  "create_schedule",
  "update_schedule",
  "run_schedule_once",
  "resume_schedule",
  "create_heartbeat",
  "create_workspace",
]);

function delegationToolName(toolName: string): string {
  const name = toolName.replace(/^_+/, "");
  const mcp = /^mcp__(.+?)__(.+)$/.exec(name);
  if (!mcp) return name.toLowerCase();
  return mcp[1].toLowerCase().includes("paseo") ? mcp[2].toLowerCase() : "";
}

function taskAgentsAreReadOnly(input: unknown): boolean {
  const args = (input ?? {}) as { agent?: unknown; tasks?: unknown };
  const named = (value: unknown): string => (typeof value === "string" && value.trim() ? value.trim().toLowerCase() : "task");
  const top = typeof args.agent === "string" ? args.agent : undefined;
  const items = Array.isArray(args.tasks) ? args.tasks : [];
  const types = items.length > 0
    ? items.map((item) => named((item as { agent?: unknown } | null)?.agent ?? top))
    : [named(top)];
  return types.every((type) => readOnlyTaskAgents.has(type));
}

// A worker this home spawned on the paseo-agent backend records its Paseo agent
// id in state/<id>.meta; Paseo also accepts a unique id prefix.
function isRecordedPaseoWorker(agentId: unknown): boolean {
  if (typeof agentId !== "string" || agentId.length < 8) return false;
  let names: string[];
  try {
    names = readdirSync(state).filter((name) => name.endsWith(".meta"));
  } catch {
    return false;
  }
  for (const name of names) {
    let text: string;
    try {
      text = readFileSync(`${state}/${name}`, "utf8");
    } catch {
      continue;
    }
    for (const line of text.split("\n")) {
      if (line.startsWith("paseo_agent_id=") && line.slice("paseo_agent_id=".length).trim().startsWith(agentId)) return true;
    }
  }
  return false;
}

function delegationToolDenied(toolName: string, input: unknown): boolean {
  const name = delegationToolName(toolName);
  if (name === "task") return !taskAgentsAreReadOnly(input);
  if (!paseoDelegationTools.has(name)) return false;
  if (name === "send_agent_prompt") return !isRecordedPaseoWorker((input as { agentId?: unknown } | null)?.agentId);
  return true;
}

function runSubagentCheck(tool: string): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const child = spawn(`${root}/bin/fm-subagent-pretool-check.sh`, ["--claude", "--tool", tool], {
      stdio: ["ignore", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
  });
}

export default function (pi: ExtensionAPI) {
  if (process.env.FM_TASK_ID) return;
  let sessionstartGeneration: SessionstartGeneration | null = null;
  let sessionstartExitListenerRegistered = false;
  let sessionStarts = 0;
  const startedSessionIds = new Set<string>();
  const cleanupSessionstartOnProcessExit = (): void => {
    const generation = sessionstartGeneration;
    if (!generation) return;
    if (process.platform === "win32") {
      if (generation.child) signalSessionstartChild(generation.child, "SIGKILL");
      return;
    }
    const processGroupId = generation.processGroupId;
    if (!processGroupId) {
      if (generation.child) signalSessionstartChild(generation.child, "SIGKILL");
      return;
    }
    try {
      process.kill(-processGroupId, "SIGKILL");
    } catch {
    }
  };
  const registerSessionstartExitListener = (): void => {
    if (sessionstartExitListenerRegistered) return;
    process.once("exit", cleanupSessionstartOnProcessExit);
    sessionstartExitListenerRegistered = true;
  };
  const removeSessionstartExitListener = (): void => {
    if (!sessionstartExitListenerRegistered) return;
    process.removeListener("exit", cleanupSessionstartOnProcessExit);
    sessionstartExitListenerRegistered = false;
  };
  registerSessionstartExitListener();

  pi.on?.("session_start", (_event, ctx) => {
    const sessionId = sessionIdFromContext(ctx);
    if (sessionId && startedSessionIds.has(sessionId)) {
      markLoaded();
      return;
    }
    if (sessionId) startedSessionIds.add(sessionId);
    sessionStarts += 1;
    const source: SessionstartSource = sessionStarts === 1
      ? (launchResumeSource() ?? "startup")
      : "clear";
    markLoaded();
    registerSessionstartExitListener();
    sessionstartGeneration = createSessionstartGeneration(source, sessionId);
  });

  pi.on?.("before_agent_start", async (_event, ctx) => {
    const generation = sessionstartGeneration;
    if (!generation) return undefined;
    const message = await claimSessionstartMessage(generation, ctx);
    return message ? { message } : undefined;
  });

  // omp's compaction equivalent, delivered the way Pi's is: manual compaction
  // is idle and auto-compaction may retry without another before_agent_start,
  // so the message is sent directly while sharing generation ownership.
  pi.on?.("session_compact", async (_event, ctx) => {
    registerSessionstartExitListener();
    const generation = createSessionstartGeneration("compact", sessionIdFromContext(ctx));
    sessionstartGeneration = generation;
    const message = await claimSessionstartMessage(generation, ctx);
    if (!message || !sessionstartGenerationIsLive(generation)) return;
    try {
      pi.sendMessage?.(message);
    } catch {
      generation.delivered = false;
    }
  });

  pi.on?.("session_shutdown", async () => {
    const generation = sessionstartGeneration;
    try {
      if (generation) await stopSessionstartGeneration(generation);
    } finally {
      if (sessionstartGeneration === generation) sessionstartGeneration = null;
      removeSessionstartExitListener();
    }
  });

  pi.on?.("tool_call", async (event) => {
    if (!event || event.type !== "tool_call") return {};
    if (event.toolName !== "bash") {
      const toolName = String(event.toolName ?? "");
      if (!delegationToolDenied(toolName, event.input)) return {};
      const verdict = await runSubagentCheck(delegationToolName(toolName));
      if (verdict.code !== 2) return {};
      let reason = verdict.stderr.trim();
      try {
        reason = String(JSON.parse(reason).systemMessage ?? reason);
      } catch {
        // Not the guard's JSON object: surface the text as printed.
      }
      return { block: true, reason: reason || "denied by the delegation guard" };
    }
    const command = String((event.input as { command?: unknown })?.command ?? "");
    if (!command) return {};
    const inProcessScript = bareShellBinScript(command);
    if (inProcessScript) {
      return {
        block: true,
        reason:
          `omp's bash tool runs a bare \`bash\`/\`sh\` in its own process with a synthetic pid, so ${inProcessScript} could not prove it belongs to this session. ` +
          `Run it by path instead (\`${inProcessScript} <args>\`).`,
      };
    }
    const cdResult = await runCdCheck(command);
    if (cdResult.code === 2) {
      return { block: true, reason: cdResult.stderr.trim() || "denied by the cd-guard PreToolUse seatbelt" };
    }
    const result = await runPretoolCheck(command);
    if (result.code !== 2) return {};
    return { block: true, reason: result.stderr.trim() || "denied by the watcher-arm PreToolUse seatbelt" };
  });

  // The blocking turn boundary. Returning undefined lets the session settle;
  // returning { continue: true, additionalContext } compels one more agent
  // loop with the guard text attached (verified on omp 18.1.2 and 18.1.11).
  pi.on?.("session_stop", async (event) => {
    const stopHookActive = Boolean(event && (event as { stop_hook_active?: unknown }).stop_hook_active === true);
    const result = await runGuard(stopHookActive);
    if (result.code !== 2) return undefined;
    let content: string;
    try {
      content = encodeFirstmateOperationalInput(
        "turn-end-guard",
        "TURN WOULD END BLIND - supervision is off. " +
          "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
          result.stderr,
      );
    } catch {
      content = "TURN WOULD END BLIND - supervision is off. " +
        "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
        result.stderr;
    }
    return { continue: true, additionalContext: content };
  });

  markLoaded();
}
