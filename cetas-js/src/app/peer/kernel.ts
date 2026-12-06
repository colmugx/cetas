/**
 * kernel.ts — the two OS primitives Bun's JavaScript surface does not expose:
 * the uid of the process on the far end of a socket, and a kernel-enforced
 * owner lease.
 *
 * M7's Unix transport authenticates every connection by OS peer credentials —
 * `getpeereid(2)` on Darwin, `getsockopt(SO_PEERCRED)` on Linux — read from the
 * descriptor Bun already owns (`socket._handle.fd`) through `bun:ffi`. The
 * owner lease is the kernel's `flock(2)` lease, the same mechanism the Go host
 * uses, so a crashed session releases its claim in the kernel instead of
 * leaving a file a human must delete. No dependency and no native build is
 * added: `bun:ffi` ships with the runtime this host already requires.
 *
 * Everything here **fails closed**. A runtime that cannot load the symbols
 * (Node, Windows, an FFI-less build) raises `PeerKernelUnavailableError`, and
 * the peer endpoint then refuses to start or to accept a connection instead of
 * quietly falling back to filesystem-only checks.
 *
 * ## Why Darwin claims the lease at open
 *
 * A lease taken by calling `flock(LOCK_EX|LOCK_NB)` through `bun:ffi`
 * interoperates: it blocks the Go host's `AcquireLease` and Python's
 * `fcntl.flock`, and their locks block this module. It is not, however, a
 * separator between two processes of *this* runtime on Darwin 27.0.0 with Bun
 * 1.4.4: two Bun processes both get 0 from that call on one file, while the
 * lock stays visible to every non-Bun prober, so both believe they own the
 * session. The binding is not the cause — the symbol resolves to
 * `libsystem_kernel`, `errno` comes from `__error`, a bad descriptor still
 * fails with EBADF, and replaying the call as a raw `svc #0x80` syscall inside
 * each process (through a dyld interposer) returns the same 0. Linux conflicts
 * as expected, so this is one runtime/platform pair to design around rather
 * than a property of the binding.
 *
 * Requesting the same kernel lease as `open(path, O_EXLOCK|O_NONBLOCK)` does
 * exclude two Bun processes, still conflicts with the Go host and Python in
 * both directions, and cannot be split from the open that creates the file.
 * Darwin therefore takes the lease at open time and Linux keeps the explicit
 * `flock`; both end up holding the one kernel lease on one file that the Go
 * host and `PeerRuntime.start` expect.
 */

import * as fs from "node:fs";
import type { Socket } from "node:net";
import * as path from "node:path";

/** Raised whenever an OS guarantee M7 depends on cannot be obtained or fails. */
export class PeerKernelError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "PeerKernelError";
  }
}

/** The runtime offers no way to prove peer credentials or take a kernel lease. */
export class PeerKernelUnavailableError extends PeerKernelError {
  constructor(message: string) {
    super(message);
    this.name = "PeerKernelUnavailableError";
  }
}

/** Another live owner holds the kernel lease for this session id. */
export class PeerLeaseHeldError extends PeerKernelError {
  constructor(message: string) {
    super(message);
    this.name = "PeerLeaseHeldError";
  }
}

type FFI = typeof import("bun:ffi");
type FFIPointer = ReturnType<FFI["ptr"]>;

interface DarwinSymbols {
  getpeereid(fd: number, uid: FFIPointer, gid: FFIPointer): number;
  __error(): FFIPointer;
}

interface LinuxSymbols {
  getsockopt(fd: number, level: number, name: number, value: FFIPointer, length: FFIPointer): number;
  flock(fd: number, operation: number): number;
  __errno_location(): FFIPointer;
}

interface Binding {
  /** Effective uid of the peer process on the other end of `fd`. */
  peerUID(fd: number): number;
  /**
   * Open `leasePath` with `flags` and take its owner lease, throwing
   * `PeerLeaseHeldError` when a live owner already has it.
   */
  takeLease(leasePath: string, flags: number): number;
  /** Best-effort unlock before the descriptor is closed. */
  releaseLease(fd: number): void;
}

/** `flock(2)` operations; identical numbers on Darwin and Linux. */
const LOCK_EX = 0x2;
const LOCK_NB = 0x4;
const LOCK_UN = 0x8;
/** `EWOULDBLOCK` — 35 on Darwin, 11 on Linux (== `EAGAIN`). */
const EWOULDBLOCK = process.platform === "darwin" ? 35 : 11;
/** Darwin `open(2)` lease flags from `<sys/fcntl.h>`; `O_EXLOCK` is exclusive. */
const O_EXLOCK = 0x20;
const O_NONBLOCK = 0x4;
/** Linux `getsockopt` level/name and the `struct ucred` it fills. */
const SOL_SOCKET = 1;
const SO_PEERCRED = 17;
const UCRED_BYTES = 12;
const UCRED_UID_OFFSET = 4;

let binding: Binding | undefined;
let bindingLoad: Promise<void> | undefined;
/** Lease paths this process holds, so a second in-process claim fails closed. */
const heldLeases = new Map<number, string>();

/**
 * Load the platform bindings once. Callers must await this before using
 * `peerUID`/`acquireKernelLease`; a rejection is the fail-closed signal.
 */
export async function ensurePeerKernel(): Promise<void> {
  if (binding !== undefined) return;
  bindingLoad ??= load().catch((error: unknown) => {
    bindingLoad = undefined;
    throw error;
  });
  await bindingLoad;
}

async function load(): Promise<void> {
  // A variable specifier keeps `bun:ffi` out of the bundler's static graph, so
  // the Node bundle still builds; there the import rejects and M7 stays off.
  const specifier = "bun:ffi";
  let ffi: FFI;
  try {
    ffi = (await import(specifier)) as FFI;
  } catch (error) {
    throw new PeerKernelUnavailableError(`bun:ffi is not available: ${String(error)}`);
  }
  if (process.platform === "darwin") binding = bindDarwin(ffi);
  else if (process.platform === "linux") binding = bindLinux(ffi);
  else {
    throw new PeerKernelUnavailableError(
      `peer credentials and a kernel lease are not implemented on ${process.platform}`,
    );
  }
}

function requireBinding(): Binding {
  if (binding === undefined) {
    throw new PeerKernelUnavailableError("the peer kernel bindings are not loaded");
  }
  return binding;
}

/**
 * The numeric descriptor behind a Bun `node:net` socket.
 *
 * Bun exposes it on the native handle; a runtime that renames or hides it gets
 * `undefined`, and the caller refuses the connection instead of trusting it.
 */
export function socketDescriptor(socket: Socket): number | undefined {
  const handle = (socket as unknown as { _handle?: { fd?: unknown } })._handle;
  const fd = handle?.fd;
  if (typeof fd !== "number" || !Number.isInteger(fd) || fd < 0) return undefined;
  return fd;
}

/** This process's effective uid, or a fail-closed error when there is none. */
export function currentUID(): number {
  const uid = process.geteuid?.();
  if (uid === undefined || !Number.isInteger(uid)) {
    throw new PeerKernelUnavailableError("this runtime exposes no process uid");
  }
  return uid;
}

/**
 * The uid of the peer on the other end of an accepted or dialed connection.
 * Throws `PeerKernelError` when the credential cannot be read.
 */
export function peerUID(fd: number): number {
  return requireBinding().peerUID(fd);
}

/**
 * Take the owner lease for `leasePath` and return the descriptor holding it.
 *
 * The file is opened without following symlinks, claimed exclusively by the
 * kernel, and verified as a private single-link regular file owned by this
 * user. A previous owner that crashed releases the claim with its process, so a
 * leftover file is claimable instead of wedging the session, while a live owner
 * makes this fail closed.
 */
export function acquireKernelLease(leasePath: string): number {
  const kernel = requireBinding();
  const canonical = path.resolve(leasePath);
  for (const held of heldLeases.values()) {
    if (held === canonical) throw new PeerLeaseHeldError("peer owner lease is already held");
  }
  const noFollow = (fs.constants as unknown as Record<string, number | undefined>).O_NOFOLLOW ?? 0;
  const fd = kernel.takeLease(leasePath, fs.constants.O_RDWR | fs.constants.O_CREAT | noFollow);
  try {
    const info = fs.fstatSync(fd);
    if (!info.isFile() || info.nlink !== 1) {
      throw new PeerKernelError("peer lease must be a private regular file with one link");
    }
    if (info.uid !== currentUID()) throw new PeerKernelError("peer lease must be owned by the current user");
    if ((info.mode & 0o777) !== 0o600) throw new PeerKernelError("peer lease must have mode 0600");
  } catch (error) {
    // Closing the descriptor releases the claim on both platforms.
    fs.closeSync(fd);
    throw error;
  }
  heldLeases.set(fd, canonical);
  return fd;
}

/** Drop the kernel lease and close its descriptor. */
export function releaseKernelLease(fd: number): void {
  if (!heldLeases.delete(fd)) return;
  try {
    binding?.releaseLease(fd);
  } catch {
    // Closing the descriptor releases the lock anyway.
  }
  fs.closeSync(fd);
}

/** `EAGAIN`/`EWOULDBLOCK` from `open(2)`: another live owner holds the lease. */
function leaseHeldError(error: unknown): boolean {
  const { code, errno } = error as { code?: unknown; errno?: unknown };
  if (code === "EAGAIN" || code === "EWOULDBLOCK") return true;
  return typeof errno === "number" && Math.abs(errno) === EWOULDBLOCK;
}

/**
 * Take Darwin's lease through `open(2)`, then prove it was taken.
 *
 * `O_EXLOCK|O_NONBLOCK` asks the kernel for the same lease `flock(2)` grants,
 * atomically with the open that creates the file, and it does conflict between
 * two Bun processes where `flock` does not (see the module comment). The
 * self-check below matters because a runtime that quietly dropped an unknown
 * `open` flag would otherwise report a lease it never held: a second,
 * independent open of the same file must be refused. A filesystem or runtime
 * that cannot grant the lease at open makes the open itself fail, which is the
 * fail-closed answer rather than a session without a claim.
 */
function takeDarwinLease(leasePath: string, flags: number): number {
  const exclusive = flags | O_EXLOCK | O_NONBLOCK;
  let fd: number;
  try {
    fd = fs.openSync(leasePath, exclusive, 0o600);
  } catch (error) {
    if (leaseHeldError(error)) throw new PeerLeaseHeldError("peer owner lease is already held");
    throw error;
  }
  try {
    const probe = fs.openSync(leasePath, exclusive, 0o600);
    fs.closeSync(probe);
  } catch (error) {
    if (leaseHeldError(error)) return fd;
    fs.closeSync(fd);
    throw new PeerKernelError(`peer lease self-check failed: ${String(error)}`);
  }
  fs.closeSync(fd);
  throw new PeerKernelUnavailableError("this runtime does not honour O_EXLOCK, so no owner lease can be taken");
}

function bindDarwin(ffi: FFI): Binding {
  const symbols = openLibrary<DarwinSymbols>(ffi, ["libSystem.B.dylib", "libc.dylib"], {
    getpeereid: { args: [ffi.FFIType.i32, ffi.FFIType.ptr, ffi.FFIType.ptr], returns: ffi.FFIType.i32 },
    __error: { args: [], returns: ffi.FFIType.ptr },
  }, ["getpeereid", "__error"]);
  const errno = errnoReader(ffi, symbols.__error);
  return {
    peerUID(fd) {
      const uid = new Int32Array(1);
      const gid = new Int32Array(1);
      const rc = symbols.getpeereid(fd, ffi.ptr(uid), ffi.ptr(gid));
      if (rc !== 0) throw new PeerKernelError(`getpeereid failed (errno ${errno()})`);
      return uid[0]! >>> 0;
    },
    takeLease: takeDarwinLease,
    // The claim lives in the descriptor: closing it drops the kernel lease.
    releaseLease: () => undefined,
  };
}

/**
 * Prove a Linux claim is exclusive, the way `takeDarwinLease` proves its own:
 * a second, independent open of the same file must be refused. A `flock` that
 * was handed the wrong operation (`LOCK_SH` is easy to take for `LOCK_EX`) or
 * a runtime that dropped the request both return success and leave the lease
 * non-exclusive, which until now only a second *process* would ever notice.
 */
function proveLinuxExclusive(
  leasePath: string,
  flags: number,
  flock: (fd: number, operation: number) => number,
  errno: () => number,
): void {
  const probe = fs.openSync(leasePath, flags, 0o600);
  try {
    if (tryLock(flock, errno, probe)) {
      throw new PeerKernelUnavailableError(
        "this runtime does not honour flock(LOCK_EX), so no owner lease can be taken",
      );
    }
  } finally {
    fs.closeSync(probe);
  }
}

function bindLinux(ffi: FFI): Binding {
  const symbols = openLibrary<LinuxSymbols>(ffi, ["libc.so.6", "libc.so"], {
    getsockopt: {
      args: [ffi.FFIType.i32, ffi.FFIType.i32, ffi.FFIType.i32, ffi.FFIType.ptr, ffi.FFIType.ptr],
      returns: ffi.FFIType.i32,
    },
    flock: { args: [ffi.FFIType.i32, ffi.FFIType.i32], returns: ffi.FFIType.i32 },
    __errno_location: { args: [], returns: ffi.FFIType.ptr },
  }, ["getsockopt", "flock", "__errno_location"]);
  const errno = errnoReader(ffi, symbols.__errno_location);
  return {
    peerUID(fd) {
      // struct ucred { pid_t pid; uid_t uid; gid_t gid; }
      const cred = new Uint8Array(UCRED_BYTES);
      const length = new Int32Array([UCRED_BYTES]);
      const rc = symbols.getsockopt(fd, SOL_SOCKET, SO_PEERCRED, ffi.ptr(cred), ffi.ptr(length));
      if (rc !== 0) throw new PeerKernelError(`getsockopt(SO_PEERCRED) failed (errno ${errno()})`);
      if (length[0] !== UCRED_BYTES) throw new PeerKernelError(`unexpected SO_PEERCRED size ${length[0]}`);
      return new DataView(cred.buffer).getUint32(UCRED_UID_OFFSET, true);
    },
    // Linux `flock(2)` conflicts between two Bun processes, so the explicit
    // call after the open is the whole claim there.
    takeLease(leasePath, flags) {
      const fd = fs.openSync(leasePath, flags, 0o600);
      try {
        if (!tryLock(symbols.flock, errno, fd)) {
          throw new PeerLeaseHeldError("peer owner lease is already held");
        }
        proveLinuxExclusive(leasePath, flags, symbols.flock, errno);
      } catch (error) {
        fs.closeSync(fd);
        throw error;
      }
      return fd;
    },
    releaseLease: (fd) => void symbols.flock(fd, LOCK_UN),
  };
}

/**
 * Open the first library that resolves every required symbol. A missing symbol
 * is an unavailable kernel rather than a crash on the first connection.
 */
function openLibrary<T extends object>(
  ffi: FFI,
  candidates: readonly string[],
  spec: Record<string, { args: number[]; returns: number }>,
  required: readonly string[],
): T {
  const details: string[] = [];
  for (const name of candidates) {
    try {
      const lib = ffi.dlopen(name, spec as unknown as Parameters<FFI["dlopen"]>[1]);
      const symbols = lib.symbols as unknown as Record<string, unknown>;
      for (const symbol of required) {
        if (typeof symbols[symbol] !== "function") throw new PeerKernelError(`${name} does not export ${symbol}`);
      }
      return symbols as unknown as T;
    } catch (error) {
      details.push(`${name}: ${String(error)}`);
    }
  }
  throw new PeerKernelUnavailableError(
    `no usable libc for peer credentials and leasing (${details.join("; ")})`,
  );
}

/** Read `errno` after a failed libc call instead of trusting a stale value. */
function errnoReader(ffi: FFI, symbol: () => FFIPointer): () => number {
  return () => {
    try {
      return new Int32Array(ffi.toArrayBuffer(symbol(), 0, 4).slice(0))[0] ?? 0;
    } catch {
      return 0;
    }
  };
}

function tryLock(flock: (fd: number, operation: number) => number, errno: () => number, fd: number): boolean {
  if (flock(fd, LOCK_EX | LOCK_NB) === 0) return true;
  const code = errno();
  // Anything but "someone else holds it" is a kernel guarantee we did not get,
  // which is a failure rather than a silent downgrade.
  if (code === EWOULDBLOCK) return false;
  throw new PeerKernelError(`flock failed (errno ${code})`);
}
