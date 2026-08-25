#!/usr/bin/env node
// ws-client.mjs — thin direct WS client for the T3 Code server (§2.1 option 2).
//
// Speaks the packages/contracts wire protocol directly:
//   POST /api/auth/websocket-ticket (bearer) -> { ticket }
//   WS   /ws?wsTicket=<ticket>
//   JSON frames: { _tag: "Request", id, tag, payload, headers: [] }
//                -> { _tag: "Exit", requestId, exit } / { _tag: "Chunk", ... }
//
// Verified against t3@0.0.33. The contract is NOT stable upstream — if frames
// stop parsing after a version bump, diff packages/contracts in the t3 repo.
//
// Subcommands (all print a single JSON object on stdout):
//   probe                                  server reachability + config
//   ensure-project --cwd PATH --title T    find-or-create project by workspaceRoot
//   create-thread  --project-id ID --title T --instance I --model M
//                  [--runtime-mode MODE] [--branch B] [--worktree-path P]
//                                          thread.create only — starts NO turn
//   start-turn     --cwd PATH --title T --instance I --model M
//                  --branch B --base-branch B --spec-file F
//                  [--runtime-mode MODE] [--project-title T] [--start-from-origin]
//                                          full dispatch: ensure project +
//                                          bootstrap createThread + prepareWorktree
//                                          + first turn (spec as prompt)
//   snapshot                               orchestration shell snapshot (projects+threads)
//   dispatch --json JSON                   raw ClientOrchestrationCommand passthrough
//
// Env: T3_WS_URL (default http://127.0.0.1:3773), T3CODE_THREADS_TOKEN (bearer).

import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

const HTTP_URL = (process.env.T3_WS_URL ?? "http://127.0.0.1:3773").replace(/\/$/, "");
const TOKEN = process.env.T3CODE_THREADS_TOKEN;
const REQUEST_TIMEOUT_MS = 30_000;

function fail(msg) {
  console.error(`ws-client: ${msg}`);
  process.exit(1);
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

async function getTicket() {
  if (!TOKEN) fail("T3CODE_THREADS_TOKEN not set (mint with: t3-serve.sh token)");
  const res = await fetch(`${HTTP_URL}/api/auth/websocket-ticket`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}` },
  });
  if (!res.ok) fail(`websocket-ticket exchange failed: HTTP ${res.status} ${await res.text().catch(() => "")}`);
  const body = await res.json();
  if (!body.ticket) fail("no ticket in websocket-ticket response");
  return body.ticket;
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
    const socket = new WebSocket(wsUrl.toString());
    await new Promise((resolve, reject) => {
      socket.addEventListener("open", resolve, { once: true });
      socket.addEventListener("error", () => reject(new Error(`failed to open ${wsUrl}`)), { once: true });
    });
    return new T3Socket(socket);
  }

  onMessage(raw) {
    let msg;
    try { msg = JSON.parse(raw); } catch { return; }
    const id = msg.requestId ?? msg.id;
    const p = this.pending.get(String(id));
    if (!p) return;
    if (msg._tag === "Chunk") {
      p.chunks.push(msg.values ?? msg.value ?? msg);
      if (p.onChunk?.(msg) === "done") {
        this.pending.delete(String(id));
        p.resolve({ chunks: p.chunks });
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

async function dispatch(t3, command) {
  const res = await t3.request("orchestration.dispatchCommand", command);
  return res.value;
}

// Shell snapshot arrives as the first chunk of the subscribeShell stream.
async function shellSnapshot(t3) {
  let snapshot;
  await t3.request("orchestration.subscribeShell", {}, {
    onChunk: (msg) => {
      const items = Array.isArray(msg.values) ? msg.values : [msg.value ?? msg];
      for (const item of items) {
        const candidate = item?.snapshot ?? (item?.kind === "snapshot" ? item.snapshot : undefined) ?? item;
        if (candidate && (candidate.projects || candidate.threads)) { snapshot = candidate; return "done"; }
      }
      return undefined;
    },
    timeoutMs: 15_000,
  }).catch((e) => { if (!snapshot) throw e; });
  if (!snapshot) fail("no shell snapshot received");
  return snapshot;
}

async function ensureProject(t3, cwd, title) {
  const snap = await shellSnapshot(t3);
  const projects = Array.isArray(snap.projects) ? snap.projects : [];
  const existing = projects.find((p) => p.workspaceRoot === cwd);
  if (existing) return { projectId: existing.projectId ?? existing.id, created: false };
  const projectId = cid("proj");
  await dispatch(t3, {
    type: "project.create",
    commandId: cid("cmd"),
    projectId,
    title: title ?? cwd.split("/").filter(Boolean).pop(),
    workspaceRoot: cwd,
    createdAt: now(),
  });
  return { projectId, created: true };
}

async function main() {
  const [cmd, ...rest] = process.argv.slice(2);
  const args = parseArgs(rest);
  const t3 = await T3Socket.connect();
  try {
    switch (cmd) {
      case "probe": {
        const res = await t3.request("server.getConfig", {});
        console.log(JSON.stringify({ ok: true, config: res.value }));
        break;
      }
      case "snapshot": {
        const snap = await shellSnapshot(t3);
        console.log(JSON.stringify(snap));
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
          commandId: cid("cmd"),
          threadId,
          projectId: args["project-id"],
          title: args.title,
          modelSelection: { instanceId: args.instance, model: args.model },
          runtimeMode: args["runtime-mode"] ?? "approval-required",
          interactionMode: "default",
          branch: args.branch ?? null,
          worktreePath: args["worktree-path"] ?? null,
          createdAt: now(),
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
        const createdAt = now();
        const modelSelection = { instanceId: args.instance, model: args.model };
        const runtimeMode = args["runtime-mode"] ?? "approval-required";
        const result = await dispatch(t3, {
          type: "thread.turn.start",
          commandId: cid("cmd"),
          threadId,
          message: { messageId: cid("msg"), role: "user", text: spec, attachments: [] },
          modelSelection,
          runtimeMode,
          interactionMode: "default",
          createdAt,
          bootstrap: {
            createThread: {
              projectId,
              title: args.title,
              modelSelection,
              runtimeMode,
              interactionMode: "default",
              branch: args.branch,
              worktreePath: null, // filled in by prepareWorktree server-side
              createdAt,
            },
            prepareWorktree: {
              projectCwd: args.cwd,
              baseBranch: args["base-branch"],
              branch: args.branch,
              startFromOrigin: args["start-from-origin"] === true,
            },
          },
        });
        // Read back the worktree path T3 chose — the ledger records reality,
        // never a computed convention (§3.1). Also surface provider-session
        // state so a provider-layer failure is never reported as a clean launch.
        let worktreePath = null;
        let session = null;
        for (let i = 0; i < 20 && worktreePath === null; i++) {
          await new Promise((r) => setTimeout(r, 1000));
          const snap = await shellSnapshot(t3);
          const thread = (snap.threads ?? []).find((th) => (th.threadId ?? th.id) === threadId);
          worktreePath = thread?.worktreePath ?? null;
          session = thread?.session ?? null;
        }
        console.log(JSON.stringify({
          threadId,
          sequence: result.sequence,
          worktreePath,
          sessionStatus: session?.status ?? null,
          sessionError: session?.lastError ?? null,
        }));
        break;
      }
      case "dispatch": {
        if (!args.json) fail("--json required");
        console.log(JSON.stringify(await dispatch(t3, JSON.parse(args.json))));
        break;
      }
      default:
        fail(`unknown subcommand: ${cmd ?? "(none)"} (probe|snapshot|ensure-project|create-thread|start-turn|dispatch)`);
    }
  } finally {
    t3.close();
  }
}

main().catch((e) => fail(e.message));
