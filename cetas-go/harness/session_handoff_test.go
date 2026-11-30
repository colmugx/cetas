package harness

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	sb "github.com/colmugx/posoco-extension/posoco-ext-session-bridge/go"
)

func sessionHandoffEvent(t *testing.T, ctx context.Context, events <-chan Event, kind string) json.RawMessage {
	t.Helper()
	return sessionHandoffEventFor(t, ctx, events, kind, "")
}

func sessionHandoffEventFor(t *testing.T, ctx context.Context, events <-chan Event, kind, sessionID string) json.RawMessage {
	t.Helper()
	for {
		select {
		case evt, ok := <-events:
			if !ok {
				t.Fatalf("runtime stopped before %s", kind)
			}
			if sessionID != "" && !strings.Contains(string(evt.Raw), `"session_id":"`+sessionID+`"`) {
				continue
			}
			if evt.Type == kind {
				return evt.Raw
			}
			if evt.Type == "session.switch_failed" || evt.Type == "turn.failed" {
				t.Fatalf("waiting for %s: %s", kind, evt.Raw)
			}
		case <-ctx.Done():
			t.Fatalf("waiting for %s: %v", kind, ctx.Err())
		}
	}
}

func nativeHandoffChild(ctx context.Context, sessionID, mode string) *exec.Cmd {
	child := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWritableSessionHandoffChild$")
	child.Env = append(os.Environ(), "CETAS_TEST_HANDOFF_SESSION="+sessionID, "CETAS_TEST_HANDOFF_MODE="+mode)
	return child
}

func checkNativeSessionHandoff(t *testing.T, ctx context.Context, host *Host, events <-chan Event, sessionID string, busy bool) {
	t.Helper()
	if _, err := host.Request(ctx, "switch_session", nil); err != nil {
		t.Fatal(err)
	}
	switched := sessionHandoffEvent(t, ctx, events, "session.switched")
	var current struct {
		ID string `json:"session_id"`
	}
	if err := json.Unmarshal(switched, &current); err != nil || current.ID == "" || current.ID == sessionID {
		t.Fatalf("owner did not leave %q: %s (%v)", sessionID, switched, err)
	}
	if busy {
		if output, err := nativeHandoffChild(ctx, sessionID, "blocked").CombinedOutput(); err != nil {
			t.Fatalf("a detached running session was not protected: %v\n%s", err, output)
		}
		return
	}
	if _, err := host.Request(ctx, "session_catalog", map[string]any{"scope": "current"}); err != nil {
		t.Fatal(err)
	}
	if _, err := host.Request(ctx, "session_prefetch", map[string]any{"session_id": sessionID}); err != nil {
		t.Fatal(err)
	}
	if output, err := nativeHandoffChild(ctx, sessionID, "writable").CombinedOutput(); err != nil {
		t.Fatalf("second process could not resume while the first remained open: %v\n%s", err, output)
	}
	state, err := host.Request(ctx, "runtime_state", nil)
	if err != nil || !strings.Contains(string(state), current.ID) {
		t.Fatalf("second process disturbed the first: %s (%v)", state, err)
	}
}

func TestWritableSessionHandoffChild(t *testing.T) {
	sessionID := os.Getenv("CETAS_TEST_HANDOFF_SESSION")
	if sessionID == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	host, err := Start(ctx)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		closeCtx, stop := context.WithTimeout(context.Background(), 5*time.Second)
		defer stop()
		if err := host.Close(closeCtx); err != nil {
			t.Errorf("close second host: %v", err)
		}
	})
	mode := os.Getenv("CETAS_TEST_HANDOFF_MODE")
	viewer, observeErr := host.ObserveSession(ctx, sessionID)
	if viewer != nil {
		defer viewer.Close()
	}
	if mode == "blocked" {
		if observeErr != nil && !errors.Is(observeErr, sb.ErrSessionNotComposed) {
			t.Fatalf("observe active owner: %v", observeErr)
		}
		if _, err := host.Request(ctx, "switch_session", map[string]any{"id": sessionID}); err != nil {
			t.Fatal(err)
		}
		frame := sessionHandoffEvent(t, ctx, host.Events(), "session.switch_failed")
		if !strings.Contains(string(frame), "session is still in use by another Cetas") {
			t.Fatalf("wrong writer conflict: %s", frame)
		}
		return
	}
	if observeErr == nil {
		t.Fatal("idle historical session still opens as a read-only observer")
	}
	if !errors.Is(observeErr, sb.ErrSessionNotComposed) {
		t.Fatalf("owner did not release the historical session: %v", observeErr)
	}
	if _, err := host.Request(ctx, "switch_session", map[string]any{"id": sessionID}); err != nil {
		t.Fatal(err)
	}
	sessionHandoffEventFor(t, ctx, host.Events(), "session.switched", sessionID)
	if _, err := host.Request(ctx, "turn_start", map[string]any{"prompt": "Continue the resumed session", "session_id": sessionID}); err != nil {
		t.Fatal(err)
	}
	sessionHandoffEventFor(t, ctx, host.Events(), "turn.completed", sessionID)
	if output, err := nativeHandoffChild(ctx, sessionID, "blocked").CombinedOutput(); err != nil {
		t.Fatalf("third process was not excluded from the second process's journal: %v\n%s", err, output)
	}
}
