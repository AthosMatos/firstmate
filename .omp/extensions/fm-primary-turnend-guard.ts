import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  classifyFirstmateCurrentOperationalText,
  encodeFirstmateOperationalInput,
} from "./lib/fm-operational-input.ts";

// omp (Oh My Pi) exposes the same extension API surface as Pi but publishes its
// types under a different package name, so this file deliberately keeps local
// structural types instead of importing one (same shape as the Orca-managed
// reference extension in ~/.omp/agent/extensions).
type ExtensionAPI = {
  on?: (event: string, handler: (event: unknown, ctx: unknown) => unknown) => void;
  sendUserMessage?: (content: string, options?: { deliverAs?: string }) => Promise<unknown>;
  sendMessage?: (message: unknown) => void;
};

type ToolCallEvent = {
  type?: unknown;
  toolName?: unknown;
  input?: { command?: unknown } | null;
};

type GuardResult = { code: number; stderr: string };

let guardFollowupActive = false;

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

// omp 18.0.11 fires no agent_settled event: the session reports idle only
// AFTER its final agent_end handlers return, so ctx.isIdle() is still false
// inside the handler (verified live; the Orca reference extension carries the
// same legacy fallback). The turn-end guard therefore runs on agent_end after
// a bounded isIdle recheck with exponential backoff. The total budget bounds
// the wait so a pathologically busy session cannot postpone the guard forever;
// on expiry the guard runs anyway because its predicate is durable watcher
// state, not live session state, and the follow-up latch bounds recursion.
const settleRecheckBaseMs = 25;
const settleRecheckMaxMs = 250;
function positiveIntegerEnv(name: string, fallback: number): number {
  const parsed = Number.parseInt(process.env[name] ?? "", 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
}
const settleBudgetMs = positiveIntegerEnv("FM_OMP_SETTLE_BUDGET_MS", 2000);

function waitForSettle(ctx: unknown): Promise<void> {
  const isIdle = (ctx as { isIdle?: unknown } | null | undefined)?.isIdle;
  if (typeof isIdle !== "function") return Promise.resolve();
  const { promise, resolve } = Promise.withResolvers<void>();
  const startedAt = Date.now();
  let delay = settleRecheckBaseMs;
  const poll = (): void => {
    let idle = false;
    try {
      idle = Boolean((isIdle as () => boolean).call(ctx));
    } catch {
      resolve();
      return;
    }
    if (idle || Date.now() - startedAt >= settleBudgetMs) {
      resolve();
      return;
    }
    delay = Math.min(delay * 2, settleRecheckMaxMs);
    setTimeout(poll, delay);
  };
  setTimeout(poll, 0);
  return promise;
}

// omp's session_start event carries no reason field (verified live:
// {"type":"session_start"}), so every open maps to the full startup digest.
// That is redundant and idempotent rather than a lost helm - the same shape as
// Cursor's source-free sessionStart - because the run wrapper and lock
// ownership make a repeated digest read-only-safe.
const sessionstartDeliveryBytes = 512 * 1024;

type SessionStartContext = {
  sessionManager?: {
    getSessionId?: () => unknown;
  };
};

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
type SessionstartSource = "startup" | "compact";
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
    return String(ctx.sessionManager?.getSessionId?.() ?? "");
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
  const { promise, resolve } = Promise.withResolvers<void>();
  const startedAt = Date.now();
  const poll = (): void => {
    if (!sessionstartProcessGroupAlive(processGroupId) || Date.now() - startedAt >= timeoutMs) {
      resolve();
      return;
    }
    setTimeout(poll, 10);
  };
  poll();
  return promise;
}

function waitForSessionstartClose(generation: SessionstartGeneration, timeoutMs: number): Promise<void> {
  if (generation.childClosed || !generation.childClose) return Promise.resolve();
  const { promise, resolve } = Promise.withResolvers<void>();
  const timer = setTimeout(resolve, timeoutMs);
  void generation.childClose?.then(() => {
    clearTimeout(timer);
    resolve();
  });
  return promise;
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
  const { promise: resultPromise, resolve: settle } = Promise.withResolvers<SessionstartResult>();
  let settled = false;
  let closeChild: () => void = () => {};
  const settleOnce = (result: SessionstartResult): void => {
    if (settled) return;
    settled = true;
    settle(result);
  };
  const supervised = process.platform !== "win32";
  const runner = `${root}/bin/fm-sessionstart-run.sh`;
  let child: ChildProcess;
  try {
    child = spawn(
      supervised ? "node" : runner,
      supervised
        ? [
            `${extensionDir}/lib/fm-sessionstart-supervisor.mjs`,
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
    settleOnce(generation.stopping ? { kind: "cancelled" } : { kind: "failed" });
    return resultPromise;
  }
  generation.child = child;
  generation.processGroupId = child.pid ?? null;
  const { promise: childClosePromise, resolve: resolveClose } = Promise.withResolvers<void>();
  closeChild = resolveClose;
  generation.childClose = childClosePromise;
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
      settleOnce({ kind: "cancelled" });
      return;
    }
    if (code === sessionstartIneligibleExit) {
      settleOnce({ kind: "ineligible" });
      return;
    }
    if (code !== 0) {
      settleOnce({ kind: "failed" });
      return;
    }
    const raw = Buffer.concat(chunks).toString("utf8").trim();
    if (!raw) {
      settleOnce({ kind: "empty" });
      return;
    }
    settleOnce({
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
    settleOnce(generation.stopping ? { kind: "cancelled" } : { kind: "failed" });
  });
  child.on("close", (code) => {
    markClosed();
    if (supervised) {
      settleOnce(generation.stopping ? { kind: "cancelled" } : { kind: "failed" });
      return;
    }
    complete(code);
  });
  return resultPromise;
}

function createSessionstartGeneration(
  source: SessionstartSource,
  sessionId: string,
): SessionstartGeneration {
  const previous = activeSessionstartGeneration;
  const generation: SessionstartGeneration = {
    id: ++nextSessionstartGenerationId,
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
  } else if (!raw && ["startup", "compact"].includes(generation.source) &&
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

function runGuard(): Promise<GuardResult> {
  const { promise, resolve } = Promise.withResolvers<GuardResult>();
  const child = spawn(`${root}/bin/fm-turnend-guard.sh`, {
    stdio: ["pipe", "ignore", "pipe"],
  });
  let stderr = "";
  child.stderr.on("data", (chunk: Buffer) => {
    stderr += chunk.toString();
  });
  child.on("error", () => resolve({ code: 0, stderr: "" }));
  child.on("close", (code) => resolve({ code: code ?? 0, stderr }));
  child.stdin.end('{"stop_hook_active":false}');
  return promise;
}

// PreToolUse seatbelts (bin/fm-arm-pretool-check.sh, docs/arm-pretool-check.md;
// bin/fm-cd-pretool-check.sh, docs/cd-guard.md). Both piggyback on this same
// extension file rather than separate ones so no extra omp -e flag is needed at
// launch - the primary already loads this file for the turn-end guard, and
// omp.on("tool_call", ...) can block (verified 2026-09-01 against omp 18.0.11:
// returning {block: true} prevents the bash command from running). Each owner
// script owns its own decision and is inert outside the real primary checkout.
function runSeatbelt(script: string, command: string): Promise<GuardResult> {
  const { promise, resolve } = Promise.withResolvers<GuardResult>();
  const child = spawn(`${root}/bin/${script}`, ["--command", command], {
    stdio: ["ignore", "ignore", "pipe"],
  });
  let stderr = "";
  child.stderr.on("data", (chunk: Buffer) => {
    stderr += chunk.toString();
  });
  child.on("error", () => resolve({ code: 0, stderr: "" }));
  child.on("close", (code) => resolve({ code: code ?? 0, stderr }));
  return promise;
}

export default function (pi: ExtensionAPI) {
  let sessionstartGeneration: SessionstartGeneration | null = null;
  let sessionstartExitListenerRegistered = false;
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

  pi.on?.("session_start", (_event: unknown, ctx: SessionStartContext) => {
    // omp reports no reason on session_start, so every open is a full digest.
    markLoaded();
    registerSessionstartExitListener();
    sessionstartGeneration = createSessionstartGeneration(
      "startup",
      sessionIdFromContext(ctx),
    );
  });

  pi.on?.("before_agent_start", async (_event: unknown, ctx: SessionStartContext) => {
    const generation = sessionstartGeneration;
    if (!generation) return;
    const message = await claimSessionstartMessage(generation, ctx);
    return message ? { message } : undefined;
  });

  // Compaction equivalent, wired like Pi's session_compact and verified live
  // on omp 18.0.11: /compact fired session_compact and the re-emit digest
  // reached model context (docs/verification/supervision.md owns the record).
  pi.on?.("session_compact", async (_event: unknown, ctx: SessionStartContext) => {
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

  pi.on("tool_call", async (event: unknown) => {
    const call = event as ToolCallEvent | null | undefined;
    if (call?.type !== "tool_call" || call.toolName !== "bash") return {};
    const command = String(call.input?.command ?? "");
    if (!command) return {};
    const cdResult = await runSeatbelt("fm-cd-pretool-check.sh", command);
    if (cdResult.code === 2) {
      return { block: true, reason: cdResult.stderr.trim() || "denied by the cd-guard PreToolUse seatbelt" };
    }
    const armResult = await runSeatbelt("fm-arm-pretool-check.sh", command);
    if (armResult.code !== 2) return {};
    return { block: true, reason: armResult.stderr.trim() || "denied by the watcher-arm PreToolUse seatbelt" };
  });

  pi.on("agent_end", async (_event: unknown, ctx: unknown) => {
    await waitForSettle(ctx);
    if (guardFollowupActive) {
      guardFollowupActive = false;
      return;
    }

    const result = await runGuard();
    if (result.code !== 2) return;

    guardFollowupActive = true;
    try {
      const content = encodeFirstmateOperationalInput(
        "turn-end-guard",
        "TURN WOULD END BLIND - supervision is off. " +
          "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
          result.stderr,
      );
      await pi.sendUserMessage?.(content, { deliverAs: "followUp" });
    } catch {
      guardFollowupActive = false;
    }
  });

  markLoaded();
}
