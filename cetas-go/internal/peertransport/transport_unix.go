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
	"sync"

	"golang.org/x/sys/unix"
)

var ErrLeaseHeld = errors.New("peer owner lease is already held")

// Lease is a kernel-enforced, process-lifetime owner claim.
type Lease struct {
	file *os.File
	once sync.Once
}

// AcquireLease takes an exclusive nonblocking flock. Keep the returned Lease
// open for the complete period of ownership; closing it releases the claim.
func AcquireLease(path string) (*Lease, error) {
	f, err := openPrivateFile(path, true)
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
	f, err := openPrivateFile(path, false)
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
	var err error
	l.once.Do(func() {
		err = l.file.Close()
	})
	return err
}

// Listen creates a private Unix socket at path. It refuses to replace any
// existing filesystem entry, including a stale socket or symlink.
func Listen(path string) (net.Listener, error) {
	if err := privateDirectory(filepath.Dir(path), true); err != nil {
		return nil, err
	}
	if _, err := os.Lstat(path); err == nil {
		return nil, fmt.Errorf("peer socket path already exists: %s", path)
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0600); err != nil {
		ln.Close()
		os.Remove(path)
		return nil, err
	}
	return &authenticatedListener{Listener: ln, uid: uint32(os.Geteuid())}, nil
}

type authenticatedListener struct {
	net.Listener
	uid uint32
}

func (l *authenticatedListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	uid, err := peerUID(c)
	if err != nil || uid != l.uid {
		c.Close()
		if err != nil {
			return nil, fmt.Errorf("authenticate peer: %w", err)
		}
		return nil, fmt.Errorf("unauthorized peer uid %d", uid)
	}
	return c, nil
}

// Dial connects to path and verifies that the listener belongs to this user.
func Dial(ctx context.Context, path string) (net.Conn, error) {
	if err := privateDirectory(filepath.Dir(path), false); err != nil {
		return nil, err
	}
	var info unix.Stat_t
	if err := unix.Lstat(path, &info); err != nil {
		return nil, err
	}
	if info.Mode&unix.S_IFMT != unix.S_IFSOCK || info.Mode&0777 != 0600 || info.Uid != uint32(os.Geteuid()) {
		return nil, fmt.Errorf("peer endpoint must be an owned socket with mode 0600")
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
