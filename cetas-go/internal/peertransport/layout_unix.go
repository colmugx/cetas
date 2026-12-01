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

// VerifyPrivateDir checks the directory without creating it.
func VerifyPrivateDir(path string) error { return privateDirectory(path, false) }

// CreatePrivateTemp creates an owner-only file for atomic metadata publication.
func CreatePrivateTemp(dir, prefix string) (*os.File, error) {
	f, err := os.CreateTemp(dir, prefix+"*")
	if err != nil {
		return nil, err
	}
	if err := f.Chmod(0600); err != nil {
		f.Close()
		os.Remove(f.Name())
		return nil, err
	}
	return f, nil
}

// ReadOwnedEntry verifies and reads the same file handle, at most limit bytes.
func ReadOwnedEntry(path string, limit int64) ([]byte, error) {
	f, err := openPrivateFile(path, unix.O_RDONLY)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return readBoundedEntry(f, limit)
}

// RemoveOwned deletes private registry metadata, never following symlinks.
func RemoveOwned(path string) error {
	var stat unix.Stat_t
	if err := unix.Lstat(path, &stat); err != nil {
		return err
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFREG || stat.Mode&0777 != 0600 || stat.Uid != uint32(os.Geteuid()) || stat.Nlink != 1 {
		return fmt.Errorf("refusing to remove a non-private registry entry: %s", path)
	}
	return os.Remove(path)
}

// PeerEndpoint is the local transport address for one session.
func PeerEndpoint(dir, sessionID string) string {
	return filepath.Join(dir, sessionID+".sock")
}

// EndpointWire is the descriptor spelling of a local endpoint.
func EndpointWire(path string) string { return "uds:" + path }
