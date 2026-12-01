//go:build linux || darwin

package peertransport

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/unix"
)

func openPrivateFile(path string, create bool) (*os.File, error) {
	if err := privateDirectory(filepath.Dir(path), create); err != nil {
		return nil, err
	}
	flags := unix.O_RDWR | unix.O_CLOEXEC | unix.O_NOFOLLOW | unix.O_NONBLOCK
	if create {
		flags |= unix.O_CREAT
	}
	fd, err := unix.Open(path, flags, 0600)
	if err != nil {
		return nil, fmt.Errorf("open lease file: %w", err)
	}
	f := os.NewFile(uintptr(fd), path)
	var info unix.Stat_t
	if err := unix.Fstat(fd, &info); err != nil {
		f.Close()
		return nil, err
	}
	if info.Mode&unix.S_IFMT != unix.S_IFREG || info.Mode&0777 != 0600 || info.Uid != uint32(os.Geteuid()) || info.Nlink != 1 {
		f.Close()
		return nil, fmt.Errorf("lease must be a private owned regular file with one link")
	}
	return f, nil
}

func privateDirectory(path string, create bool) error {
	if create {
		if err := os.Mkdir(path, 0700); err != nil && !os.IsExist(err) {
			return err
		}
	}
	var info unix.Stat_t
	if err := unix.Lstat(path, &info); err != nil {
		return err
	}
	if info.Mode&unix.S_IFMT != unix.S_IFDIR || info.Mode&0777 != 0700 || info.Uid != uint32(os.Geteuid()) {
		return fmt.Errorf("peer directory must be owned by the current user with mode 0700")
	}
	return nil
}

func peerUID(c net.Conn) (uid uint32, err error) {
	sc, ok := c.(interface {
		SyscallConn() (syscall.RawConn, error)
	})
	if !ok {
		return 0, fmt.Errorf("connection has no syscall handle")
	}
	raw, err := sc.SyscallConn()
	if err != nil {
		return 0, err
	}
	var controlErr error
	err = raw.Control(func(fd uintptr) {
		uid, controlErr = socketPeerUID(int(fd))
	})
	if err != nil {
		return 0, err
	}
	return uid, controlErr
}
