//go:build windows

package peertransport

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// EnsurePrivateDir creates a current-user-only registry directory. Never
// "repair" an existing entry with unknown provenance or broader access.
func EnsurePrivateDir(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	name, err := localFileName(path)
	if err != nil {
		return err
	}
	sa, err := privateAttributes()
	if err != nil {
		return err
	}
	if err := windows.CreateDirectory(name, sa); err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return &os.PathError{Op: "mkdir", Path: path, Err: err}
	}
	return VerifyPrivateDir(path)
}

// VerifyPrivateDir checks the directory without creating it.
func VerifyPrivateDir(path string) error {
	h, err := openPrivateEntry(path, windows.READ_CONTROL|windows.FILE_READ_ATTRIBUTES,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, windows.OPEN_EXISTING, true)
	if err != nil {
		return err
	}
	return windows.CloseHandle(h)
}

// CreatePrivateTemp creates an owner-only file for atomic metadata publication.
func CreatePrivateTemp(dir, prefix string) (*os.File, error) {
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return nil, err
	}
	path := filepath.Join(dir, prefix+hex.EncodeToString(random[:]))
	h, err := openPrivateEntry(path, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, windows.CREATE_NEW, false)
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(h), path), nil
}

// ReadOwnedEntry verifies and reads the same file handle, at most limit bytes.
func ReadOwnedEntry(path string, limit int64) ([]byte, error) {
	h, err := openPrivateEntry(path, windows.GENERIC_READ,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, windows.OPEN_EXISTING, false)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	return readBoundedEntry(f, limit)
}

// RemoveOwned deletes private registry metadata, never following reparse points.
func RemoveOwned(path string) error {
	h, err := openPrivateEntry(path, windows.DELETE|windows.READ_CONTROL|windows.FILE_READ_ATTRIBUTES,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, windows.OPEN_EXISTING, false)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(h)
	// FILE_DISPOSITION_INFO contains one BOOLEAN: DeleteFile.
	deleteFile := byte(1)
	return windows.SetFileInformationByHandle(h, windows.FileDispositionInfo, &deleteFile, 1)
}

// PeerEndpoint names the per-session pipe. The directory digest keeps two
// isolated CETAS_HOME trees (or two tests) from colliding in one pipe namespace.
func PeerEndpoint(dir, sessionID string) string {
	sum := sha256.Sum256([]byte(filepath.Clean(strings.ToLower(dir))))
	return `\\.\pipe\cetas-peer-` + hex.EncodeToString(sum[:4]) + "-" + sessionID
}

// EndpointWire is the descriptor spelling of a local endpoint.
func EndpointWire(path string) string { return "pipe:" + path }

func localFileName(path string) (*uint16, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	// Win32 APIs do not automatically extend long paths as os.Open does.
	if !strings.HasPrefix(abs, `\\?\`) {
		if strings.HasPrefix(abs, `\\`) {
			abs = `\\?\UNC\` + abs[2:]
		} else {
			abs = `\\?\` + abs
		}
	}
	return windows.UTF16PtrFromString(abs)
}

func openPrivateEntry(path string, access, share, disposition uint32, dir bool) (windows.Handle, error) {
	fail := func(err error) (windows.Handle, error) {
		return windows.InvalidHandle, &os.PathError{Op: "open private peer entry", Path: path, Err: err}
	}
	name, err := localFileName(path)
	if err != nil {
		return fail(err)
	}
	var sa *windows.SecurityAttributes
	if disposition != windows.OPEN_EXISTING {
		sa, err = privateAttributes()
		if err != nil {
			return fail(err)
		}
	}
	flags := uint32(windows.FILE_FLAG_OPEN_REPARSE_POINT)
	if dir {
		flags |= windows.FILE_FLAG_BACKUP_SEMANTICS
	}
	h, err := windows.CreateFile(name, access, share, sa, disposition, flags, 0)
	if err != nil {
		return fail(err)
	}
	kind, err := windows.GetFileType(h)
	var info windows.ByHandleFileInformation
	if err == nil && kind == windows.FILE_TYPE_DISK {
		err = windows.GetFileInformationByHandle(h, &info)
	}
	if err == nil && (kind != windows.FILE_TYPE_DISK || info.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 ||
		(info.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY != 0) != dir || (!dir && info.NumberOfLinks != 1)) {
		err = fmt.Errorf("expected a non-reparse directory or single-link regular file")
	}
	if err == nil {
		sid, sidErr := currentSID()
		if sidErr != nil {
			err = sidErr
		} else {
			err = verifyPrivateSecurity(h, sid)
		}
	}
	if err != nil {
		windows.CloseHandle(h)
		return fail(err)
	}
	return h, nil
}

func currentSID() (*windows.SID, error) {
	u, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return nil, err
	}
	return u.User.Sid, nil
}

func privateSDDL(sid *windows.SID) string {
	id := sid.String()
	return "O:" + id + "D:P(A;;GA;;;" + id + ")"
}

func privateAttributes() (*windows.SecurityAttributes, error) {
	sid, err := currentSID()
	if err != nil {
		return nil, err
	}
	sd, err := windows.SecurityDescriptorFromString(privateSDDL(sid))
	if err != nil {
		return nil, err
	}
	return &windows.SecurityAttributes{
		Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd,
	}, nil
}

// Verify the owner and that only the current user is granted access. It is not
// enough to verify that the current process can open a handle: a permissive
// DACL or an entry owned by a different user would also allow that.
func verifyPrivateSecurity(h windows.Handle, sid *windows.SID) error {
	sd, err := windows.GetSecurityInfo(h, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return err
	}
	owner, _, err := sd.Owner()
	if err != nil || owner == nil || !owner.Equals(sid) {
		return fmt.Errorf("peer entry owner SID does not match the current user")
	}
	control, _, err := sd.Control()
	if err != nil {
		return err
	}
	dacl, _, err := sd.DACL()
	if err != nil || control&windows.SE_DACL_PROTECTED == 0 || dacl == nil || dacl.AceCount != 1 {
		return fmt.Errorf("peer entry must have a protected current-user-only DACL")
	}
	var ace *windows.ACCESS_ALLOWED_ACE
	if err := windows.GetAce(dacl, 0, &ace); err != nil {
		return err
	}
	if ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE || ace.Header.AceFlags != 0 ||
		!(*windows.SID)(unsafe.Pointer(&ace.SidStart)).Equals(sid) {
		return fmt.Errorf("peer entry must grant access only to the current user SID")
	}
	return nil
}
