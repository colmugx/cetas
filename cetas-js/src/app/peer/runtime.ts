/**
 * runtime.ts — the JS host's M7 runtime: private registry, same-user local
 * transport, discovery, bounded messaging, and inbox state machine.
 *
 * It owns no Agent, Session journal, approval, or model. The host injects a
 * `deliver` callback (its session scheduler) and, when it composed the
 * subagent surface, a bounded `delegate` runner. ACP, Web, Run, and Memoh never
 * construct it.
 *
 * Same-user protection on Unix is layered: the private directory (0700), the
 * socket (0600), the owner/mode check on both ends, and — through `kernel.ts` —
 * OS peer credentials on every accepted and every dialed connection, plus a
 * `flock(2)` owner lease whose descriptor lives as long as the endpoint. A
 * runtime that cannot obtain those kernel guarantees refuses to publish an
 * endpoint at all, so the transport never degrades to filesystem checks alone.
 */

import { createConnection, createServer, type Server, type Socket } from "node:net";
import { createHash, randomUUID } from "node:crypto";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  PeerKernelUnavailableError,
  PeerLeaseHeldError,
  acquireKernelLease,
  currentUID,
  ensurePeerKernel,
  peerUID,
  releaseKernelLease,
  socketDescriptor,
} from "./kernel.ts";
import {
  PEER_HOLD_HOPS,
  PEER_MAX_FRAME_BYTES,
  PEER_PROTOCOL,
  decodeAck,
  decodeDescriptor,
  decodeMessage,
  decodeReply,
  encodeAck,
  encodeDescriptor,
  encodeIdleNotice,
  encodeMessage,
  encodeReply,
  decodeIdleNotice,
  peerEnvelope,
  type PeerAckStatus,
  type PeerCapability,
  type PeerDescriptor,
  type PeerIdleNotice,
  type PeerMessage,
  type PeerReply,
  type PeerSurface,
} from "./protocol.ts";

export interface PeerPolicy {
  inbound: "accept" | "hold" | "refuse";
  maxInbox: number;
  /**
   * Bound on one-way mail parked for explicit local release. The hold queue is
   * separate from the session inbox: the local human drains it, the Agent
   * never does.
   */
  maxHold: number;
  senderBurst: number;
  senderWindowMs: number;
  /**
   * Bound on concurrent one-shot idle subscriptions. Each one holds a
   * connection open until this session goes idle, so a peer cannot park an
   * unbounded set of waiters on one target.
   */
  maxIdleNotices: number;
  /**
   * How long a subscription admitted into an apparently idle session waits
   * before it accepts that observation. It covers the window in which the
   * host's own delivery is starting the turn that will handle the mail.
   */
  idleSettleMs: number;
  delegate: boolean;
}

export function defaultPolicy(): PeerPolicy {
  return {
    inbound: "accept",
    maxInbox: 50,
    maxHold: 50,
    senderBurst: 20,
    senderWindowMs: 60_000,
    maxIdleNotices: 8,
    idleSettleMs: 150,
    delegate: false,
  };
}

/** The longest deadline the codec admits, and the default for a request that omits one. */
const DEFAULT_REQUEST_DEADLINE_MS = 600_000;
/** Bound on reading one request frame, before its message deadline is known. */
const DEFAULT_FRAME_TIMEOUT_MS = 10_000;
/** Slack past a requested deadline so the terminal reply can still be written. */
const REPLY_GRACE_MS = 5_000;
/**
 * Slack a subscriber allows past its own deadline for the notice to arrive.
 * The target starts its bound when the ack is written, so the two deadlines
 * differ by one round trip.
 */
const IDLE_NOTICE_GRACE_MS = 2_000;

export interface DelegateBudget {
  timeoutMs: number;
  maxTools: number;
  maxOutputChars: number;
}

export function defaultDelegateBudget(): DelegateBudget {
  return { timeoutMs: DEFAULT_REQUEST_DEADLINE_MS, maxTools: 8, maxOutputChars: 16_384 };
}

/**
 * One message parked for explicit local release. Host-side view only: the wire
 * frame is unchanged, and `text` is a bounded preview so a terminal row stays
 * one line. The full text is what release delivers.
 */
export interface HeldMail {
  messageId: string;
  fromSession: string;
  fromName: string;
  fromSurface: PeerSurface;
  heldAtMs: number;
  reason: string;
  text: string;
}

/** Bound on the preview a held-mail listing keeps per message. */
const HELD_PREVIEW_CHARS = 500;

interface HeldEntry {
  message: PeerMessage;
  envelope: string;
  heldAtMs: number;
  reason: string;
}

/** One admission verdict: the wire ack plus whether the host delivers now. */
interface Admission {
  ack: { status: PeerAckStatus; detail: string };
  deliver: boolean;
}

export interface PeerRuntimeOptions {
  dir: string;
  sessionId: string;
  cwd: string;
  model: string;
  permissionMode: string;
  name?: string;
  surface?: PeerSurface;
  startedAtMs?: number;
  policy?: PeerPolicy;
  /** Bound on reading one request frame; a message deadline never shortens it. */
  frameTimeoutMs?: number;
  /** Hand an accepted lower-trust envelope to the host's session scheduler. */
  deliver?: (message: PeerMessage, envelope: string) => boolean;
  /** Run one locally authorized delegated task and return its summary. */
  delegate?: (message: PeerMessage, budget: DelegateBudget) => Promise<string>;
  /** Deliver a live turn/transcript event broadcast by a co-occupant of the same session. */
  onSessionEvent?: (event: Record<string, unknown>) => void;
}

const IS_WINDOWS = process.platform === "win32";

function endpointFor(dir: string, sessionId: string): string {
  if (IS_WINDOWS) {
    const digest = createHash("sha256").update(path.resolve(dir).toLowerCase()).digest("hex").slice(0, 8);
    return `pipe:\\\\.\\pipe\\cetas-peer-${digest}-${sessionId}`;
  }
  return `uds:${path.join(dir, `${sessionId}.sock`)}`;
}

function transportPath(endpoint: string): string {
  return endpoint.startsWith("uds:") ? endpoint.slice(4) : endpoint.slice(5);
}

function ensurePrivateDir(dir: string): void {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const info = fs.lstatSync(dir);
  if (!info.isDirectory() || info.isSymbolicLink()) throw new Error(`peer directory must be a real directory: ${dir}`);
  if (IS_WINDOWS) return;
  const uid = process.getuid?.();
  if ((info.mode & 0o777) !== 0o700 || (uid !== undefined && info.uid !== uid)) {
    throw new Error("peer directory must be owned by the current user with mode 0700");
  }
}

function ownedByCurrentUser(info: fs.Stats): boolean {
  if (IS_WINDOWS) return true;
  const uid = process.getuid?.();
  return uid === undefined || info.uid === uid;
}

/**
 * Prove the process at the other end of `socket` is this OS user.
 *
 * It runs before a single byte is read or written. A connection whose
 * credentials cannot be read, or whose uid differs, is closed with nothing
 * exchanged — never admitted on the strength of a file mode alone.
 */
function requireSameUser(socket: Socket, role: "server" | "client"): void {
  const fd = socketDescriptor(socket);
  if (fd === undefined) {
    throw new PeerKernelUnavailableError(`cannot read the ${role} socket descriptor`);
  }
  const peer = peerUID(fd);
  const self = currentUID();
  if (peer !== self) throw new Error(`${role} uid ${peer} is not this user (${self})`);
}

/**
 * Dial one endpoint and authenticate the listener before writing anything.
 * Every outbound frame travels over a connection verified here.
 */
export async function connectEndpoint(endpoint: string, timeoutMs: number): Promise<Socket> {
  await ensurePeerKernel();
  const target = transportPath(endpoint);
  if (!IS_WINDOWS) {
    const info = fs.lstatSync(target);
    if (!info.isSocket() || (info.mode & 0o777) !== 0o600 || !ownedByCurrentUser(info)) {
      throw new Error("peer endpoint must be an owned socket with mode 0600");
    }
  }
  const socket = await new Promise<Socket>((resolve, reject) => {
    const opened = createConnection(target);
    const timer = setTimeout(() => {
      opened.destroy();
      reject(new Error("peer endpoint did not answer"));
    }, timeoutMs);
    opened.once("connect", () => {
      clearTimeout(timer);
      resolve(opened);
    });
    opened.once("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
  });
  try {
    requireSameUser(socket, "server");
  } catch (error) {
    socket.destroy();
    throw error;
  }
  return socket;
}

/**
 * Probe one endpoint: only a same-user connection that answers proves live.
 * Any failure — unreachable, foreign owner, unreadable credentials — is "not a
 * peer", so discovery never lists an endpoint it could not authenticate.
 */
export async function probeEndpoint(endpoint: string, timeoutMs = 400): Promise<boolean> {
  try {
    const socket = await connectEndpoint(endpoint, timeoutMs);
    socket.destroy();
    return true;
  } catch {
    return false;
  }
}

interface PendingInbound {
  resolve: (reply: PeerReply) => void;
}

export class PeerRuntime {
  readonly dir: string;
  readonly descriptor: PeerDescriptor;
  private readonly policy: PeerPolicy;
  private readonly frameTimeoutMs: number;
  private readonly deliverFn?: PeerRuntimeOptions["deliver"];
  private readonly delegateFn?: PeerRuntimeOptions["delegate"];
  private readonly onSessionEventFn?: PeerRuntimeOptions["onSessionEvent"];
  private server?: Server;
  private leaseFd?: number;
  private occServer?: Server;
  private occLeaseFd?: number;
  private occKey?: string;
  private syncQueue: Promise<void> = Promise.resolve();
  private standbyTimer?: ReturnType<typeof setInterval>;
  private closed = false;
  private inboxDepth = 0;
  private readonly seen = new Map<string, number>();
  private readonly senderLog = new Map<string, number[]>();
  private readonly pending = new Map<string, PendingInbound>();
  /** One-way mail parked for an explicit local release, oldest first. */
  private readonly held = new Map<string, HeldEntry>();
  /** Waiting one-shot idle subscriptions, resolved at the next idle boundary. */
  private readonly idleWaiters = new Set<(idle: boolean) => void>();
  /** Live subscriptions counted against `policy.maxIdleNotices`. */
  private idleNotices = 0;

  private constructor(opts: PeerRuntimeOptions, descriptor: PeerDescriptor) {
    this.dir = opts.dir;
    this.descriptor = descriptor;
    this.policy = { ...defaultPolicy(), ...(opts.policy ?? {}) };
    this.frameTimeoutMs = opts.frameTimeoutMs ?? DEFAULT_FRAME_TIMEOUT_MS;
    this.deliverFn = opts.deliver;
    this.delegateFn = opts.delegate;
    this.onSessionEventFn = opts.onSessionEvent;
  }

  static async start(opts: PeerRuntimeOptions): Promise<PeerRuntime> {
    return PeerRuntime.startInternal(opts, false);
  }

  /**
   * Join `opts.sessionId` in symmetric same-session full-duplex mode.
   * When another Cetas instance already holds the session lease, this instance
   * starts immediately with full outbound peer capabilities and promotes itself
   * to own the lease and listener as soon as earlier occupants leave, so the
   * session endpoint is only released when all Cetas instances leave.
   */
  static async startShared(opts: PeerRuntimeOptions): Promise<PeerRuntime> {
    return PeerRuntime.startInternal(opts, true);
  }

  private static async startInternal(opts: PeerRuntimeOptions, shared: boolean): Promise<PeerRuntime> {
    await ensurePeerKernel();
    ensurePrivateDir(opts.dir);
    const endpoint = endpointFor(opts.dir, opts.sessionId);
    const leasePath = path.join(opts.dir, `${opts.sessionId}.lock`);
    const runtime = new PeerRuntime(opts, {
      protocol: PEER_PROTOCOL,
      session_id: opts.sessionId,
      name: opts.name ?? `${opts.surface ?? "cetas-js"}-${opts.sessionId}`.slice(0, 64),
      surface: opts.surface ?? "cetas-js",
      pid: process.pid,
      cwd: opts.cwd,
      model: opts.model,
      permission_mode: opts.permissionMode,
      busy: false,
      endpoint,
      started_at_ms: opts.startedAtMs ?? Date.now(),
      capabilities: capabilitiesFor(opts),
    });
    if (shared) {
      await runtime.bindOccupantListener();
    }
    let leaseFd: number | undefined;
    try {
      leaseFd = acquireKernelLease(leasePath);
      if (await probeEndpoint(endpoint)) {
        releaseKernelLease(leaseFd);
        leaseFd = undefined;
        throw new PeerLeaseHeldError("peer owner lease is already held");
      }
    } catch (error) {
      if (shared && error instanceof PeerLeaseHeldError) {
        runtime.startStandbyPromotion(leasePath);
        return runtime;
      }
      throw error;
    }
    runtime.leaseFd = leaseFd;
    try {
      await runtime.listen();
      await runtime.publish();
    } catch (error) {
      await runtime.abandon();
      throw error;
    }
    return runtime;
  }

  private startStandbyPromotion(leasePath: string): void {
    let promoting = false;
    const timer = setInterval(() => {
      if (this.closed || this.leaseFd !== undefined || promoting) return;
      promoting = true;
      void (async () => {
        let fd: number | undefined;
        try {
          fd = acquireKernelLease(leasePath);
          if (this.closed || (await probeEndpoint(this.descriptor.endpoint))) {
            releaseKernelLease(fd);
            return;
          }
          this.leaseFd = fd;
          this.descriptor.pid = process.pid;
          await this.listen();
          await this.publish();
          if (this.standbyTimer !== undefined) {
            clearInterval(this.standbyTimer);
            this.standbyTimer = undefined;
          }
        } catch {
          if (fd !== undefined && this.leaseFd !== fd) {
            releaseKernelLease(fd);
          }
        } finally {
          promoting = false;
        }
      })();
    }, 100);
    timer.unref?.();
    this.standbyTimer = timer;
  }

  /**
   * Undo a failed start: close the listener and drop the lease this instance
   * took. The socket path and descriptor are left alone — they may belong to a
   * live peer that won the race, and deleting them would blind it. The lease
   * file stays too: it carries no state, and a live owner's kernel lock must
   * not be unlinked out from under it.
   */
  private async bindOccupantListener(): Promise<void> {
    const baseKey = `${this.descriptor.session_id}.p${process.pid}`;
    let occKey = baseKey;
    let leaseFd: number | undefined;
    for (let slot = 1; slot <= 16; slot++) {
      const candidate = slot === 1 ? baseKey : `${baseKey}-${slot}`;
      const occEndpoint = endpointFor(this.dir, candidate);
      const occLeasePath = path.join(this.dir, `${candidate}.lock`);
      try {
        const fd = acquireKernelLease(occLeasePath);
        if (await probeEndpoint(occEndpoint)) {
          releaseKernelLease(fd);
          continue;
        }
        leaseFd = fd;
        occKey = candidate;
        break;
      } catch {
        continue;
      }
    }
    if (leaseFd === undefined) return;
    const endpoint = transportPath(endpointFor(this.dir, occKey));
    if (!IS_WINDOWS) {
      try {
        if (fs.lstatSync(endpoint).isSocket()) fs.unlinkSync(endpoint);
      } catch {
        // No stale socket.
      }
    }
    const server = createServer((socket) => void this.handle(socket));
    try {
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(endpoint, () => {
          server.removeListener("error", reject);
          resolve();
        });
      });
      if (!IS_WINDOWS) fs.chmodSync(endpoint, 0o600);
    } catch {
      server.close();
      releaseKernelLease(leaseFd);
      return;
    }
    this.occServer = server;
    this.occLeaseFd = leaseFd;
    this.occKey = occKey;
  }

  private async closeOccupantListener(): Promise<void> {
    const occServer = this.occServer;
    this.occServer = undefined;
    await new Promise<void>((resolve) => {
      if (!occServer) return resolve();
      occServer.close(() => resolve());
    });
    const occKey = this.occKey;
    this.occKey = undefined;
    if (this.occLeaseFd !== undefined) {
      if (occKey) {
        try {
          const full = path.join(this.dir, `${occKey}.sock`);
          const info = fs.lstatSync(full);
          if (!info.isSymbolicLink() && ownedByCurrentUser(info)) fs.unlinkSync(full);
        } catch {
          // Already gone.
        }
      }
      releaseKernelLease(this.occLeaseFd);
      this.occLeaseFd = undefined;
      if (occKey) {
        try {
          fs.unlinkSync(path.join(this.dir, `${occKey}.lock`));
        } catch {
          // Already gone.
        }
      }
    }
  }

  /**
   * Broadcast one live turn/transcript event to all other Cetas processes
   * currently occupying the same session. Delivery is serialized in FIFO order
   * so streaming text/reasoning deltas never reorder across co-occupants.
   */
  broadcastSessionEvent(event: Record<string, unknown>): void {
    if (this.closed) return;
    const frame = JSON.stringify({
      type: "peer.sync",
      protocol: PEER_PROTOCOL,
      session_id: this.descriptor.session_id,
      from_pid: process.pid,
      from_occupant: this.occKey ?? "",
      from_surface: this.descriptor.surface,
      event,
    });
    this.syncQueue = this.syncQueue
      .then(() => this.deliverSyncFrame(frame))
      .catch(() => undefined);
  }

  private async deliverSyncFrame(frame: string): Promise<void> {
    if (this.closed) return;
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(this.dir, { withFileTypes: true });
    } catch {
      return;
    }
    const prefix = `${this.descriptor.session_id}.p`;
    const selfLock = this.occKey ? `${this.occKey}.lock` : "";
    for (const entry of entries) {
      const name = entry.name;
      if (!name.startsWith(prefix) || !name.endsWith(".lock")) continue;
      if (name === selfLock) continue;
      const occKey = name.slice(0, -".lock".length);
      const endpoint = endpointFor(this.dir, occKey);
      try {
        const socket = await connectEndpoint(endpoint, 400);
        await new Promise<void>((resolve) => {
          socket.write(`${frame}\n`, () => {
            socket.end(() => {
              socket.destroy();
              resolve();
            });
          });
        });
      } catch {
        // Stale or unreachable occupant socket.
      }
    }
  }

  private async abandon(): Promise<void> {
    this.closed = true;
    await this.closeOccupantListener();
    const server = this.server;
    this.server = undefined;
    await new Promise<void>((resolve) => {
      if (!server) return resolve();
      server.close(() => resolve());
    });
    if (this.leaseFd !== undefined) {
      releaseKernelLease(this.leaseFd);
      this.leaseFd = undefined;
    }
  }

  private async listen(): Promise<void> {
    const endpoint = transportPath(this.descriptor.endpoint);
    if (!IS_WINDOWS) {
      try {
        if (fs.lstatSync(endpoint).isSocket()) fs.unlinkSync(endpoint);
      } catch {
        // No stale socket.
      }
    }
    this.server = createServer((socket) => void this.handle(socket));
    await new Promise<void>((resolve, reject) => {
      this.server!.once("error", reject);
      this.server!.listen(endpoint, () => {
        this.server!.removeListener("error", reject);
        resolve();
      });
    });
    if (!IS_WINDOWS) fs.chmodSync(endpoint, 0o600);
  }

  private async publish(): Promise<void> {
    const target = path.join(this.dir, `${this.descriptor.session_id}.json`);
    const temp = path.join(this.dir, `.${this.descriptor.session_id}.json.${randomUUID()}`);
    const line = `${encodeDescriptor(this.descriptor)}\n`;
    fs.writeFileSync(temp, line, { mode: 0o600 });
    fs.renameSync(temp, target);
  }

  /**
   * Republish presence and resolve idle subscriptions. The host calls this at
   * turn boundaries, so both discovery and a waiting subscriber see this
   * session's own activity report instead of a guess from another process.
   */
  async setBusy(busy: boolean): Promise<void> {
    if (this.closed || this.descriptor.busy === busy) return;
    this.descriptor.busy = busy;
    if (!busy) this.resolveIdleWaiters(true);
    if (this.leaseFd !== undefined) {
      await this.publish();
    }
  }

  /** Resolve every waiter; `idle` false means "the endpoint is going away". */
  private resolveIdleWaiters(idle: boolean): void {
    for (const waiter of [...this.idleWaiters]) {
      this.idleWaiters.delete(waiter);
      waiter(idle);
    }
  }

  async list(): Promise<PeerDescriptor[]> {
    const entries = fs.readdirSync(this.dir, { withFileTypes: true });
    const peers: PeerDescriptor[] = [];
    for (const entry of entries) {
      const name = entry.name;
      if (!entry.isFile() || !name.endsWith(".json") || name.startsWith(".")) continue;
      const sessionId = name.slice(0, -".json".length);
      if (sessionId === this.descriptor.session_id) continue;
      try {
        const peer = this.readDescriptor(sessionId);
        if (await probeEndpoint(peer.endpoint)) peers.push(peer);
      } catch {
        // Stale, foreign, or malformed entries are not peers; never repaired.
      }
    }
    return peers.sort((a, b) => a.started_at_ms - b.started_at_ms);
  }

  async inspect(sessionId: string): Promise<PeerDescriptor> {
    if (sessionId === this.descriptor.session_id) throw new Error("peer session not found");
    const peer = this.readDescriptor(sessionId);
    if (!(await probeEndpoint(peer.endpoint))) throw new Error("peer session not found");
    return peer;
  }

  private readDescriptor(sessionId: string): PeerDescriptor {
    const file = path.join(this.dir, `${sessionId}.json`);
    const info = fs.lstatSync(file);
    if (!info.isFile() || info.isSymbolicLink() || !ownedByCurrentUser(info)) {
      throw new Error("peer metadata must be a private owned file");
    }
    if (info.size > 64 * 1024) throw new Error("peer metadata is oversized");
    const peer = decodeDescriptor(fs.readFileSync(file, "utf8").trim());
    if (peer.session_id !== sessionId) throw new Error("peer metadata identity mismatch");
    if (peer.endpoint !== endpointFor(this.dir, sessionId)) {
      throw new Error("peer endpoint does not belong to its registry entry");
    }
    return peer;
  }

  async send(target: PeerDescriptor, messageId: string, text: string): Promise<{ status: PeerAckStatus; detail: string }> {
    const message = this.outbound(target, "send", messageId, undefined, text, undefined);
    const { ack } = await this.exchange(target, message, 30_000);
    return { status: ack.status, detail: ack.detail };
  }

  /**
   * Deliver one-way text and ask for exactly one idle notice.
   *
   * The notice is read back on the connection this call opened, so no frame
   * field decides where the answer goes. A target that does not advertise
   * `notify_when_idle` is never asked for one.
   */
  async subscribe(
    target: PeerDescriptor,
    messageId: string,
    correlationId: string,
    text: string,
    timeoutMs: number,
  ): Promise<{ status: PeerAckStatus; detail: string; notice?: PeerIdleNotice }> {
    if (!target.capabilities.includes("notify_when_idle")) {
      throw new Error("target does not advertise notify_when_idle");
    }
    if (!/^[A-Za-z0-9_.:-]{1,128}$/.test(correlationId)) {
      throw new Error("a subscription needs a correlation id");
    }
    const message = this.outbound(target, "send", messageId, correlationId, text, timeoutMs, true);
    const { ack, notice } = await this.exchange(target, message, timeoutMs + IDLE_NOTICE_GRACE_MS);
    return { status: ack.status, detail: ack.detail, notice };
  }

  async ask(target: PeerDescriptor, correlationId: string, text: string, timeoutMs: number): Promise<PeerReply> {
    const message = this.outbound(target, "ask", newId("msg"), correlationId, text, timeoutMs);
    const { ack, reply } = await this.exchange(target, message, timeoutMs);
    // A held or refused request is never delivered, so waiting for its reply
    // would only burn the requester's deadline.
    if (ack.status !== "accepted") throw new Error(`${ack.status}: ${ack.detail}`);
    if (!reply) throw new Error("timeout: no correlated reply");
    return reply;
  }

  async delegate(target: PeerDescriptor, correlationId: string, task: string, timeoutMs: number): Promise<PeerReply> {
    if (!target.capabilities.includes("peer.delegate")) throw new Error("target does not advertise peer.delegate");
    const message = this.outbound(target, "delegate", newId("msg"), correlationId, task, timeoutMs);
    const { ack, reply } = await this.exchange(target, message, timeoutMs);
    if (ack.status !== "accepted") throw new Error(`${ack.status}: ${ack.detail}`);
    if (!reply) throw new Error("timeout: no correlated reply");
    return reply;
  }

  /** Resolve an inbound ask/delegate with the model's answer. */
  reply(correlationId: string, text: string, ok = true, code = "ok"): boolean {
    const pending = this.pending.get(correlationId);
    if (!pending) return false;
    this.pending.delete(correlationId);
    pending.resolve({
      type: "peer.reply",
      protocol: PEER_PROTOCOL,
      correlation_id: correlationId,
      from_session: this.descriptor.session_id,
      ok,
      code,
      text,
      hop_count: 1,
    });
    return true;
  }

  /**
   * Mail parked for an explicit local release, oldest first. Read-only: the
   * local human reads this and then releases or discards one entry.
   */
  heldMail(): HeldMail[] {
    return [...this.held.values()].map((entry) => ({
      messageId: entry.message.message_id,
      fromSession: entry.message.from_session,
      fromName: entry.message.from_name,
      fromSurface: entry.message.from_surface,
      heldAtMs: entry.heldAtMs,
      reason: entry.reason,
      text: truncate(entry.message.text, HELD_PREVIEW_CHARS),
    }));
  }

  /**
   * Hand one held message to the session.
   *
   * Local human only: this is deliberately absent from the model's `peer_*`
   * tool channel, so no prompt or peer frame can approve its own inbound mail.
   * Returns false when the id is no longer held or the session could not admit
   * it — the message then stays queued instead of being silently lost.
   */
  releaseHeld(messageId: string): boolean {
    if (this.closed) return false;
    const entry = this.held.get(messageId);
    if (entry === undefined) return false;
    const admitted = this.deliverFn?.(entry.message, entry.envelope) ?? false;
    if (!admitted) return false;
    this.held.delete(messageId);
    // Released mail is delivered exactly once: a retry of the same id now
    // deduplicates like any accepted message instead of re-entering the queue.
    this.seen.set(messageId, Date.now());
    return true;
  }

  /** Drop one held message without delivering it. Local human only. */
  discardHeld(messageId: string): boolean {
    if (!this.held.delete(messageId)) return false;
    // A human discard is terminal for that message id: a remote retry must not
    // quietly refill the queue after the decision.
    this.seen.set(messageId, Date.now());
    return true;
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    if (this.standbyTimer !== undefined) {
      clearInterval(this.standbyTimer);
      this.standbyTimer = undefined;
    }
    this.held.clear();
    // Waiting subscriptions end with the endpoint instead of holding their
    // connections for the rest of their deadlines.
    this.resolveIdleWaiters(false);
    for (const [id, pending] of this.pending) {
      this.pending.delete(id);
      pending.resolve({
        type: "peer.reply", protocol: PEER_PROTOCOL, correlation_id: id,
        from_session: this.descriptor.session_id, ok: false, code: "cancelled",
        text: "the target session closed", hop_count: 1,
      });
    }
    await this.closeOccupantListener();
    await new Promise<void>((resolve) => {
      if (!this.server) return resolve();
      this.server.close(() => resolve());
    });
    this.server = undefined;
    if (this.leaseFd !== undefined) {
      for (const file of [`${this.descriptor.session_id}.json`, `${this.descriptor.session_id}.sock`]) {
        try {
          const full = path.join(this.dir, file);
          const info = fs.lstatSync(full);
          if (!info.isSymbolicLink() && ownedByCurrentUser(info)) fs.unlinkSync(full);
        } catch {
          // Already gone.
        }
      }
      releaseKernelLease(this.leaseFd);
      this.leaseFd = undefined;
      try {
        fs.unlinkSync(path.join(this.dir, `${this.descriptor.session_id}.lock`));
      } catch {
        // Already gone.
      }
    }
  }

  private outbound(
    target: PeerDescriptor,
    kind: PeerMessage["kind"],
    messageId: string,
    correlationId: string | undefined,
    text: string,
    timeoutMs: number | undefined,
    notifyWhenIdle = false,
  ): PeerMessage {
    const message: PeerMessage = {
      type: "peer.message",
      protocol: PEER_PROTOCOL,
      message_id: messageId,
      kind,
      from_session: this.descriptor.session_id,
      from_name: this.descriptor.name,
      from_surface: this.descriptor.surface,
      from_cwd: this.descriptor.cwd,
      // Advisory only: the target answers on the authenticated request
      // connection, never by dialing a frame-supplied address.
      reply_endpoint: this.descriptor.endpoint,
      // Only an explicit subscription asks for a notice; a plain send asks for
      // nothing and the target answers with its ack alone.
      notify_when_idle: notifyWhenIdle,
      hop_count: 1,
      text,
    };
    if (correlationId) message.correlation_id = correlationId;
    if (timeoutMs !== undefined) message.timeout_ms = timeoutMs;
    return message;
  }

  private async exchange(
    target: PeerDescriptor,
    message: PeerMessage,
    timeoutMs: number,
  ): Promise<{
    ack: { status: PeerAckStatus; detail: string };
    reply?: PeerReply;
    notice?: PeerIdleNotice;
  }> {
    if (message.from_session === target.session_id) throw new Error("self delivery is refused");
    if (target.endpoint !== endpointFor(this.dir, target.session_id)) {
      throw new Error("target endpoint is not the registry endpoint");
    }
    const line = encodeMessage(message);
    const socket = await connectEndpoint(target.endpoint, timeoutMs);
    try {
      socket.write(`${line}\n`);
      const reader = lineReader(socket, timeoutMs);
      const ack = decodeAck(await reader.next());
      if (ack.message_id !== message.message_id) throw new Error("acknowledgement does not match the request");
      if (message.kind === "send") {
        if (message.notify_when_idle !== true || ack.status !== "accepted") return { ack };
        // One notice, or none before the deadline. A target that closes
        // without writing is a truthful "not notified", not a protocol error.
        let notice: PeerIdleNotice;
        try {
          notice = decodeIdleNotice(await reader.next());
        } catch {
          return { ack };
        }
        if (
          notice.message_id !== message.message_id ||
          notice.correlation_id !== message.correlation_id ||
          notice.from_session !== target.session_id
        ) {
          throw new Error("idle notice does not answer this subscription");
        }
        return { ack, notice };
      }
      if (ack.status !== "accepted") return { ack };
      const reply = decodeReply(await reader.next());
      if (reply.correlation_id !== message.correlation_id) throw new Error("reply correlation does not match");
      return { ack, reply };
    } finally {
      socket.destroy();
    }
  }

  private async handle(socket: Socket): Promise<void> {
    // Authenticate before reading: a connection that cannot prove it belongs to
    // this OS user is closed without a single byte, not even a refusal frame.
    try {
      requireSameUser(socket, "client");
    } catch {
      socket.destroy();
      return;
    }
    const reader = lineReader(socket, this.frameTimeoutMs);
    let rawLine: string;
    try {
      rawLine = await reader.next();
    } catch (error) {
      socket.write(ackLine("unknown", "refused", String(error).slice(0, 64)));
      socket.destroy();
      return;
    }
    const syncEvent = this.decodeSyncFrame(rawLine);
    if (syncEvent !== undefined) {
      if (syncEvent !== null) {
        try {
          this.onSessionEventFn?.(syncEvent);
        } catch {
          // Observer callback failures must not break the peer listener.
        }
      }
      socket.destroy();
      return;
    }
    let message: PeerMessage;
    try {
      message = decodeMessage(rawLine);
    } catch (error) {
      socket.write(ackLine("unknown", "refused", String(error).slice(0, 64)));
      socket.destroy();
      return;
    }
    // Once the frame is decoded the exchange belongs to the requester's
    // deadline, never to the frame-read bound that guards an idle peer.
    reader.rearm(this.requestDeadlineMs(message) + REPLY_GRACE_MS);
    const admission = this.admit(message);
    if (!admission.deliver) {
      socket.write(ackLine(message.message_id, admission.ack.status, admission.ack.detail));
      // Held mail is acknowledged and never delivered, so answer the request
      // now instead of leaving the requester to wait out its own deadline.
      // A held request is terminal: the local human may read it, but the
      // requester has already been told it was not delivered.
      if (admission.ack.status === "held" && message.kind !== "send") {
        socket.write(replyLine({
          type: "peer.reply", protocol: PEER_PROTOCOL, correlation_id: message.correlation_id!,
          from_session: this.descriptor.session_id, ok: false, code: "held",
          text: admission.ack.detail, hop_count: message.hop_count,
        }));
      }
      socket.destroy();
      return;
    }
    const envelope = peerEnvelope(message, message.from_name);
    if (message.kind === "send") {
      // The transport ack reports admission, not intent: a one-way message the
      // host could not take is backpressure, and stays retryable.
      const admitted = this.deliverFn?.(message, envelope) ?? false;
      this.inboxDepth = Math.max(0, this.inboxDepth - 1);
      if (!admitted) {
        this.seen.delete(message.message_id);
        if (message.notify_when_idle === true) this.releaseIdleNotice();
      }
      socket.write(ackLine(message.message_id, admitted ? "accepted" : "backpressure",
        admitted ? "" : "target session could not admit the message"));
      if (admitted && message.notify_when_idle === true) {
        // A subscription is answered on this connection only: the notice is
        // written here, never dialed back to an address the frame supplied.
        await this.serveIdleNotice(socket, message);
        return;
      }
      socket.destroy();
      return;
    }
    // The ack goes out first: a correlated requester may then wait on the
    // reply for exactly the deadline it asked for.
    socket.write(ackLine(message.message_id, "accepted", ""));
    if (message.kind === "delegate") await this.serveDelegate(socket, message, envelope);
    else await this.serveAsk(socket, message, envelope);
  }

  /**
   * The deadline the requester asked for. A plain `send` has none (the frame
   * read bound applies), but a subscription states its own and that bound — not
   * the idle-connection timer — governs the notice connection.
   */
  private decodeSyncFrame(rawLine: string): Record<string, unknown> | null | undefined {
    let parsed: unknown;
    try {
      parsed = JSON.parse(rawLine);
    } catch {
      return undefined;
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return undefined;
    const frame = parsed as Record<string, unknown>;
    if (frame.type !== "peer.sync") return undefined;
    if (frame.protocol !== PEER_PROTOCOL) return null;
    if (frame.session_id !== this.descriptor.session_id) return null;
    if (
      typeof frame.from_occupant === "string" &&
      frame.from_occupant.length > 0 &&
      this.occKey !== undefined &&
      frame.from_occupant === this.occKey
    ) {
      return null;
    }
    if (
      (!frame.from_occupant || frame.from_occupant === "") &&
      this.occKey === undefined &&
      frame.from_pid === process.pid
    ) {
      return null;
    }
    const event = frame.event;
    if (typeof event !== "object" || event === null || Array.isArray(event)) return null;
    return event as Record<string, unknown>;
  }

  private requestDeadlineMs(message: PeerMessage): number {
    if (message.kind === "send") {
      if (message.notify_when_idle === true && message.timeout_ms !== undefined) {
        return message.timeout_ms + REPLY_GRACE_MS;
      }
      return this.frameTimeoutMs;
    }
    return message.timeout_ms ?? DEFAULT_REQUEST_DEADLINE_MS;
  }

  private admit(message: PeerMessage): Admission {
    const stop = (status: PeerAckStatus, detail: string): Admission =>
      ({ ack: { status, detail }, deliver: false });
    if (message.from_session === this.descriptor.session_id) return stop("refused", "self-delivery");
    if (this.policy.inbound === "refuse") return stop("refused", "cross-session inbound is refused");
    if (this.policy.inbound === "hold") {
      return this.park(message, "cross-session inbound is held for local release");
    }
    if (message.hop_count > PEER_HOLD_HOPS) {
      return this.park(message, "hop budget requires local release");
    }
    if (message.kind === "delegate" && (!this.policy.delegate || !this.delegateFn)) {
      return stop("refused", "delegation is not enabled");
    }
    const now = Date.now();
    const seen = this.seen.get(message.message_id);
    if (seen !== undefined && now - seen < 10 * 60_000) return stop("duplicate", "message already accepted");
    // Correlation ids are the target's pending namespace: a second request
    // reusing one would silently orphan the first request's answer.
    if (message.kind === "ask" && this.pending.has(message.correlation_id!)) {
      return stop("refused", "correlation id is already pending");
    }
    const window = (this.senderLog.get(message.from_session) ?? []).filter((at) => now - at < this.policy.senderWindowMs);
    if (window.length >= this.policy.senderBurst) {
      this.senderLog.set(message.from_session, window);
      return stop("backpressure", "sender rate window is full");
    }
    if (this.inboxDepth >= this.policy.maxInbox) {
      this.senderLog.set(message.from_session, window);
      return stop("backpressure", "inbox is full");
    }
    // A subscription keeps one connection open until this session goes idle,
    // so it is budgeted like the inbox.
    if (message.notify_when_idle === true && this.idleNotices >= this.policy.maxIdleNotices) {
      this.senderLog.set(message.from_session, window);
      return stop("backpressure", "idle subscription budget is full");
    }
    if (this.seen.size > 512) {
      for (const [id, at] of this.seen) if (now - at > 10 * 60_000) this.seen.delete(id);
    }
    this.seen.set(message.message_id, now);
    this.senderLog.set(message.from_session, [...window, now]);
    this.inboxDepth++;
    if (message.notify_when_idle === true) this.idleNotices++;
    return { ack: { status: "accepted", detail: "" }, deliver: true };
  }

  /**
   * Park one message for an explicit local release instead of dropping it.
   *
   * Only one-way `send` mail is retained. A held correlated request is already
   * answered terminally on the wire (see `handle`), so its requester can never
   * receive a later answer; queueing it would promise the local human a
   * delivery the protocol cannot complete. The queue is bounded by `maxHold`
   * and by the same per-sender rate window as the inbox, so a peer cannot grow
   * it without bound.
   */
  private park(message: PeerMessage, reason: string): Admission {
    if (message.kind !== "send") {
      return {
        ack: { status: "held", detail: `${reason}; correlated requests are not queued` },
        deliver: false,
      };
    }
    const now = Date.now();
    const seen = this.seen.get(message.message_id);
    if (seen !== undefined && now - seen < 10 * 60_000) {
      return { ack: { status: "duplicate", detail: "message id was already handled" }, deliver: false };
    }
    if (this.held.has(message.message_id)) {
      return { ack: { status: "duplicate", detail: "message is already held" }, deliver: false };
    }
    const window = (this.senderLog.get(message.from_session) ?? [])
      .filter((at) => now - at < this.policy.senderWindowMs);
    if (window.length >= this.policy.senderBurst) {
      this.senderLog.set(message.from_session, window);
      return { ack: { status: "backpressure", detail: "sender rate window is full" }, deliver: false };
    }
    if (this.held.size >= this.policy.maxHold) {
      this.senderLog.set(message.from_session, window);
      return { ack: { status: "backpressure", detail: "hold queue is full" }, deliver: false };
    }
    this.senderLog.set(message.from_session, [...window, now]);
    this.held.set(message.message_id, {
      message,
      envelope: peerEnvelope(message, message.from_name),
      heldAtMs: now,
      reason,
    });
    return { ack: { status: "held", detail: reason }, deliver: false };
  }

  private releaseIdleNotice(): void {
    if (this.idleNotices > 0) this.idleNotices--;
  }

  /**
   * Answer one accepted `send` subscription on the connection the request
   * arrived on. Exactly one notice is written, never more: the subscription is
   * one-shot, it is bounded by the deadline the sender stated, and it ends when
   * the subscriber disconnects or this endpoint closes.
   *
   * Nothing here dials `reply_endpoint`. The notice can only travel back over
   * an already authenticated connection, so a frame cannot redirect it.
   */
  private async serveIdleNotice(socket: Socket, message: PeerMessage): Promise<void> {
    const deadlineMs = message.timeout_ms ?? DEFAULT_REQUEST_DEADLINE_MS;
    const waiter = this.idleWaiter(deadlineMs, () => socket.destroyed);
    const cancel = (): void => waiter.cancel();
    socket.once("close", cancel);
    socket.once("error", cancel);
    try {
      if (!(await waiter.promise)) return;
      const notice: PeerIdleNotice = {
        type: "peer.idle",
        protocol: PEER_PROTOCOL,
        message_id: message.message_id,
        correlation_id: message.correlation_id!,
        from_session: this.descriptor.session_id,
        idle_at_ms: Date.now(),
      };
      socket.write(`${encodeIdleNotice(notice)}\n`);
    } catch {
      // A notice that cannot be encoded or written is a closed subscription,
      // never a partially delivered one.
    } finally {
      socket.removeListener("close", cancel);
      socket.removeListener("error", cancel);
      this.releaseIdleNotice();
      socket.destroy();
    }
  }

  /**
   * One subscription's idle observation, bounded by `deadlineMs`.
   *
   * A subscription admitted between turns must not read the instant before the
   * mail's own turn starts as idleness, so the first observation waits out
   * `policy.idleSettleMs`. After that it resolves at the next idle boundary the
   * host reports, and gives up at the deadline.
   */
  private idleWaiter(
    deadlineMs: number,
    gone: () => boolean,
  ): { promise: Promise<boolean>; cancel: () => void } {
    let done = false;
    let settleTimer: ReturnType<typeof setTimeout> | undefined;
    let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
    let settle: (idle: boolean) => void = () => undefined;
    const promise = new Promise<boolean>((resolve) => {
      settle = resolve;
    });
    const finish = (idle: boolean): void => {
      if (done) return;
      done = true;
      if (settleTimer !== undefined) clearTimeout(settleTimer);
      if (deadlineTimer !== undefined) clearTimeout(deadlineTimer);
      this.idleWaiters.delete(onIdle);
      settle(idle);
    };
    const onIdle = (idle: boolean): void => finish(idle);
    settleTimer = setTimeout(() => {
      if (this.closed || gone()) return finish(false);
      if (!this.descriptor.busy) return finish(true);
      this.idleWaiters.add(onIdle);
    }, this.policy.idleSettleMs);
    deadlineTimer = setTimeout(() => finish(false), deadlineMs);
    return { promise, cancel: () => finish(false) };
  }

  private async serveAsk(socket: Socket, message: PeerMessage, envelope: string): Promise<void> {
    const timeoutMs = message.timeout_ms ?? DEFAULT_REQUEST_DEADLINE_MS;
    const reply = await new Promise<PeerReply>((resolve) => {
      this.pending.set(message.correlation_id!, { resolve });
      const timer = setTimeout(() => {
        if (this.pending.delete(message.correlation_id!)) {
          resolve({
            type: "peer.reply", protocol: PEER_PROTOCOL, correlation_id: message.correlation_id!,
            from_session: this.descriptor.session_id, ok: false, code: "timeout",
            text: "the target did not answer before the deadline", hop_count: message.hop_count,
          });
        }
      }, timeoutMs);
      const admitted = this.deliverFn?.(message, envelope) ?? false;
      if (!admitted) {
        clearTimeout(timer);
        this.pending.delete(message.correlation_id!);
        resolve({
          type: "peer.reply", protocol: PEER_PROTOCOL, correlation_id: message.correlation_id!,
          from_session: this.descriptor.session_id, ok: false, code: "backpressure",
          text: "target session could not admit the request", hop_count: message.hop_count,
        });
      }
      void timer;
    });
    this.inboxDepth = Math.max(0, this.inboxDepth - 1);
    socket.write(replyLine(reply));
    socket.destroy();
  }

  private async serveDelegate(socket: Socket, message: PeerMessage, envelope: string): Promise<void> {
    const budget = defaultDelegateBudget();
    if (message.timeout_ms) budget.timeoutMs = Math.min(budget.timeoutMs, message.timeout_ms);
    let reply: PeerReply;
    try {
      const timeout = new Promise<never>((_, reject) =>
        setTimeout(() => reject(new Error("delegate exceeded its budget")), budget.timeoutMs));
      const summary = await Promise.race([this.delegateFn!(message, budget), timeout]);
      reply = {
        type: "peer.reply", protocol: PEER_PROTOCOL, correlation_id: message.correlation_id!,
        from_session: this.descriptor.session_id, ok: true, code: "ok",
        text: truncate(summary, budget.maxOutputChars), hop_count: message.hop_count,
      };
    } catch (error) {
      reply = {
        type: "peer.reply", protocol: PEER_PROTOCOL, correlation_id: message.correlation_id!,
        from_session: this.descriptor.session_id, ok: false, code: "error",
        text: `delegated task failed: ${String(error)}`, hop_count: message.hop_count,
      };
    }
    this.inboxDepth = Math.max(0, this.inboxDepth - 1);
    socket.write(replyLine(reply));
    socket.destroy();
    void envelope;
  }
}

function ackLine(messageId: string, status: PeerAckStatus, detail: string): string {
  return `${encodeAck({ type: "peer.ack", protocol: PEER_PROTOCOL, message_id: messageId, status, detail })}\n`;
}

function replyLine(reply: PeerReply): string {
  return `${encodeReply(reply)}\n`;
}

function capabilitiesFor(opts: PeerRuntimeOptions): PeerCapability[] {
  // Every advertised capability is one this runtime actually honours.
  // `notify_when_idle` is real here: a `send` subscription is answered with
  // exactly one notice on the connection the request arrived on.
  const caps: PeerCapability[] = ["peer.send", "peer.ask", "notify_when_idle"];
  if (opts.delegate && opts.policy?.delegate) caps.push("peer.delegate");
  return caps;
}

function truncate(text: string, limit: number): string {
  if (Buffer.byteLength(text, "utf8") <= limit) return text;
  return `${Buffer.from(text, "utf8").subarray(0, limit).toString("utf8")}\n…(truncated)`;
}

let idSeq = 0;
export function newId(prefix: string): string {
  idSeq++;
  return `${prefix}_${Date.now()}_${idSeq}`;
}

interface LineReader {
  next(): Promise<string>;
  /** Replace the transport idle bound once the request deadline is known. */
  rearm(timeoutMs: number): void;
}

function lineReader(socket: Socket, timeoutMs: number): LineReader {
  let buffer = "";
  const lines: string[] = [];
  const waiters: Array<{ resolve: (line: string) => void; reject: (error: Error) => void }> = [];
  let failure: Error | undefined;
  const settle = (): void => {
    while (waiters.length > 0 && (lines.length > 0 || failure)) {
      const waiter = waiters.shift()!;
      if (lines.length > 0) waiter.resolve(lines.shift()!);
      else waiter.reject(failure!);
    }
  };
  socket.setEncoding("utf8");
  socket.on("data", (chunk: string) => {
    buffer += chunk;
    let index = buffer.indexOf("\n");
    while (index >= 0) {
      const line = buffer.slice(0, index);
      buffer = buffer.slice(index + 1);
      if (Buffer.byteLength(line, "utf8") > PEER_MAX_FRAME_BYTES) {
        failure = new Error("frame exceeds the 1 MiB limit");
        socket.destroy();
        break;
      }
      if (line.length > 0) lines.push(line);
      index = buffer.indexOf("\n");
    }
    if (Buffer.byteLength(buffer, "utf8") > PEER_MAX_FRAME_BYTES) {
      failure = new Error("frame exceeds the 1 MiB limit");
      socket.destroy();
    }
    settle();
  });
  socket.on("error", (error) => {
    failure = error;
    settle();
  });
  socket.on("close", () => {
    failure ??= new Error("peer connection closed");
    settle();
  });
  socket.on("timeout", () => {
    failure = new Error("timeout: peer connection timed out");
    socket.destroy();
  });
  socket.setTimeout(timeoutMs);
  return {
    next: () =>
      new Promise<string>((resolve, reject) => {
        if (lines.length > 0) return resolve(lines.shift()!);
        if (failure) return reject(failure);
        waiters.push({ resolve, reject });
      }),
    rearm: (next: number) => {
      if (failure || socket.destroyed) return;
      socket.setTimeout(next);
    },
  };
}

/** The directory this process publishes into: `<home>/.cetas/peers`. */
export function peerDir(home: string): string {
  return path.join(home, ".cetas", "peers");
}

/** Explicit opt-in for bounded inbound `peer_delegate` (read-only child). */
export function jsPeerDelegateEnabled(): boolean {
  return process.env.CETAS_PEER_DELEGATE === "1";
}

/**
 * Explicit inbound policy opt-in. The same-user default is `accept`; `hold`
 * parks one-way mail until the local human releases it, and `refuse` rejects
 * all cross-session mail.
 */
export function jsPeerInbound(): PeerPolicy["inbound"] {
  const value = process.env.CETAS_PEER_INBOUND?.trim();
  return value === "hold" || value === "refuse" ? value : "accept";
}

export function jsCetasHome(): string {
  const fromEnv = process.env.CETAS_HOME?.trim();
  if (fromEnv) return fromEnv;
  return os.homedir() || ".";
}
