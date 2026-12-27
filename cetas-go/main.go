// Cetas Go's composition root. Terminal presentation lives in internal/tui;
// MoonBit/Posoco remains the authority for sessions, tools and permissions.
package main

import (
	"context"
	"fmt"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"sync/atomic"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/colorprofile"
	bridge "github.com/colmugx/cetas/cetas-go/go_bridge"
	"github.com/colmugx/cetas/cetas-go/harness"
	"github.com/colmugx/cetas/cetas-go/internal/tui"
)

var version = "0.15.0"

const usage = `Cetas agent

Usage:
  cetas [flags] [prompt...]       start the terminal UI (optionally with an initial prompt)
  cetas tui [flags] [prompt...]   same, spelled out
  cetas -p "<prompt>"             start the terminal UI and submit <prompt> on startup
  cetas -s <id> [prompt...]       resume session <id> in the terminal UI
  cetas acp [args...]             replace this process with cetas-acp
  cetas run [args...]             replace this process with cetas-run
  cetas --version                 print the version
  cetas --help                    this help

Flags (TUI mode):
  -p, --prompt <text>             initial message to submit automatically once ready
  -s, --session <id>              session ID to resume on startup

Inside the UI: /help`

type cliAction int

const (
	actionTUI cliAction = iota
	actionVersion
	actionHelp
	actionSubcommand
)

type parsedCLI struct {
	action     cliAction
	subcommand string
	subArgs    []string
	tuiOpts    tui.LaunchOptions
}

func parseCLI(args []string) (parsedCLI, error) {
	for len(args) > 0 && args[0] == "tui" {
		args = args[1:]
	}
	if len(args) > 0 {
		switch args[0] {
		case "--version", "-version", "-v":
			return parsedCLI{action: actionVersion}, nil
		case "--help", "-h", "-help", "help":
			return parsedCLI{action: actionHelp}, nil
		case "acp", "run":
			return parsedCLI{
				action:     actionSubcommand,
				subcommand: args[0],
				subArgs:    args[1:],
			}, nil
		}
	}
	var promptFlag string
	var hasPromptFlag bool
	var sessionID string
	var positional []string
	afterDoubleDash := false

	for i := 0; i < len(args); i++ {
		arg := args[i]
		if afterDoubleDash {
			positional = append(positional, arg)
			continue
		}
		switch {
		case arg == "--":
			afterDoubleDash = true
		case arg == "--version" || arg == "-version" || arg == "-v":
			return parsedCLI{action: actionVersion}, nil
		case arg == "--help" || arg == "-h" || arg == "-help":
			return parsedCLI{action: actionHelp}, nil
		case arg == "-p" || arg == "--prompt":
			if i+1 >= len(args) || args[i+1] == "--" {
				return parsedCLI{}, fmt.Errorf("%s requires a value (<prompt>)", arg)
			}
			i++
			promptFlag = args[i]
			hasPromptFlag = true
		case strings.HasPrefix(arg, "--prompt="):
			promptFlag = strings.TrimPrefix(arg, "--prompt=")
			hasPromptFlag = true
		case arg == "-s" || arg == "--session":
			if i+1 >= len(args) || args[i+1] == "--" {
				return parsedCLI{}, fmt.Errorf("%s requires a value (<session id>)", arg)
			}
			i++
			sessionID = args[i]
		case strings.HasPrefix(arg, "--session="):
			sessionID = strings.TrimPrefix(arg, "--session=")
		case strings.HasPrefix(arg, "-"):
			return parsedCLI{}, fmt.Errorf("unknown flag %q", arg)
		default:
			positional = append(positional, arg)
		}
	}

	positionalPrompt := strings.TrimSpace(strings.Join(positional, " "))
	if hasPromptFlag && positionalPrompt != "" {
		return parsedCLI{}, fmt.Errorf("--prompt (-p) and positional prompt arguments cannot be combined")
	}
	prompt := positionalPrompt
	if hasPromptFlag {
		prompt = strings.TrimSpace(promptFlag)
	}
	return parsedCLI{
		action: actionTUI,
		tuiOpts: tui.LaunchOptions{
			InitialPrompt:  prompt,
			InitialSession: strings.TrimSpace(sessionID),
		},
	}, nil
}

func main() {
	bridge.MaybeDispatchFuwabox(os.Args)
	// Soft Go-side ceiling: the GC paces harder as the heap approaches it
	// instead of doubling freely, which keeps the resident set tight under
	// long sessions without any startup cost. Live heap is single-digit MiB at
	// boot and tens of MiB under load; 64 MiB leaves full transcript headroom
	// while bounding the growth the default GOGC pacing would allow.
	debug.SetMemoryLimit(64 << 20)
	args := os.Args[1:]
	home, homeErr := os.UserHomeDir()
	if homeErr != nil {
		fmt.Fprintln(os.Stderr, homeErr)
		os.Exit(2)
	}
	locale, rest, localeErr := i18n.Resolve(args, os.Getenv, home)
	if localeErr != nil {
		fmt.Fprintln(os.Stderr, localeErr)
		os.Exit(2)
	}
	i18n.Set(locale)
	parsed, err := parseCLI(rest)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cetas: %v\n\n%s\n", err, usage)
		os.Exit(2)
	}
	switch parsed.action {
	case actionVersion:
		fmt.Println("cetas " + version)
		return
	case actionHelp:
		fmt.Println(usage)
		return
	case actionSubcommand:
		launch(parsed.subcommand, parsed.subArgs)
		return
	case actionTUI:
		runTUI(parsed.tuiOpts)
	}
}

// launch replaces this process with a sibling mode binary. The two modes own
// their own stdio protocol (ACP JSON-RPC, run's stdin task), their own exit
// status and their own signal handling: nothing survives here to relay or
// confuse them, and `cetas acp` never leaves a supervising parent behind.
func launch(mode string, args []string) {
	name := "cetas-" + mode
	path, err := resolveSibling(name)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cetas: %v\n%s must sit next to cetas; install.sh installs all three.\n", err, name)
		os.Exit(1)
	}
	if err := replaceProcess(path, append([]string{name}, args...)); err != nil {
		fmt.Fprintf(os.Stderr, "cetas: cannot start %s: %v\n", name, err)
		os.Exit(1)
	}
}

// resolveSibling prefers the directory this executable was installed into, so
// an install directory wins over an unrelated copy earlier on PATH.
func resolveSibling(name string) (string, error) {
	// Go does not implicitly add PATHEXT when probing os.Stat on Windows.
	// Prefer the actual .exe next to cetas rather than falling through to
	// LookPath, which can reject a relative result with exec.ErrDot.
	binary := name
	if runtime.GOOS == "windows" && filepath.Ext(binary) == "" {
		binary += ".exe"
	}
	if self, err := os.Executable(); err == nil {
		candidate := filepath.Join(filepath.Dir(self), binary)
		if info, statErr := os.Stat(candidate); statErr == nil && !info.IsDir() {
			return candidate, nil
		}
	}
	return exec.LookPath(binary)
}

func runTUI(opts tui.LaunchOptions) {
	lifetime, cancel := context.WithCancel(context.Background())
	defer cancel()
	var active atomic.Pointer[harness.Host]
	closeHost := func(host *harness.Host) error {
		ctx, done := context.WithTimeout(context.Background(), 15*time.Second)
		defer done()
		return host.Close(ctx)
	}
	startup := func() (tui.Runtime, bool, error) {
		ctx, done := context.WithTimeout(lifetime, 30*time.Second)
		defer done()
		host, err := harness.Start(ctx)
		if err != nil {
			return nil, false, err
		}
		active.Store(host)
		// Quit may win the startup race. The owner still closes the late runtime.
		if lifetime.Err() != nil {
			if err := closeHost(host); err != nil {
				return nil, false, err
			}
			return nil, false, lifetime.Err()
		}
		return host, host.NeedsSetup(), nil
	}
	// Match the input coalescer's ~16ms cadence. FPS only caps renderer flushes;
	// startupInputFilter is what prevents raw wheel bursts from rebuilding a
	// View per report. Idle application work remains demand-scheduled.

	// Bubble Tea's renderer decides which SGR forms reach the terminal. Fix the
	// startup profile once, before the first frame, so a muxed terminal that
	// explicitly advertises truecolor is not rendered with a 256-color guess.
	env := os.Environ()
	profile := startupColorProfile(colorprofile.Detect(os.Stdout, env), env)
	startProfileEndpoint()
	final, err := tea.NewProgram(tui.NewWithOptions(startup, version, opts), tea.WithFPS(60), tea.WithColorProfile(profile), tea.WithFilter(startupInputFilter(profile, env))).Run()
	if presentation, ok := final.(interface{ Close() }); ok {
		presentation.Close()
	}
	if err == nil {
		if reporter, ok := final.(interface{ SessionID() string }); ok {
			fmt.Fprintln(os.Stdout, tui.Farewell(reporter.SessionID()))
		}
	}
	cancel()
	if host := active.Load(); host != nil {
		if closeErr := closeHost(host); closeErr != nil {
			fmt.Fprintln(os.Stderr, "shutdown:", closeErr)
			if err == nil {
				err = closeErr
			}
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
