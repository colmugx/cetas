package tui

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/colmugx/cetas/cetas-go/internal/tui/overlays"
	"github.com/colmugx/cetas/cetas-go/internal/wire"
	sb "github.com/colmugx/posoco-extension/posoco-ext-session-bridge/go"
)

func TestNewLeavesReadOnlySession(t *testing.T) {
	for _, tc := range []struct {
		name      string
		connected bool
		complete  func() any
	}{
		{"connected", true, func() any {
			return eventBatchResult{events: []wire.Event{event(`{"type":"session.switched","session_id":"fresh","fresh":true}`)}}
		}},
		{"disconnected", false, func() any {
			return commandResult{name: "new_session", payload: json.RawMessage(`{"session_id":"fresh"}`)}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			host := &sessionCatalogHost{}
			m := sessionPickerModel(t, host)
			m.session, m.remoteSessionID = "remote", "remote"
			if tc.connected {
				m.remoteObserver = fakeBridgeOwner(t, "remote")
			}
			m.textarea.SetValue("/new")
			cmd := m.submitEditor()
			if cmd == nil {
				t.Fatal("observer could not request a fresh session")
			}
			_ = cmd()
			if !host.sent("switch_session") || m.remoteSessionID != "remote" {
				t.Fatal("fresh request did not preserve the old attachment pending confirmation")
			}
			next, _ := m.Update(tc.complete())
			m = next.(model)
			if m.session != "fresh" || m.remoteSessionID != "" || m.remoteObserver != nil || m.switchInFlight != "" {
				t.Fatal("confirmed switch retained the old observer state")
			}
			m.textarea.SetValue("resume work")
			cmd = m.submitEditor()
			if cmd == nil {
				t.Fatal("new session still rejected prompts")
			}
			_ = cmd()
			last := host.requests[len(host.requests)-1]
			if last.command != "turn_start" || last.args["session_id"] != "fresh" {
				t.Fatalf("turn not routed to fresh session: %#v", last)
			}
		})
	}
}

func TestReadOnlyToLocalSwitchKeepsOldObserverUntilConfirmed(t *testing.T) {
	host := &sessionCatalogHost{}
	m := sessionPickerModel(t, host)
	m.session, m.remoteSessionID, m.switchInFlight = "remote", "remote", "history"
	m.remoteObserver = fakeBridgeOwner(t, "remote")
	old := m.remoteObserver
	next, cmd := m.Update(remoteAttachResult{sessionID: "history", entry: overlays.SessionEntry{ID: "history", Current: true}, err: sb.ErrSessionNotComposed})
	m = next.(model)
	if cmd == nil || m.remoteObserver != old || m.switchInFlight != "history" {
		t.Fatal("starting a local switch detached the old observer")
	}
	next, _ = m.Update(eventBatchResult{events: []wire.Event{event(`{"type":"session.switch_failed","target":"history","detail":"could not open journal"}`)}})
	m = next.(model)
	if m.session != "remote" || m.remoteObserver != old || m.switchInFlight != "" || !strings.Contains(m.err, "could not open journal") {
		t.Fatal("failed switch did not preserve the attachment and release the navigation lock")
	}
	m.switchInFlight = "history"
	next, _ = m.Update(eventBatchResult{events: []wire.Event{event(`{"type":"session.switched","session_id":"history"}`)}})
	m = next.(model)
	next, _ = m.Update(remoteEventResult{observer: old, err: errString("old stream stopped")})
	m = next.(model)
	if m.session != "history" || m.remoteSessionID != "" || m.switchInFlight != "" || strings.Contains(m.err, "old stream") {
		t.Fatal("late observer event obscured the successful local switch")
	}
}

func TestBrowsingSessionCatalogDoesNotComposeAgents(t *testing.T) {
	host := &sessionCatalogHost{total: 3, cwd: "/workspace/demo"}
	m := sessionPickerModel(t, host)
	first := sessionRequest(t, m.openSessionPicker())
	_, cmd := m.update(first)
	if cmd != nil {
		t.Fatal("installing the catalog queued additional work")
	}
	if host.sent("session_prefetch") {
		t.Fatal("viewing the catalog opened a session writer")
	}
}
