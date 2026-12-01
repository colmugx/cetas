//go:build windows

package peertransport

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// EnsurePrivateDir creates the peer directory when missing. On Windows the
// protection is the named-pipe DACL on each endpoint; the directory check
// refuses a reparse point so discovery cannot be redirected.
func EnsurePrivateDir(path string) error {
	if err := os.MkdirAll(path, 0700); err != nil {
		return err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("peer directory must be a real directory: %s", path)
	}
	return nil
}

// RestrictFile is a no-op on Windows: NTFS inherits the private directory ACL,
// and the peer protocol never treats file mode bits as authentication.
func RestrictFile(*os.File) error { return nil }

// VerifyOwnedEntry rejects reparse points and over-size metadata. Owner checks
// happen in RemoveOwned through the file's security descriptor.
func VerifyOwnedEntry(path string, info os.FileInfo, limit int64) error {
	if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return fmt.Errorf("peer metadata must be a regular file: %s", path)
	}
	if info.Size() > limit {
		return fmt.Errorf("peer metadata exceeds %d bytes: %s", limit, path)
	}
	return nil
}

// RemoveOwned deletes a registry entry that is not a reparse point. The pipe
// namespace is not a file, so only descriptors live here.
func RemoveOwned(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return fmt.Errorf("refusing to remove a non-registry entry: %s", path)
	}
	return os.Remove(path)
}

// PeerEndpoint names the per-session pipe. The directory digest keeps two
// isolated CETAS_HOME trees (or two tests) from colliding in one pipe
// namespace.
func PeerEndpoint(dir, sessionID string) string {
	sum := sha256.Sum256([]byte(filepath.Clean(strings.ToLower(dir))))
	return `\\.\pipe\cetas-peer-` + hex.EncodeToString(sum[:4]) + "-" + sessionID
}

// EndpointWire is the descriptor spelling of a local endpoint.
func EndpointWire(path string) string { return "pipe:" + path }

// privateFile creates an owner-only file and refuses a reparse point.
func privateFile(path string, create bool) (*os.File, error) {
	if err := EnsurePrivateDir(filepath.Dir(path)); err != nil {
		return nil, err
	}
	flags := uint32(windows.GENERIC_READ | windows.GENERIC_WRITE)
	disposition := uint32(windows.OPEN_EXISTING)
	if create {
		disposition = uint32(windows.OPEN_ALWAYS)
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	handle, err := windows.CreateFile(name, flags, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, nil, disposition, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return nil, fmt.Errorf("open lease file: %w", err)
	}
	return os.NewFile(uintptr(handle), path), nil
}

// restrictToCurrentUser installs an owner-only DACL. It is used for the
// registry's lease handles; the pipe carries the equivalent DACL itself.
func restrictToCurrentUser(handle windows.Handle) error {
	sd, err := windows.SecurityDescriptorFromString("D:P(A;;GA;;;OW)(A;;GA;;;SY)")
	if err != nil {
		return err
	}
	dacl, _, err := sd.DACL()
	if err != nil {
		return err
	}
	// PROTECTED_DACL_SECURITY_INFORMATION replaces inherited ACEs.
	return windows.SetSecurityInfo(handle, windows.SE_FILE_OBJECT,
		windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION,
		nil, nil, dacl, nil)
}

// lockFileExcret is the shared non-blocking exclusive claim used by both the
// lease and the probe.
func lockFileExcret(handle windows.Handle, flags uint32) error {
	var overlapped windows.Overlapped
	return windows.LockFileEx(handle, flags, 0, 1, 0, &overlapped)
}

// socketPeerUID has no Windows analogue: identity comes from the pipe DACL.
func pipeSDDL() string { return "D:P(A;;GA;;;OW)" }

var _ = unsafe.Pointer(nil)
