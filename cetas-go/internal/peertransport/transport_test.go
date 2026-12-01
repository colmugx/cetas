//go:build linux || darwin || windows

package peertransport

import (
	"bufio"
	"context"
	"errors"
	"fmt"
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
