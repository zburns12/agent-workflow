#!/usr/bin/env node
// ws-client.mjs — thin direct WS client for the T3 Code server (§2.1 option 2).
//
// Speaks the packages/contracts wire protocol (orchestration V2) directly:
//   POST /api/auth/websocket-ticket/rpc (bearer) -> { ticket, expiresAt }
//        (falls back to the bare /api/auth/websocket-ticket on 404)
//   WS   /ws?wsTicket=<ticket>&orchestrationProtocol=2
//        — without orchestrationProtocol=<ORCHESTRATION_PROTOCOL> the server
//        answers the upgrade with HTTP 426 orchestration_protocol_incompatible
//   JSON frames (effect/rpc, RpcSerialization.layerJson):
//        { _tag: "Request", id, tag, payload, headers: [] }
//        -> { _tag: "Exit", requestId, exit } / { _tag: "Chunk", requestId, values }
//
// Verified against t3@0.1.8 (upstream tag v0.1.8, orchestration protocol 2).
// The contract is NOT stable upstream — if frames stop parsing after a version
// bump, diff packages/contracts/src/{environment,orchestrationV2,rpc,project}.ts
// in the t3code repo between the old and new tags (bin/t3-bump.sh to <v> runs
// bin/t3-smoke.sh, which exercises every subcommand here).
//
// Subcommands (all print a single JSON object on stdout):
//   probe                                  reachability + server version + config
//   snapshot                               orchestration shell snapshot (projects+threads)
//   ensure-project --cwd PATH [--title T]  find-or-create project by workspaceRoot
//   create-thread  --project-id ID --title T --instance I --model M
//                  [--runtime-mode MODE] [--branch B] [--worktree-path P]
//                                          thread.create only — starts NO run
//   start-turn     --cwd PATH --title T --instance I --model M
//                  --branch B --base-branch B --spec-file F
//                  [--runtime-mode MODE] [--project-title T] [--start-from-origin]
//                                          full dispatch: ensure project +
//                                          orchestration.launchThread with a
//                                          worktree workspace strategy + first
//                                          message (spec as prompt)
//   thread-state   --thread-id ID           one thread's shell row, normalised
//   thread-output  --thread-id ID           one thread's transcript: turn items in order, then queued messages (each text once)
//   send-turn      --thread-id ID (--text T | --text-file F)
//                                          follow-up user message on an existing
//                                          thread, keeping its model selection
//                                          and runtime mode
//   stop-thread    --thread-id ID [--archive] [--grace-ms N]
//                                          thread.stop (always — it also stops
//                                          delegated tasks), force-stop if a run
//                                          or background task is still live after
//                                          the grace period (default 10s); with
//                                          --archive then archive. Idempotent.
//                                          Never touches the worktree.
//   dispatch --json JSON                   raw OrchestrationV2Command passthrough
//
// Env: T3_WS_URL (default http://127.0.0.1:3773), T3CODE_THREADS_TOKEN (bearer).
// Never prints the bearer token or a ws ticket.

import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

const HTTP_URL = (process.env.T3_WS_URL ?? "http://127.0.0.1:3773").replace(/\/$/, "");
const TOKEN = process.env.T3CODE_THREADS_TOKEN;
const REQUEST_TIMEOUT_MS = 30_000;
// packages/contracts/src/environment.ts ORCHESTRATION_PROTOCOL_VERSION at the pin.
const ORCHESTRATION_PROTOCOL = "2";

function fail(msg) {
  console.error(`ws-client: ${msg}`);
  process.exit(1);
}

function redact(url) {
  const u = new URL(String(url));
  if (u.searchParams.has("wsTicket")) u.searchParams.set("wsTicket", "<redacted>");
  return u.toString();
}

function parseArgs(argv) {
  const args = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith("--")) {
      const key = a.slice(2);
      const next = argv[i + 1];
      if (next === undefined || next.startsWith("--")) args[key] = true;
      else { args[key] = next; i++; }
    } else args._.push(a);
  }
  return args;
}

async function postTicket(path) {
  const res = await fetch(`${HTTP_URL}${path}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}` },
  });
  return res;
}

async function getTicket() {
  if (!TOKEN) fail("T3CODE_THREADS_TOKEN not set (mint with: t3-serve.sh token)");
  // The RPC socket's ticket carries the "rpc" audience; servers that predate
  // ticket audiences have no /:use route and answer 404 -> bare path.
  let res = await postTicket("/api/auth/websocket-ticket/rpc");
  if (res.status === 404) res = await postTicket("/api/auth/websocket-ticket");
  if (!res.ok) fail(`websocket-ticket exchange failed: HTTP ${res.status} ${(await res.text().catch(() => "")).slice(0, 300)}`);
  const body = await res.json();
  if (!body.ticket) fail("no ticket in websocket-ticket response");
  return body.ticket;
}

// Why did the upgrade fail? A plain GET of /ws (no ticket, no upgrade) runs the
// same protocol check first: 426 = orchestration protocol drift, anything else
// = the protocol is accepted and the failure is auth/transport.
async function diagnoseUpgrade() {
  try {
    const u = new URL(`${HTTP_URL}/ws`);
    u.searchParams.set("orchestrationProtocol", ORCHESTRATION_PROTOCOL);
    const res = await fetch(u, { signal: AbortSignal.timeout(5000) });
    const body = (await res.text().catch(() => "")).slice(0, 300);
    if (res.status === 426) return `server rejects orchestration protocol ${ORCHESTRATION_PROTOCOL} (HTTP 426: ${body}) — contract drift vs the pinned t3 version`;
    return `protocol ${ORCHESTRATION_PROTOCOL} accepted by the server (plain GET -> HTTP ${res.status}); the failure is auth/ticket or transport`;
  } catch (e) {
    return `diagnostic GET failed: ${e.message}`;
  }
}

class T3Socket {
  constructor(socket) {
    this.socket = socket;
    this.pending = new Map(); // id -> {resolve, reject, chunks, onChunk}
    socket.addEventListener("message", (ev) => this.onMessage(String(ev.data)));
    socket.addEventListener("close", () => {
      for (const p of this.pending.values()) p.reject(new Error("websocket closed"));
      this.pending.clear();
    });
  }

  static async connect() {
    const ticket = await getTicket();
    const wsUrl = new URL(HTTP_URL.replace(/^http/, "ws"));
    wsUrl.pathname = "/ws";
    wsUrl.searchParams.set("wsTicket", ticket);
    wsUrl.searchParams.set("orchestrationProtocol", ORCHESTRATION_PROTOCOL);
    const socket = new WebSocket(wsUrl.toString());
    const opened = await new Promise((resolve) => {
      socket.addEventListener("open", () => resolve(true), { once: true });
      socket.addEventListener("error", () => resolve(false), { once: true });
    });
    if (!opened) fail(`failed to open ${redact(wsUrl)} — ${await diagnoseUpgrade()}`);
    return new T3Socket(socket);
  }

  onMessage(raw) {
    let msg;
    try { msg = JSON.parse(raw); } catch { return; }
    if (msg._tag === "Ping") { this.socket.send(JSON.stringify({ _tag: "Pong" })); return; }
    const id = msg.requestId ?? msg.id;
    const p = this.pending.get(String(id));
    if (!p) return;
    if (msg._tag === "Chunk") {
      p.chunks.push(msg.values ?? msg.value ?? msg);
      if (p.onChunk?.(msg) === "done") {
        this.pending.delete(String(id));
        this.interrupt(String(id));
        p.resolve({ chunks: p.chunks });
      } else {
        // Streams are ack-paced on the websocket protocol.
        this.socket.send(JSON.stringify({ _tag: "Ack", requestId: String(id) }));
      }
      return;
    }
    if (msg._tag === "Exit") {
      this.pending.delete(String(id));
      const exit = msg.exit ?? {};
      if (exit._tag === "Success") p.resolve({ value: exit.value, chunks: p.chunks });
      else p.reject(new Error(`rpc failure: ${JSON.stringify(exit).slice(0, 800)}`));
      return;
    }
    if (msg._tag === "Defect") {
      this.pending.delete(String(id));
      p.reject(new Error(`rpc defect: ${JSON.stringify(msg).slice(0, 800)}`));
    }
  }

  request(tag, payload, { onChunk, timeoutMs = REQUEST_TIMEOUT_MS } = {}) {
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`timed out waiting for ${tag}`));
      }, timeoutMs);
      this.pending.set(id, {
        chunks: [],
        onChunk,
        resolve: (v) => { clearTimeout(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      });
      this.socket.send(JSON.stringify({ _tag: "Request", id, tag, payload, headers: [] }));
    });
  }

  interrupt(id) {
    this.socket.send(JSON.stringify({ _tag: "Interrupt", requestId: id }));
  }

  close() { this.socket.close(); }
}

const now = () => new Date().toISOString();
const cid = (hint) => `${hint}-${randomUUID()}`;
// Commands from this client are the orchestrator acting for Zach: the same
// attribution the T3 web client uses (and what launchThread defaults to).
const ORIGIN = { createdBy: "user", creationSource: "web" };

async function dispatch(t3, command) {
  const res = await t3.request("orchestration.dispatchCommand", command);
  return res.value;
}

// The shell snapshot arrives as the `kind: "snapshot"` item of the
// orchestration.subscribeShell stream (OrchestrationV2ShellStreamItem).
async function shellSnapshot(t3) {
  let snapshot;
  await t3.request("orchestration.subscribeShell", {}, {
    onChunk: (msg) => {
      const items = Array.isArray(msg.values) ? msg.values : [msg.value ?? msg];
      for (const item of items) {
        if (item?.kind === "snapshot" && item.snapshot) { snapshot = item.snapshot; return "done"; }
      }
      return undefined;
    },
    timeoutMs: 15_000,
  }).catch((e) => { if (!snapshot) throw e; });
  if (!snapshot) fail("no shell snapshot received");
  return snapshot;
}

// findThread T3 ID -> { thread, archived } or null (missing / deleted).
// Archived threads are not in the subscribeShell snapshot (its archivedThreads
// is empty on 0.1.8); they come from orchestration.getArchivedShellSnapshot.
async function findThread(t3, threadId, snap) {
  const shell = snap ?? await shellSnapshot(t3);
  const live = (shell.threads ?? []).find((th) => th.id === threadId);
  if (live) return { thread: live, archived: live.archivedAt != null };
  const inShell = (shell.archivedThreads ?? []).find((th) => th.id === threadId);
  if (inShell) return { thread: inShell, archived: true };
  const archived = (await t3.request("orchestration.getArchivedShellSnapshot", {}, { timeoutMs: 60_000 })).value;
  const arch = (archived?.threads ?? []).find((th) => th.id === threadId);
  if (arch) return { thread: arch, archived: true };
  return null;
}

async function serverConfig(t3) {
  return (await t3.request("server.getConfig", {})).value;
}

async function ensureProject(t3, cwd, title) {
  const snap = await shellSnapshot(t3);
  const projects = Array.isArray(snap.projects) ? snap.projects : [];
  const existing = projects.find((p) => p.workspaceRoot === cwd);
  if (existing) return { projectId: existing.id, created: false };
  const projectId = cid("proj");
  await t3.request("projects.mutate", {
    type: "project.create",
    commandId: cid("cmd"),
    projectId,
    title: title ?? cwd.split("/").filter(Boolean).pop(),
    workspaceRoot: cwd,
  });
  return { projectId, created: true };
}

function threadState(found, threadId) {
  if (!found) return { threadId, found: false };
  const th = found.thread;
  return {
    threadId,
    found: true,
    archived: found.archived,
    deleted: th.deletedAt != null,
    status: th.status ?? null,
    activityRunStatus: th.activityRunStatus ?? null,
    activeRunId: th.activeRunId ?? null,
    latestRunId: th.latestRunId ?? null,
    pendingRuntimeRequest: th.pendingRuntimeRequest ?? null,
    // Background work the run left going; drivers/t3code.sh applies upstream's
    // backgroundWorkHoldsCompletion to it before calling a completed run done.
    pendingBackgroundTasks: (th.pendingBackgroundTasks ?? []).map((t) => ({
      kind: t.kind ?? null, awaited: t.awaited === true,
    })),
    lastError: th.lastError ?? null,
    lastErrorClass: th.lastErrorClass ?? null,
    // The server will resume the latest run by itself (usage-limit recovery).
    autoResumePending: th.limitRecovery?.autoResume === true
      && (th.limitRecovery.runId ?? null) === (th.latestRunId ?? null),
    title: th.title,
    branch: th.branch ?? null,
    worktreePath: th.worktreePath ?? null,
    modelSelection: th.modelSelection ?? null,
    runtimeMode: th.runtimeMode ?? null,
    interactionMode: th.interactionMode ?? null,
  };
}

async function main() {
  const [cmd, ...rest] = process.argv.slice(2);
  const args = parseArgs(rest);
  const known = ["probe", "snapshot", "ensure-project", "create-thread", "start-turn",
    "thread-state", "thread-output", "send-turn", "stop-thread", "dispatch"];
  if (!known.includes(cmd)) fail(`unknown subcommand: ${cmd ?? "(none)"} (${known.join("|")})`);
  const t3 = await T3Socket.connect();
  try {
    switch (cmd) {
      case "probe": {
        const config = await serverConfig(t3);
        console.log(JSON.stringify({
          ok: true,
          serverVersion: config?.environment?.serverVersion ?? null,
          orchestrationProtocolVersion: config?.environment?.orchestrationProtocolVersion ?? null,
          config,
        }));
        break;
      }
      case "snapshot": {
        console.log(JSON.stringify(await shellSnapshot(t3)));
        break;
      }
      case "ensure-project": {
        if (!args.cwd) fail("--cwd required");
        console.log(JSON.stringify(await ensureProject(t3, args.cwd, args.title)));
        break;
      }
      case "create-thread": {
        for (const k of ["project-id", "title", "instance", "model"]) if (!args[k]) fail(`--${k} required`);
        const threadId = cid("thread");
        const result = await dispatch(t3, {
          type: "thread.create",
          ...ORIGIN,
          commandId: cid("cmd"),
          threadId,
          projectId: args["project-id"],
          title: args.title,
          modelSelection: { instanceId: args.instance, model: args.model },
          runtimeMode: args["runtime-mode"] ?? "approval-required",
          interactionMode: "default",
          branch: args.branch ?? null,
          worktreePath: args["worktree-path"] ?? null,
        });
        console.log(JSON.stringify({ threadId, sequence: result.sequence }));
        break;
      }
      case "start-turn": {
        for (const k of ["cwd", "title", "instance", "model", "branch", "base-branch", "spec-file"])
          if (!args[k]) fail(`--${k} required`);
        const spec = readFileSync(args["spec-file"], "utf8");
        const { projectId } = await ensureProject(t3, args.cwd, args["project-title"]);
        const threadId = cid("thread");
        const launch = await t3.request("orchestration.launchThread", {
          commandId: cid("cmd"),
          creationSource: ORIGIN.creationSource,
          threadId,
          projectId,
          title: args.title,
          modelSelection: { instanceId: args.instance, model: args.model },
          runtimeMode: args["runtime-mode"] ?? "approval-required",
          interactionMode: "default",
          // T3 cuts the worktree server-side (§3.1); the ledger records what it reports.
          workspaceStrategy: {
            type: "worktree",
            baseRef: args["base-branch"],
            branch: args.branch,
            startFromOrigin: args["start-from-origin"] === true,
          },
          initialMessage: { messageId: cid("msg"), text: spec, attachments: [] },
        }, { timeoutMs: 120_000 });
        const launchedId = launch.value?.threadId ?? threadId;
        // Read back the worktree path T3 chose — the ledger records reality,
        // never a computed convention (§3.1). Also surface the run status so a
        // provider-layer failure is never reported as a clean launch.
        // Worktree preparation (git worktree add + project setup) can take a
        // while on a large repo: wait up to 60s for the path, not for a status.
        let state = threadState(null, launchedId);
        for (let i = 0; i < 60; i++) {
          state = threadState(await findThread(t3, launchedId), launchedId);
          if (state.worktreePath || state.status === "failed") break;
          await new Promise((r) => setTimeout(r, 1000));
        }
        console.log(JSON.stringify({
          threadId: launchedId,
          sequence: launch.value?.sequence ?? null,
          resumed: launch.value?.resumed ?? false,
          worktreePath: state.worktreePath ?? null,
          status: state.status ?? null,
          lastError: state.lastError ?? null,
          lastErrorClass: state.lastErrorClass ?? null,
        }));
        break;
      }
      case "thread-state": {
        if (!args["thread-id"]) fail("--thread-id required");
        console.log(JSON.stringify(threadState(await findThread(t3, args["thread-id"]), args["thread-id"])));
        break;
      }
      case "thread-output": {
        if (!args["thread-id"]) fail("--thread-id required");
        const threadId = args["thread-id"];
        if (!(await findThread(t3, threadId))) { console.log(JSON.stringify({ threadId, found: false })); break; }
        const proj = (await t3.request("orchestration.getThreadProjection", { threadId }, { timeoutMs: 60_000 })).value;
        const messagesById = new Map((proj.messages ?? []).map((m) => [m.id, m]));
        const items = (proj.turnItems ?? [])
          .slice()
          .sort((a, b) => (a.ordinal ?? 0) - (b.ordinal ?? 0))
          .map((it) => ({
            type: it.type,
            status: it.status ?? null,
            title: it.title ?? null,
            // textOmitted: the body is the referenced message's text (deduped).
            text: it.text ?? messagesById.get(it.messageId)?.text ?? null,
            message: it.message ?? null,
            command: it.command ?? null,
            at: it.startedAt ?? it.updatedAt ?? null,
          }));
        // A queued message has no turn item until its run starts: list it
        // after the items so a delivered-but-waiting prompt is visible.
        const itemMessageIds = new Set((proj.turnItems ?? []).map((it) => it.messageId).filter(Boolean));
        for (const m of (proj.messages ?? []).slice().sort((a, b) => String(a.createdAt).localeCompare(String(b.createdAt)))) {
          if (itemMessageIds.has(m.id)) continue;
          items.push({ type: `${m.role}_message`, status: "pending", title: null, text: m.text,
            message: null, command: null, at: m.createdAt ?? null });
        }
        const runs = (proj.runs ?? []).map((r) => ({ id: r.id, ordinal: r.ordinal, status: r.status }));
        // Each text appears once: in items (queued messages are appended there).
        console.log(JSON.stringify({ threadId, found: true, title: proj.thread?.title ?? null, runs, items }));
        break;
      }
      case "send-turn": {
        if (!args["thread-id"]) fail("--thread-id required");
        if (!args.text && !args["text-file"]) fail("--text or --text-file required");
        const text = args["text-file"] ? readFileSync(args["text-file"], "utf8") : String(args.text);
        const threadId = args["thread-id"];
        const found = await findThread(t3, threadId);
        if (!found) fail(`thread ${threadId} not found`);
        if (found.archived || found.thread.deletedAt != null) fail(`thread ${threadId} is archived/deleted — not sending`);
        // Model selection: the thread's own, passed explicitly so a turn never
        // silently drifts to a server default. Runtime mode is thread state and
        // message.dispatch leaves it unchanged. A running turn is never steered:
        // the follow-up queues behind it.
        const result = await dispatch(t3, {
          type: "message.dispatch",
          ...ORIGIN,
          commandId: cid("cmd"),
          threadId,
          messageId: cid("msg"),
          text,
          attachments: [],
          modelSelection: found.thread.modelSelection,
          dispatchMode: found.thread.activeRunId
            ? { type: "queue_after_active" }
            : { type: "start_immediately" },
        });
        console.log(JSON.stringify({
          threadId,
          sequence: result.sequence,
          queued: Boolean(found.thread.activeRunId),
          modelSelection: found.thread.modelSelection,
          runtimeMode: found.thread.runtimeMode,
        }));
        break;
      }
      case "stop-thread": {
        if (!args["thread-id"]) fail("--thread-id required");
        const threadId = args["thread-id"];
        let found = await findThread(t3, threadId);
        if (!found) { console.log(JSON.stringify({ threadId, found: false, stopped: false, forced: null, archived: false })); break; }
        // Live for stopping purposes: a run in flight, OR any pending
        // background task (subagent, delegated task, dev-server command,
        // monitor) — kill means everything stops. Deliberately broader than
        // the completion-holding predicate the state mapping uses.
        const isLive = (th) => th.activeRunId != null || th.activityRunStatus != null
          || ["preparing", "queued", "starting", "running", "waiting"].includes(th.status)
          || (th.pendingBackgroundTasks ?? []).length > 0;
        let stopped = false;
        let forced = null;
        const caps = (await serverConfig(t3))?.environment?.capabilities ?? {};
        // Always thread.stop before archiving (capability threadStop). Upstream
        // v0.1.8: dispatchThreadStop queues delegated-tasks.stop whenever the
        // thread owns delegated child threads — even with no live run — and
        // interrupts the latest run while background work is pending;
        // thread.archive is a metadata command that stops nothing. On an idle
        // thread stop only records an interrupt marker and holds the queue.
        // Without threadStop, run.interrupt the active run if there is one.
        if (found.thread.deletedAt == null) {
          if (caps.threadStop === true) {
            await dispatch(t3, { type: "thread.stop", commandId: cid("cmd"), threadId, reason: "fleet kill" });
            stopped = true;
          } else if (found.thread.activeRunId != null) {
            await dispatch(t3, { type: "run.interrupt", commandId: cid("cmd"), threadId, runId: found.thread.activeRunId, reason: "fleet kill", holdQueue: true });
            stopped = true;
          }
        }
        if (stopped && isLive(found.thread)) {
          // A provider that ignores the interrupt keeps work live; after a
          // grace period, force-stop it (kills the agent's processes, never the
          // worktree) — the same escalation the T3 UI offers.
          const graceMs = Number(args["grace-ms"] ?? 10_000);
          const deadline = Date.now() + graceMs;
          while (Date.now() < deadline) {
            await new Promise((r) => setTimeout(r, 1000));
            found = (await findThread(t3, threadId)) ?? found;
            if (!isLive(found.thread)) break;
          }
          if (isLive(found.thread) && caps.threadForceStop === true) {
            const runId = found.thread.activeRunId;
            const res = await t3.request("orchestration.forceStopThread",
              runId ? { threadId, runId } : { threadId }, { timeoutMs: 60_000 });
            forced = res.value?.outcome ?? "unknown";
          }
        }
        let archived = found.archived;
        if (args.archive === true && !archived) {
          await dispatch(t3, { type: "thread.archive", commandId: cid("cmd"), threadId });
          archived = true;
        }
        console.log(JSON.stringify({ threadId, found: true, stopped, forced, archived }));
        break;
      }
      case "dispatch": {
        if (!args.json) fail("--json required");
        console.log(JSON.stringify(await dispatch(t3, JSON.parse(args.json))));
        break;
      }
    }
  } finally {
    t3.close();
  }
}

main().catch((e) => fail(e.message));
