//go:build linux || darwin

package peertransport

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestCrossProcessUnixSocket(t *testing.T) {
	path := filepath.Join(t.TempDir(), "p", "s")
	ln, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	st, err := os.Stat(path)
	if err != nil || st.Mode().Perm() != 0600 || st.Mode()&os.ModeSocket == 0 {
		t.Fatalf("socket mode/type: %v, %v", st, err)
	}

	cmd := helperCommand("dial", path)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer cmd.Process.Kill()
	_ = ln.(*authenticatedListener).Listener.(*net.UnixListener).SetDeadline(time.Now().Add(5 * time.Second))
	conn, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	payload, err := ReadFrame(bufio.NewReader(conn))
	conn.Close()
	if err != nil || string(payload) != `{"value":"cross-process"}` {
		t.Fatalf("received %q, %v", payload, err)
	}
	if err := cmd.Wait(); err != nil {
		t.Fatal(err)
	}
}

func TestBoundedFrame(t *testing.T) {
	if err := WriteFrame(io.Discard, make([]byte, MaxFrameBytes+1)); err == nil {
		t.Fatal("oversized frame accepted")
	}
	r := bufio.NewReader(strings.NewReader(strings.Repeat("x", MaxFrameBytes+1)))
	if _, err := ReadFrame(r); err == nil || !strings.Contains(err.Error(), "exceeds") {
		t.Fatalf("unexpected oversized read: %v", err)
	}
}

func TestNDJSONStream(t *testing.T) {
	line := strings.Repeat("x", MaxFrameBytes)
	r := bufio.NewReader(strings.NewReader(line + "\n{}\n{"))
	for _, want := range []string{line, "{}"} {
		got, err := ReadFrame(r)
		if err != nil || string(got) != want {
			t.Fatalf("frame has %d bytes, expected %d: %v", len(got), len(want), err)
		}
	}
	if _, err := ReadFrame(r); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("unterminated frame: %v", err)
	}
	if err := WriteFrame(io.Discard, []byte("{}\n{}")); err == nil {
		t.Fatal("multi-line payload accepted")
	}
}

func TestLeaseRefusesSymlink(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "p")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(dir, "target")
	if err := os.WriteFile(target, nil, 0600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "lease")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	if _, err := AcquireLease(link); err == nil {
		t.Fatal("lease followed symlink")
	}
}

func TestProbeDoesNotCreateMissingLease(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "p")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "missing.lock")
	if active, err := LeaseActive(path); err != nil || active {
		t.Fatalf("missing lease: active=%t, err=%v", active, err)
	}
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("probe created a file: %v", err)
	}
}

func TestLeasedSocketRecovery(t *testing.T) {
	// MKdtemp's path and the leaf lengths matter on Darwin's short sun_path.
	dir, err := os.MkdirTemp("", "ps")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	path := PeerEndpoint(dir, "s")
	leasePath := filepath.Join(dir, "s.lock")

	t.Run("owner crash leaves a recoverable socket", func(t *testing.T) {
		ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
		if err != nil {
			t.Fatal(err)
		}
		ln.SetUnlinkOnClose(false)
		if err := ln.Close(); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(path, 0600); err != nil {
			t.Fatal(err)
		}
		if ln, err := Listen(path); err == nil {
			ln.Close()
			t.Fatal("listen without a lease replaced a stale socket")
		}
		lease, err := AcquireLease(leasePath)
		if err != nil {
			t.Fatal(err)
		}
		defer lease.Close()
		rebound, err := lease.Listen(path)
		if err != nil {
			t.Fatal(err)
		}
		defer rebound.Close()
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		c, err := Dial(ctx, path)
		if err != nil {
			t.Fatal(err)
		}
		c.Close()
	})

	t.Run("keep live and unverified entries", func(t *testing.T) {
		lease, err := AcquireLease(leasePath)
		if err != nil {
			t.Fatal(err)
		}
		defer lease.Close()
		live, err := Listen(path)
		if err != nil {
			t.Fatal(err)
		}
		if ln, err := lease.Listen(path); err == nil {
			ln.Close()
			t.Error("replaced a live socket")
		}
		if err := live.Close(); err != nil {
			t.Fatal(err)
		}

		other := filepath.Join(dir, "other")
		if err := os.WriteFile(other, []byte("sentinel"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(other, path); err != nil {
			t.Fatal(err)
		}
		if ln, err := lease.Listen(path); err == nil {
			ln.Close()
			t.Error("replaced a symlink")
		}
		if dest, err := os.Readlink(path); err != nil || dest != other {
			t.Fatalf("symlink changed: %q, %v", dest, err)
		}
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("sentinel"), 0600); err != nil {
			t.Fatal(err)
		}
		if ln, err := lease.Listen(path); err == nil {
			ln.Close()
			t.Error("replaced a regular file")
		}
		if b, err := os.ReadFile(path); err != nil || string(b) != "sentinel" {
			t.Fatalf("regular file changed: %q, %v", b, err)
		}
	})
}
