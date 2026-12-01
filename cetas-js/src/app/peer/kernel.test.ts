/**
 * kernel.ts under real processes.
 *
 * The owner lease has to exclude a second *process* of this runtime, not just a
 * second caller in this one, and it has to stay the same kernel claim the Go
 * host takes with `flock`. Both are checked against the real entry point:
 * `bun` subprocesses that call `acquireKernelLease` themselves, and a Go
 * program that flocks the lease file the way `peertransport.AcquireLease`
 * does. No check here asserts on an endpoint probe.
 */
import { afterEach, describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import { createConnection, createServer, type Socket } from "node:net";
import * as os from "node:os";
import * as path from "node:path";
import {
  PeerLeaseHeldError,
  acquireKernelLease,
  currentUID,
  ensurePeerKernel,
  peerUID,
  releaseKernelLease,
  socketDescriptor,
} from "./kernel.ts";

const KERNEL = path.join(import.meta.dir, "kernel.ts");
const held: number[] = [];
const scratch: string[] = [];

afterEach(() => {
  while (held.length > 0) releaseKernelLease(held.pop()!);
  while (scratch.length > 0) fs.rmSync(scratch.pop()!, { recursive: true, force: true });
});

function tempDir(): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cetas-kernel-"));
  scratch.push(dir);
  return dir;
}

function hold(leasePath: string): number {
  const fd = acquireKernelLease(leasePath);
  held.push(fd);
  return fd;
}

function unhold(fd: number): void {
  const index = held.indexOf(fd);
  if (index >= 0) held.splice(index, 1);
  releaseKernelLease(fd);
}

/** One lease attempt from a real Bun process, reported as one JSON line. */
interface Attempt {
  acquired: boolean;
  pid?: number;
  name?: string;
  error?: string;
}

interface Child {
  pid: number;
  exited: Promise<number>;
  kill(signal: number): void;
  /** The first line the child prints, i.e. its verdict on the lease. */
  result: Promise<Attempt>;
}

function leaseChildSource(): string {
  return `
import { acquireKernelLease, ensurePeerKernel, releaseKernelLease } from ${JSON.stringify(KERNEL)};

const [leasePath, startAt, holdMs] = process.argv.slice(2);
await ensurePeerKernel();
const untilStart = Number(startAt) - Date.now();
if (untilStart > 0) await Bun.sleep(untilStart);
try {
  const fd = acquireKernelLease(leasePath);
  console.log(JSON.stringify({ acquired: true, pid: process.pid }));
  await Bun.sleep(Number(holdMs));
  releaseKernelLease(fd);
} catch (error) {
  console.log(JSON.stringify({ acquired: false, pid: process.pid, name: error.name, error: String(error) }));
}
`;
}

function spawnAttempt(command: string[], env?: Record<string, string>): Child {
  const proc = Bun.spawn(command, {
    stdout: "pipe",
    stderr: "pipe",
    env: env ? { ...process.env, ...env } : process.env,
  });
  return {
    pid: proc.pid,
    exited: proc.exited,
    kill: (signal) => void proc.kill(signal),
    result: firstLine(proc.stdout),
  };
}

async function firstLine(stream: ReadableStream<Uint8Array>): Promise<Attempt> {
  const decoder = new TextDecoder();
  let buffered = "";
  for await (const chunk of stream) {
    buffered += decoder.decode(chunk, { stream: true });
    const newline = buffered.indexOf("\n");
    if (newline >= 0) return JSON.parse(buffered.slice(0, newline)) as Attempt;
  }
  throw new Error(`child printed no lease verdict: ${buffered}`);
}

function leaseChild(dir: string): string {
  const script = path.join(dir, "lease-child.ts");
  fs.writeFileSync(script, leaseChildSource(), { mode: 0o600 });
  return script;
}

/** Start one Bun process that attempts the lease at `startAt` and holds it. */
function attemptLease(script: string, leasePath: string, startAt: number, holdMs: number): Child {
  return spawnAttempt([process.execPath, script, leasePath, String(startAt), String(holdMs)]);
}

async function attemptAndWait(script: string, leasePath: string, startAt: number, holdMs: number): Promise<Attempt> {
  const child = attemptLease(script, leasePath, startAt, holdMs);
  const result = await child.result;
  await child.exited;
  return result;
}

function sleep(ms: number): Promise<void> {
  return Bun.sleep(ms);
}

describe("kernel owner lease exclusivity", () => {
  test("a second in-process claim is refused and a released claim is claimable", async () => {
    await ensurePeerKernel();
    const leasePath = path.join(tempDir(), "session.lock");
    const fd = hold(leasePath);
    expect(() => acquireKernelLease(leasePath)).toThrow(PeerLeaseHeldError);
    unhold(fd);
    const again = hold(leasePath);
    expect(Number.isInteger(again)).toBe(true);
    // The Go host only takes a lease that is a private single-link file.
    const info = fs.lstatSync(leasePath);
    expect(info.isFile()).toBe(true);
    expect(info.nlink).toBe(1);
    expect(info.mode & 0o777).toBe(0o600);
  });

  test("two Bun processes starting at the same instant cannot both acquire the lease", async () => {
    await ensurePeerKernel();
    const dir = tempDir();
    const script = leaseChild(dir);
    for (let round = 0; round < 3; round += 1) {
      const leasePath = path.join(dir, `race-${round}.lock`);
      // Both children wake on the same wall-clock instant, so the claims race:
      // nothing serialises them but the kernel.
      const startAt = Date.now() + 600;
      const attempts = await Promise.all([
        attemptAndWait(script, leasePath, startAt, 800),
        attemptAndWait(script, leasePath, startAt, 800),
      ]);
      const winners = attempts.filter((attempt) => attempt.acquired);
      const losers = attempts.filter((attempt) => !attempt.acquired);
      expect(winners).toHaveLength(1);
      expect(losers).toHaveLength(1);
      expect(losers[0]!.name).toBe("PeerLeaseHeldError");
      expect(losers[0]!.error).toContain("peer owner lease is already held");
    }
  }, 30_000);

  test("a killed owner leaves the lease claimable", async () => {
    await ensurePeerKernel();
    const dir = tempDir();
    const script = leaseChild(dir);
    const leasePath = path.join(dir, "crash.lock");
    const owner = attemptLease(script, leasePath, 0, 60_000);
    expect((await owner.result).acquired).toBe(true);
    // While it runs, no second process gets in.
    expect((await attemptAndWait(script, leasePath, 0, 0)).acquired).toBe(false);
    owner.kill(9);
    await owner.exited;
    const takeover = await attemptAndWait(script, leasePath, 0, 0);
    expect(takeover.acquired).toBe(true);
  }, 30_000);
});

/** The Go host's `flock` claim, as a standalone program with no dependencies. */
const GO_PROBE = `package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"syscall"
	"time"
)

func report(acquired bool, pid int, err error) {
	line := map[string]any{"acquired": acquired, "pid": pid}
	if err != nil {
		line["error"] = err.Error()
	}
	encoded, _ := json.Marshal(line)
	fmt.Println(string(encoded))
}

func main() {
	holdMs, _ := strconv.Atoi(os.Args[2])
	f, err := os.OpenFile(os.Args[1], os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		report(false, os.Getpid(), err)
		return
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		report(false, os.Getpid(), err)
		return
	}
	report(true, os.Getpid(), nil)
	if holdMs > 0 {
		time.Sleep(time.Duration(holdMs) * time.Millisecond)
	}
}
`;

interface GoProbe {
  path: string;
}

/** Build the Go probe once per test file; `null` when no toolchain is present. */
let goProbe: GoProbe | null | undefined;

function buildGoProbe(): GoProbe | null {
  if (goProbe !== undefined && (goProbe === null || fs.existsSync(goProbe.path))) return goProbe;
  goProbe = null;
  const go = Bun.which("go");
  if (go === null) return goProbe;
  const dir = tempDir();
  const source = path.join(dir, "leaseprobe.go");
  fs.writeFileSync(source, GO_PROBE, { mode: 0o600 });
  const binary = path.join(dir, "leaseprobe");
  const build = Bun.spawnSync([go, "build", "-o", binary, source], {
    stdout: "pipe",
    stderr: "pipe",
    env: { ...process.env, GOTOOLCHAIN: "local" },
  });
  if (build.exitCode !== 0) {
    throw new Error(`go build failed: ${build.stderr.toString()}`);
  }
  goProbe = { path: binary };
  return goProbe;
}

function runGoProbe(probe: GoProbe, leasePath: string, holdMs: number): Child {
  return spawnAttempt([probe.path, leasePath, String(holdMs)]);
}

describe("kernel owner lease interoperability with the Go host", () => {
  test("this lease blocks the Go host, and a Go-held lease blocks this host", async () => {
    const probe = buildGoProbe();
    if (probe === null) return;
    await ensurePeerKernel();
    const leasePath = path.join(tempDir(), "session.lock");

    const fd = hold(leasePath);
    try {
      const refused = await runGoProbe(probe, leasePath, 0).result;
      expect(refused.acquired).toBe(false);
      expect(refused.error).toContain("resource temporarily unavailable");
    } finally {
      unhold(fd);
    }
    expect((await runGoProbe(probe, leasePath, 0).result).acquired).toBe(true);

    const owner = runGoProbe(probe, leasePath, 10_000);
    expect((await owner.result).acquired).toBe(true);
    expect(() => acquireKernelLease(leasePath)).toThrow(PeerLeaseHeldError);
    // A crashed Go owner releases the same claim this module takes.
    owner.kill(9);
    await owner.exited;
    let takeover = -1;
    for (let attempt = 0; attempt < 100 && takeover < 0; attempt += 1) {
      try {
        takeover = hold(leasePath);
      } catch (error) {
        if (!(error instanceof PeerLeaseHeldError)) throw error;
        await sleep(20);
      }
    }
    expect(takeover).toBeGreaterThanOrEqual(0);
  }, 60_000);
});

describe("kernel peer credentials", () => {
  test("peer uid of a live connection comes from the kernel", async () => {
    await ensurePeerKernel();
    const socketPath = path.join(tempDir(), "peer.sock");
    const server = createServer();
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(socketPath, () => resolve());
    });
    const accepted = new Promise<Socket>((resolve, reject) => {
      server.once("connection", resolve);
      server.once("error", reject);
    });
    const client = createConnection(socketPath);
    const dialed = new Promise<Socket>((resolve, reject) => {
      client.once("connect", () => resolve(client));
      client.once("error", reject);
    });
    try {
      const [serverSide, clientSide] = await Promise.all([accepted, dialed]);
      const serverFd = socketDescriptor(serverSide);
      const clientFd = socketDescriptor(clientSide);
      expect(serverFd).toBeDefined();
      expect(clientFd).toBeDefined();
      // Both ends are this process, so the kernel must report this uid — a
      // binding that misread `getpeereid`/`SO_PEERCRED` would not.
      expect(peerUID(serverFd!)).toBe(currentUID());
      expect(peerUID(clientFd!)).toBe(currentUID());
    } finally {
      client.destroy();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  }, 15_000);
});
