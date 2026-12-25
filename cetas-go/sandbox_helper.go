package main

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

const (
	envFuwaboxHelper = "FUWABOX_HELPER"
	envCetasSandbox  = "CETAS_SANDBOX"
)

// bootstrapFuwaboxHelper mirrors Codex CLI's bundled sandbox launcher:
// when a `fuwabox-helper` binary sits beside the `cetas` executable, export
// FUWABOX_HELPER automatically before booting MoonBit or exec'ing sibling
// subcommands (`cetas acp`, `cetas run`), so commands execute inside fuwabox
// with zero manual environment variables.
//
// No extra thread or goroutine is spawned here: MoonBit's native scheduler
// already runs on Go's dedicated locked OS thread in go_bridge/bridge.go, and
// posoco-ext-bash executes sandboxed commands as async subprocesses with
// reparenting-safe process-tree cleanup on timeout or cancellation.
func bootstrapFuwaboxHelper() {
	bootstrapFuwaboxHelperWith(resolveBundledFuwaboxHelper, runtime.GOOS, os.Getenv, os.Setenv)
}

func resolveBundledFuwaboxHelper() string {
	binary := "fuwabox-helper"
	if runtime.GOOS == "windows" {
		binary += ".exe"
	}
	self, err := os.Executable()
	if err != nil {
		return ""
	}
	candidate := filepath.Join(filepath.Dir(self), binary)
	info, statErr := os.Stat(candidate)
	if statErr != nil || info.IsDir() {
		return ""
	}
	return candidate
}

func bootstrapFuwaboxHelperWith(
	locate func() string,
	goos string,
	getenv func(string) string,
	setenv func(string, string) error,
) {
	if strings.TrimSpace(getenv(envFuwaboxHelper)) == "" {
		if bundled := strings.TrimSpace(locate()); bundled != "" {
			_ = setenv(envFuwaboxHelper, bundled)
			// On Linux (15/15 conformance pass), default a bundled helper to
			// fail-closed `required` unless the user explicitly opted out.
			if goos == "linux" && strings.TrimSpace(getenv(envCetasSandbox)) == "" {
				_ = setenv(envCetasSandbox, "required")
			}
		}
	}
}
