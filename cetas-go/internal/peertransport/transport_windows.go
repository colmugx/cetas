//go:build windows

// Windows transport for the Cetas peer protocol: a current-user-only named
// pipe plus a LockFileEx owner lease.
//
// This backend is written against the documented Win32 contract but is not yet
// exercised by Windows CI. Until that run exists it must not be reported as
// validated; the capability is advertised by the Go host only when Start
// returns a live listener.
package peertransport

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"sync"
	"time"

	"golang.org/x/sys/windows"
)

// ErrLeaseHeld reports that another process owns the session lease.
var ErrLeaseHeld = errors.New("peer owner lease is already held")

// Lease is a kernel-enforced, handle-lifetime process claim.
type Lease struct {
	file *os.File
	once sync.Once
}

// AcquireLease takes an exclusive nonblocking byte-range lock on the lease
// file. The lock belongs to the open handle, so a crash releases it with the
// process instead of relying on a PID probe.
func AcquireLease(path string) (*Lease, error) {
	f, err := privateFile(path, true)
	if err != nil {
		return nil, err
	}
	if err := restrictToCurrentUser(windows.Handle(f.Fd())); err != nil {
		f.Close()
		return nil, err
	}
	err = lockFileExcret(windows.Handle(f.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY)
	if err != nil {
		f.Close()
		if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
			return nil, ErrLeaseHeld
		}
		return nil, fmt.Errorf("lock owner lease: %w", err)
	}
	return &Lease{file: f}, nil
}

// LeaseActive probes an existing lease without creating registry entries.
func LeaseActive(path string) (bool, error) {
	f, err := privateFile(path, false)
	if errors.Is(err, os.ErrNotExist) || errors.Is(err, windows.ERROR_FILE_NOT_FOUND) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	err = lockFileExcret(windows.Handle(f.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY)
	closeErr := f.Close()
	if closeErr != nil {
		return false, closeErr
	}
	if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
		return true, nil
	}
	if err != nil {
		return false, fmt.Errorf("probe owner lease: %w", err)
	}
	return false, nil
}

// Close releases the lease.
func (l *Lease) Close() error {
	if l == nil {
		return nil
	}
	var err error
	l.once.Do(func() { err = l.file.Close() })
	return err
}

// Listen creates a current-user-only named pipe. The DACL grants the owner and
// SYSTEM only; remote clients are rejected by the pipe type itself.
func Listen(path string) (net.Listener, error) {
	sd, err := windows.SecurityDescriptorFromString(pipeSDDL())
	if err != nil {
		return nil, err
	}
	sa := &windows.SecurityAttributes{SecurityDescriptor: sd}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	handle, err := windows.CreateNamedPipe(
		name,
		windows.PIPE_ACCESS_DUPLEX,
		windows.PIPE_TYPE_BYTE|windows.PIPE_READMODE_BYTE|windows.PIPE_WAIT|windows.PIPE_REJECT_REMOTE_CLIENTS,
		windows.PIPE_UNLIMITED_INSTANCES,
		64*1024, 64*1024, 0, sa,
	)
	if err != nil {
		return nil, fmt.Errorf("create peer pipe: %w", err)
	}
	return &pipeListener{path: path, handle: handle}, nil
}

type pipeListener struct {
	path   string
	handle windows.Handle
	once   sync.Once
}

func (l *pipeListener) Accept() (net.Conn, error) {
	err := windows.ConnectNamedPipe(l.handle, nil)
	switch {
	case err == nil:
	case errors.Is(err, windows.ERROR_PIPE_CONNECTED):
	default:
		return nil, fmt.Errorf("accept peer pipe: %w", err)
	}
	conn := &pipeConn{handle: l.handle}
	// The connected instance is handed to the connection; the listener keeps
	// accepting on a fresh instance of the same name.
	l.handle = 0
	if err := l.reopen(); err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

func (l *pipeListener) reopen() error {
	sd, err := windows.SecurityDescriptorFromString(pipeSDDL())
	if err != nil {
		return err
	}
	sa := &windows.SecurityAttributes{SecurityDescriptor: sd}
	name, err := windows.UTF16PtrFromString(l.path)
	if err != nil {
		return err
	}
	handle, err := windows.CreateNamedPipe(name, windows.PIPE_ACCESS_DUPLEX,
		windows.PIPE_TYPE_BYTE|windows.PIPE_READMODE_BYTE|windows.PIPE_WAIT|windows.PIPE_REJECT_REMOTE_CLIENTS,
		windows.PIPE_UNLIMITED_INSTANCES, 64*1024, 64*1024, 0, sa)
	if err != nil {
		return fmt.Errorf("reopen peer pipe: %w", err)
	}
	l.handle = handle
	return nil
}

func (l *pipeListener) Close() error {
	var err error
	l.once.Do(func() {
		if l.handle != 0 {
			err = windows.CloseHandle(l.handle)
			l.handle = 0
		}
	})
	return err
}

func (l *pipeListener) Addr() net.Addr { return pipeAddr(l.path) }

// Dial connects to a same-user named pipe. The client opens the pipe the
// server created; the server-side DACL is what enforces same-user access.
func Dial(ctx context.Context, path string) (net.Conn, error) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	deadline, hasDeadline := ctx.Deadline()
	for {
		handle, err := windows.CreateFile(name,
			windows.GENERIC_READ|windows.GENERIC_WRITE,
			0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
		if err == nil {
			return &pipeConn{handle: handle}, nil
		}
		if !errors.Is(err, windows.ERROR_PIPE_BUSY) {
			return nil, fmt.Errorf("open peer pipe: %w", err)
		}
		wait := 50 * time.Millisecond
		if hasDeadline {
			remaining := time.Until(deadline)
			if remaining <= 0 {
				return nil, context.DeadlineExceeded
			}
			if remaining < wait {
				wait = remaining
			}
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(wait):
		}
	}
}

type pipeAddr string

func (a pipeAddr) Network() string { return "pipe" }
func (a pipeAddr) String() string  { return string(a) }

// pipeConn adapts a Win32 pipe handle to net.Conn. Deadlines are not
// implemented by the handle API; callers bound work with context timeouts.
type pipeConn struct {
	handle windows.Handle
	once   sync.Once
}

func (c *pipeConn) Read(b []byte) (int, error) {
	var n uint32
	err := windows.ReadFile(c.handle, b, &n, nil)
	if err != nil {
		return 0, err
	}
	if n == 0 {
		return 0, os.ErrClosed
	}
	return int(n), nil
}

func (c *pipeConn) Write(b []byte) (int, error) {
	var n uint32
	err := windows.WriteFile(c.handle, b, &n, nil)
	if err != nil {
		return 0, err
	}
	return int(n), nil
}

func (c *pipeConn) Close() error {
	var err error
	c.once.Do(func() {
		err = windows.CloseHandle(c.handle)
		c.handle = 0
	})
	return err
}

func (c *pipeConn) LocalAddr() net.Addr              { return pipeAddr("pipe:local") }
func (c *pipeConn) RemoteAddr() net.Addr             { return pipeAddr("pipe:peer") }
func (c *pipeConn) SetDeadline(time.Time) error      { return nil }
func (c *pipeConn) SetReadDeadline(time.Time) error  { return nil }
func (c *pipeConn) SetWriteDeadline(time.Time) error { return nil }
