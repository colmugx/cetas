//go:build windows

package peertransport

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

// ErrLeaseHeld reports that another process owns the session lease.
var ErrLeaseHeld = errors.New("peer owner lease is already held")

// Lease is a kernel-enforced, handle-lifetime process claim.
type Lease struct {
	mu   sync.Mutex
	file *os.File
}

// AcquireLease takes an exclusive nonblocking byte-range lock on the lease
// file. The lock belongs to the open handle and is released on process death.
func AcquireLease(path string) (*Lease, error) {
	if err := EnsurePrivateDir(filepath.Dir(path)); err != nil {
		return nil, err
	}
	h, err := openPrivateEntry(path, windows.GENERIC_READ|windows.GENERIC_WRITE,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, windows.OPEN_ALWAYS, false)
	if err != nil {
		return nil, err
	}
	var offset windows.Overlapped
	err = windows.LockFileEx(h, windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &offset)
	if err != nil {
		windows.CloseHandle(h)
		if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
			return nil, ErrLeaseHeld
		}
		return nil, fmt.Errorf("lock owner lease: %w", err)
	}
	return &Lease{file: os.NewFile(uintptr(h), path)}, nil
}

// LeaseActive probes an existing validated lease without creating entries.
func LeaseActive(path string) (bool, error) {
	if err := VerifyPrivateDir(filepath.Dir(path)); err != nil {
		return false, err
	}
	h, err := openPrivateEntry(path, windows.GENERIC_READ,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, windows.OPEN_EXISTING, false)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var offset windows.Overlapped
	// A shared probe conflicts only with an exclusive owner, not another probe.
	err = windows.LockFileEx(h, windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &offset)
	if err == nil {
		// Unlock synchronously before closing; the kernel may otherwise defer
		// the release of a successful probe's lock after CloseHandle.
		err = windows.UnlockFileEx(h, 0, 1, 0, &offset)
	}
	closeErr := windows.CloseHandle(h)
	if errors.Is(err, windows.ERROR_LOCK_VIOLATION) {
		return true, closeErr
	}
	if err != nil {
		return false, fmt.Errorf("probe owner lease: %w", err)
	}
	return false, closeErr
}

// Close releases the lease.
func (l *Lease) Close() error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil {
		return nil
	}
	var offset windows.Overlapped
	err := windows.UnlockFileEx(windows.Handle(l.file.Fd()), 0, 1, 0, &offset)
	closeErr := l.file.Close()
	l.file = nil
	return errors.Join(err, closeErr)
}

// Listen binds the leased session's canonical endpoint.
func (l *Lease) Listen(path string) (net.Listener, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil || path != PeerEndpoint(filepath.Dir(l.file.Name()), strings.TrimSuffix(filepath.Base(l.file.Name()), ".lock")) {
		return nil, fmt.Errorf("pipe does not belong to an open peer lease")
	}
	return Listen(path)
}

// Listen creates a current-user-only named pipe. go-winio takes the first
// instance exclusively, rejects remote clients, and uses overlapped I/O.
func Listen(path string) (net.Listener, error) {
	sid, err := currentSID()
	if err != nil {
		return nil, err
	}
	ln, err := winio.ListenPipe(path, &winio.PipeConfig{
		SecurityDescriptor: privateSDDL(sid),
		InputBufferSize:    64 * 1024,
		OutputBufferSize:   64 * 1024,
	})
	if err != nil {
		return nil, err
	}
	return &authenticatedListener{Listener: ln, sid: sid}, nil
}

type authenticatedListener struct {
	net.Listener
	sid *windows.SID
}

func (l *authenticatedListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		if err := verifyPipePeer(c, l.sid, false); err == nil {
			return c, nil
		}
		c.Close()
	}
}

// Dial connects to a local pipe and proves the endpoint and server identity
// from the connected handle before any application frame is sent.
func Dial(ctx context.Context, path string) (net.Conn, error) {
	if !strings.HasPrefix(path, `\\.\pipe\cetas-peer-`) {
		return nil, fmt.Errorf("not a local Cetas pipe: %s", path)
	}
	sid, err := currentSID()
	if err != nil {
		return nil, err
	}
	c, err := winio.DialPipeContext(ctx, path)
	if err != nil {
		return nil, err
	}
	if err = verifyPipePeer(c, sid, true); err == nil {
		err = ctx.Err()
	}
	if err != nil {
		c.Close()
		return nil, fmt.Errorf("authenticate server: %w", err)
	}
	return c, nil
}

func verifyPipePeer(c net.Conn, sid *windows.SID, server bool) error {
	fd, ok := c.(interface{ Fd() uintptr })
	if !ok {
		return fmt.Errorf("connection has no pipe handle")
	}
	h := windows.Handle(fd.Fd())
	var pid uint32
	var err error
	if server {
		if err := verifyPrivateSecurity(h, sid); err != nil {
			return err
		}
		err = windows.GetNamedPipeServerProcessId(h, &pid)
	} else {
		err = windows.GetNamedPipeClientProcessId(h, &pid)
	}
	if err != nil {
		return err
	}
	process, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(process)
	var token windows.Token
	if err := windows.OpenProcessToken(process, windows.TOKEN_QUERY, &token); err != nil {
		return err
	}
	defer token.Close()
	user, err := token.GetTokenUser()
	if err != nil {
		return err
	}
	if !user.User.Sid.Equals(sid) {
		return fmt.Errorf("peer process SID does not match the current user")
	}
	return nil
}
