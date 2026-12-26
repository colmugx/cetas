package tui

import (
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
)

func ctrlC() tea.KeyPressMsg { return tea.KeyPressMsg{Code: 'c', Mod: tea.ModCtrl} }

func TestCtrlCRequiresTwoPressesWithinWindow(t *testing.T) {
	prev := i18n.Current()
	defer i18n.Set(prev)
	i18n.Set("en-US")

	m := newModel()
	m.status = "ready"
	next, cmd := m.update(ctrlC())
	m = next.(model)
	if cmd != nil {
		t.Fatal("first ctrl+c returned a command")
	}
	if m.exitConfirmAt.IsZero() || m.status != i18n.T("status.exit_confirm") {
		t.Fatalf("first ctrl+c did not arm confirmation: at=%v status=%q", m.exitConfirmAt, m.status)
	}
	if due := m.nextUIWake(m.exitConfirmAt); !due.Equal(m.exitConfirmAt.Add(exitConfirmWindow)) {
		t.Fatalf("confirmation deadline = %v, want %v", due, m.exitConfirmAt.Add(exitConfirmWindow))
	}

	next, cmd = m.update(ctrlC())
	m = next.(model)
	if cmd == nil {
		t.Fatal("second ctrl+c did not quit")
	}
	if _, ok := cmd().(tea.QuitMsg); !ok {
		t.Fatalf("second ctrl+c command = %T, want tea.QuitMsg", cmd())
	}
	if !m.exitConfirmAt.IsZero() || m.status != "" {
		t.Fatalf("second ctrl+c left confirmation state: at=%v status=%q", m.exitConfirmAt, m.status)
	}
}

func TestCtrlCConfirmationExpiresAndRestoresStatus(t *testing.T) {
	prev := i18n.Current()
	defer i18n.Set(prev)
	i18n.Set("en-US")

	m := newModel()
	m.status = "ready"
	next, _ := m.update(ctrlC())
	m = next.(model)
	armed := m.exitConfirmAt
	m.expireExitConfirm(armed.Add(exitConfirmWindow - time.Millisecond))
	if m.exitConfirmAt.IsZero() || m.status != i18n.T("status.exit_confirm") {
		t.Fatal("confirmation expired before its window")
	}
	m.expireExitConfirm(armed.Add(exitConfirmWindow + time.Millisecond))
	if !m.exitConfirmAt.IsZero() || m.status != "ready" {
		t.Fatalf("expired confirmation was not reset: at=%v status=%q", m.exitConfirmAt, m.status)
	}
	next, cmd := m.update(ctrlC())
	m = next.(model)
	if cmd != nil || m.status != i18n.T("status.exit_confirm") {
		t.Fatal("ctrl+c after expiry did not re-arm confirmation")
	}
}

func TestExitCommandStillQuitsImmediately(t *testing.T) {
	m := newModel()
	for _, command := range []string{"/exit", "/quit"} {
		cmd := m.command(command)
		if cmd == nil {
			t.Fatalf("%s returned no command", command)
		}
		if _, ok := cmd().(tea.QuitMsg); !ok {
			t.Fatalf("%s command = %T, want tea.QuitMsg", command, cmd())
		}
	}
}

func TestFarewellIncludesSessionID(t *testing.T) {
	prev := i18n.Current()
	defer i18n.Set(prev)
	i18n.Set("en-US")

	if got := Farewell("session-123"); !strings.Contains(got, "Session: session-123") {
		t.Fatalf("farewell = %q", got)
	}
	if got := Farewell(""); !strings.Contains(got, "Session: "+i18n.T("exit.no_session")) {
		t.Fatalf("empty-session farewell = %q", got)
	}
	if got := (model{session: "session-123"}).SessionID(); got != "session-123" {
		t.Fatalf("SessionID = %q", got)
	}
}
