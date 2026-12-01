//go:build linux || darwin

package peertransport

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestProcessHelper(t *testing.T) {
	mode := os.Getenv("CETAS_PEER_HELPER")
	if mode == "" {
		return
	}
	switch mode {
	case "lease":
		l, err := AcquireLease(os.Getenv("CETAS_PEER_PATH"))
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
		fmt.Fprintln(os.Stdout, "held")
		_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
		l.Close()
	case "dial":
		c, err := Dial(context.Background(), os.Getenv("CETAS_PEER_PATH"))
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(3)
		}
		defer c.Close()
		if err := WriteFrame(c, []byte(`{"value":"cross-process"}`)); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(4)
		}
	case "check-lease":
		_, err := AcquireLease(os.Getenv("CETAS_PEER_PATH"))
		if !errors.Is(err, ErrLeaseHeld) {
			fmt.Fprintf(os.Stderr, "wanted ErrLeaseHeld, got %v", err)
			os.Exit(5)
		}
	default:
		os.Exit(6)
	}
	os.Exit(0)
}

func helperCommand(mode, path string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], "-test.run=^TestProcessHelper$")
	cmd.Env = append(os.Environ(), "CETAS_PEER_HELPER="+mode, "CETAS_PEER_PATH="+path)
	return cmd
}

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

func TestKernelLeaseAcrossProcessesAndCrashRelease(t *testing.T) {
	path := filepath.Join(t.TempDir(), "p", "owner.lock")
	cmd := helperCommand("lease", path)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer stdin.Close()
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	})
	ready := make(chan string, 1)
	go func() { line, _ := bufio.NewReader(stdout).ReadString('\n'); ready <- line }()
	select {
	case line := <-ready:
		if strings.TrimSpace(line) != "held" {
			t.Fatalf("lease helper: %q", line)
		}
	case <-time.After(5 * time.Second):
		cmd.Process.Kill()
		t.Fatal("lease helper did not start")
	}
	if active, err := LeaseActive(path); err != nil || !active {
		t.Fatalf("expected live owner: active=%t, err=%v", active, err)
	}
	check := helperCommand("check-lease", path)
	if output, err := check.CombinedOutput(); err != nil {
		t.Fatalf("second process did not observe the held lease: %s: %v", output, err)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	if active, err := LeaseActive(path); err != nil || active {
		t.Fatalf("expected stale lease: active=%t, err=%v", active, err)
	}
	lease, err := AcquireLease(path)
	if err != nil {
		t.Fatalf("kernel did not release lease after owner death: %v", err)
	}
	lease.Close()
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
