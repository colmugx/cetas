package tui

import (
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
)

const exitConfirmWindow = 2 * time.Second

// SessionID exposes the active session to the composition root so the normal
// exit path can print it after Bubble Tea has restored the main screen.
func (m model) SessionID() string { return m.session }

func Farewell(session string) string {
	if strings.TrimSpace(session) == "" {
		session = i18n.T("exit.no_session")
	}
	return i18n.Format("exit.farewell", map[string]any{"session": session})
}

func (m *model) handleExitInterrupt(now time.Time) tea.Cmd {
	if !m.exitConfirmAt.IsZero() && now.Sub(m.exitConfirmAt) <= exitConfirmWindow {
		m.exitConfirmAt = time.Time{}
		m.exitConfirmPrevStatus = ""
		m.status = ""
		return tea.Quit
	}
	m.exitConfirmPrevStatus = m.status
	m.exitConfirmAt = now
	m.status = i18n.T("status.exit_confirm")
	return nil
}

func (m *model) expireExitConfirm(now time.Time) {
	if m.exitConfirmAt.IsZero() || now.Before(m.exitConfirmAt.Add(exitConfirmWindow)) {
		return
	}
	if m.status == i18n.T("status.exit_confirm") {
		m.status = m.exitConfirmPrevStatus
	}
	m.exitConfirmAt = time.Time{}
	m.exitConfirmPrevStatus = ""
}
