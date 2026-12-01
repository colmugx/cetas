//go:build linux || darwin

package peertransport

import (
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// EnsurePrivateDir creates the peer directory when missing and refuses any
// directory that is not owned by the current user with mode 0700.
func EnsurePrivateDir(path string) error {
	return privateDirectory(path, true)
}

// RestrictFile forces an owned file to owner-only access.
func RestrictFile(f *os.File) error {
	return f.Chmod(0600)
}

// VerifyOwnedEntry refuses symlinks, foreign owners, broad modes, hard links,
// and over-size metadata before it is read.
func VerifyOwnedEntry(path string, info os.FileInfo, limit int64) error {
	var stat unix.Stat_t
	if err := unix.Lstat(path, &stat); err != nil {
		return err
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFREG {
		return fmt.Errorf("peer metadata must be a regular file: %s", path)
	}
	if stat.Mode&0777 != 0600 || stat.Uid != uint32(os.Geteuid()) || stat.Nlink != 1 {
		return fmt.Errorf("peer metadata must be a private owned file with one link: %s", path)
	}
	if info.Size() > limit {
		return fmt.Errorf("peer metadata exceeds %d bytes: %s", limit, path)
	}
	return nil
}

// RemoveOwned deletes one registry-owned entry only when it is not a symlink
// and belongs to the current user.
func RemoveOwned(path string) error {
	var stat unix.Stat_t
	if err := unix.Lstat(path, &stat); err != nil {
		return err
	}
	if stat.Uid != uint32(os.Geteuid()) || stat.Nlink != 1 {
		return fmt.Errorf("refusing to remove an entry this user does not own: %s", path)
	}
	switch stat.Mode & unix.S_IFMT {
	case unix.S_IFREG, unix.S_IFSOCK:
		return os.Remove(path)
	default:
		return fmt.Errorf("refusing to remove a non-registry entry: %s", path)
	}
}

// PeerEndpoint is the local transport address for one session.
func PeerEndpoint(dir, sessionID string) string {
	return filepath.Join(dir, sessionID+".sock")
}

// EndpointWire is the descriptor spelling of a local endpoint.
func EndpointWire(path string) string { return "uds:" + path }
