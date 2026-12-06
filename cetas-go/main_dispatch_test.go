//go:build unix

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestParseCLIDirectPromptAndSessionFlags(t *testing.T) {
	cases := []struct {
		name           string
		args           []string
		wantAction     cliAction
		wantSubcommand string
		wantPrompt     string
		wantSession    string
		wantErr        string
	}{
		{
			name:       "default empty tui",
			args:       nil,
			wantAction: actionTUI,
		},
		{
			name:       "explicit tui subcommand with positional prompt",
			args:       []string{"tui", "fix", "the", "failing", "test"},
			wantAction: actionTUI,
			wantPrompt: "fix the failing test",
		},
		{
			name:       "direct positional prompt",
			args:       []string{"review PR #202"},
			wantAction: actionTUI,
			wantPrompt: "review PR #202",
		},
		{
			name:       "short -p flag and -s session",
			args:       []string{"-s", "cetas-42", "-p", "continue step 2"},
			wantAction: actionTUI,
			wantPrompt: "continue step 2",
			wantSession: "cetas-42",
		},
		{
			name:        "long --prompt= and --session=",
			args:        []string{"--session=cetas-99", "--prompt=audit auth"},
			wantAction:  actionTUI,
			wantPrompt:  "audit auth",
			wantSession: "cetas-99",
		},
		{
			name:       "double-dash allows flag-like prompt text",
			args:       []string{"--session", "cetas-7", "--", "--version", "check"},
			wantAction: actionTUI,
			wantPrompt: "--version check",
			wantSession: "cetas-7",
		},
		{
			name:           "run subcommand passes trailing args through untouched",
			args:           []string{"run", "--yolo", "--", "task"},
			wantAction:     actionSubcommand,
			wantSubcommand: "run",
		},
		{
			name:           "acp subcommand passes trailing args through untouched",
			args:           []string{"acp", "--stdio"},
			wantAction:     actionSubcommand,
			wantSubcommand: "acp",
		},
		{
			name:       "reject combining -p and positional prompt",
			args:       []string{"-p", "first", "second"},
			wantErr:    "cannot be combined",
		},
		{
			name:    "reject unknown flag before --",
			args:    []string{"--bogus"},
			wantErr: "unknown flag",
		},
		{
			name:    "reject missing -p value",
			args:    []string{"-p"},
			wantErr: "requires a value",
		},
		{
			name:    "reject missing --session value",
			args:    []string{"--session", "--", "prompt"},
			wantErr: "requires a value",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseCLI(tc.args)
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("expected error containing %q, got %v", tc.wantErr, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got.action != tc.wantAction {
				t.Fatalf("action = %v, want %v", got.action, tc.wantAction)
			}
			if got.subcommand != tc.wantSubcommand {
				t.Fatalf("subcommand = %q, want %q", got.subcommand, tc.wantSubcommand)
			}
			if got.tuiOpts.InitialPrompt != tc.wantPrompt {
				t.Fatalf("InitialPrompt = %q, want %q", got.tuiOpts.InitialPrompt, tc.wantPrompt)
			}
			if got.tuiOpts.InitialSession != tc.wantSession {
				t.Fatalf("InitialSession = %q, want %q", got.tuiOpts.InitialSession, tc.wantSession)
			}
		})
	}
}

// `cetas acp` and `cetas run` must hand the process over (execve), not fork a
// child: the mode binary inherits the terminal, the process group and the exit
// status directly, and no supervising cetas is left to relay signals.
func TestModesReplaceTheProcessInsteadOfSpawning(t *testing.T) {
	if testing.Short() {
		t.Skip("builds the cgo binary")
	}
	if _, err := exec.LookPath("go"); err != nil {
		t.Skip("go toolchain unavailable")
	}
	dir := t.TempDir()
	binary := filepath.Join(dir, "cetas")
	build := exec.Command("go", "build", "-o", binary, ".")
	build.Stderr = os.Stderr
	if err := build.Run(); err != nil {
		t.Fatalf("build cetas: %v", err)
	}

	for _, mode := range []string{"acp", "run"} {
		t.Run(mode, func(t *testing.T) {
			sibling := filepath.Join(dir, "cetas-"+mode)
			script := "#!/bin/sh\nprintf '%s|%s\\n' \"$$\" \"$*\"\n"
			if err := os.WriteFile(sibling, []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
			defer os.Remove(sibling)

			cmd := exec.Command(binary, mode, "alpha", "beta")
			out, err := cmd.Output()
			if err != nil {
				t.Fatalf("cetas %s: %v", mode, err)
			}
			pid, rest, found := strings.Cut(strings.TrimSpace(string(out)), "|")
			if !found {
				t.Fatalf("sibling did not report itself: %q", out)
			}
			if got, want := pid, strconv.Itoa(cmd.Process.Pid); got != want {
				t.Fatalf("%s ran as pid %s, cetas was %s: that is a subprocess, not a handover", mode, got, want)
			}
			if rest != "alpha beta" {
				t.Fatalf("arguments not passed through: %q", rest)
			}
		})
	}

	t.Run("missing", func(t *testing.T) {
		// A cetas-acp on PATH is a legitimate fallback, so this case needs an
		// empty PATH to mean "not installed at all".
		t.Setenv("PATH", t.TempDir())
		cmd := exec.Command(binary, "acp")
		out, err := cmd.CombinedOutput()
		if err == nil {
			t.Fatal("a missing cetas-acp must fail instead of starting a UI")
		}
		if !strings.Contains(string(out), "cetas-acp") {
			t.Fatalf("failure does not name the missing binary: %q", out)
		}
	})
}
