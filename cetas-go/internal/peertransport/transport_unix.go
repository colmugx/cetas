//go:build linux || darwin

// Package peertransport provides bounded, same-user Unix-domain transport
// primitives. It deliberately does not define or interpret peer messages.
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
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

var ErrLeaseHeld = errors.New("peer owner lease is already held")

// Lease is a kernel-enforced, process-lifetime owner claim.
type Lease struct {
	mu   sync.Mutex
	file *os.File
}

// AcquireLease takes an exclusive nonblocking flock. Keep the returned Lease
// open for the complete period of ownership; closing it releases the claim.
func AcquireLease(path string) (*Lease, error) {
	if err := EnsurePrivateDir(filepath.Dir(path)); err != nil {
		return nil, err
	}
	f, err := openPrivateFile(path, unix.O_RDWR|unix.O_CREAT)
	if err != nil {
		return nil, err
	}
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
			return nil, ErrLeaseHeld
		}
		return nil, fmt.Errorf("lock owner lease: %w", err)
	}
	return &Lease{file: f}, nil
}

// LeaseActive probes an existing lease without creating registry entries.
// A held lock is only a liveness hint; the endpoint still needs authentication.
func LeaseActive(path string) (bool, error) {
	if err := VerifyPrivateDir(filepath.Dir(path)); err != nil {
		return false, err
	}
	f, err := openPrivateFile(path, unix.O_RDONLY)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	err = unix.Flock(int(f.Fd()), unix.LOCK_SH|unix.LOCK_NB)
	closeErr := f.Close()
	if closeErr != nil {
		return false, closeErr
	}
	if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
		return true, nil
	}
	if err != nil {
		return false, fmt.Errorf("probe owner lease: %w", err)
	}
	return false, nil
}

func (l *Lease) Close() error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil {
		return nil
	}
	err := l.file.Close()
	l.file = nil
	return err
}

// Listen binds the leased session's socket, reclaiming only a verified socket
// that refuses connections. The lease serializes recovery across hosts.
func (l *Lease) Listen(path string) (net.Listener, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil || path != strings.TrimSuffix(l.file.Name(), ".lock")+".sock" {
		return nil, fmt.Errorf("socket does not belong to an open peer lease")
	}
	if err := VerifyPrivateDir(filepath.Dir(path)); err != nil {
		return nil, err
	}
	info, err := verifySocket(path)
	if err == nil {
		ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
		defer cancel()
		var dialer net.Dialer
		conn, dialErr := dialer.DialContext(ctx, "unix", path)
		if dialErr == nil {
			conn.Close()
		}
		// Permission errors, timeouts, or a live but busy endpoint are not
		// proof of staleness. Refuse to unlink in any ambiguous case.
		if !errors.Is(dialErr, unix.ECONNREFUSED) {
			return nil, fmt.Errorf("cannot prove peer socket is stale: %s", path)
		}
		current, err := verifySocket(path)
		if err != nil {
			return nil, err
		}
		if !os.SameFile(info, current) {
			return nil, fmt.Errorf("peer socket changed during recovery: %s", path)
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	return Listen(path)
}

// Listen creates a private Unix socket without replacing an existing entry.
func Listen(path string) (net.Listener, error) {
	if err := EnsurePrivateDir(filepath.Dir(path)); err != nil {
		return nil, err
	}
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0600); err != nil {
		ln.Close()
		return nil, err
	}
	return &authenticatedListener{Listener: ln, uid: uint32(os.Geteuid())}, nil
}

type authenticatedListener struct {
	net.Listener
	uid uint32
}

func (l *authenticatedListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		uid, err := peerUID(c)
		if err == nil && uid == l.uid {
			return c, nil
		}
		c.Close()
	}
}

func verifySocket(path string) (os.FileInfo, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || info.Mode() != os.ModeSocket|0600 || stat.Uid != uint32(os.Geteuid()) || stat.Nlink != 1 {
		return nil, fmt.Errorf("peer endpoint must be an owned socket with mode 0600 and one link: %s", path)
	}
	return info, nil
}

// Dial connects to path and verifies that the listener belongs to this user.
func Dial(ctx context.Context, path string) (net.Conn, error) {
	if err := VerifyPrivateDir(filepath.Dir(path)); err != nil {
		return nil, err
	}
	if _, err := verifySocket(path); err != nil {
		return nil, err
	}
	var d net.Dialer
	c, err := d.DialContext(ctx, "unix", path)
	if err != nil {
		return nil, err
	}
	uid, err := peerUID(c)
	if err != nil || uid != uint32(os.Geteuid()) {
		c.Close()
		if err != nil {
			return nil, fmt.Errorf("authenticate server: %w", err)
		}
		return nil, fmt.Errorf("unauthorized server uid %d", uid)
	}
	return c, nil
}
