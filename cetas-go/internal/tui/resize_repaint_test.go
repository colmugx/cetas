package tui

import (
	"testing"

	tea "charm.land/bubbletea/v2"
)

// A terminal that re-exposed itself while we were unfocused cannot be trusted to
// still show our cells, and the resize signal does not always follow a lock
// screen or a display switch: focus must go back to the tty for the grid.
func TestFocusReQueriesTheTerminalGrid(t *testing.T) {
	m := newModel()
	defer m.Close()
	m.width, m.height = 100, 30
	_, cmd := m.update(tea.FocusMsg{})
	if cmd == nil {
		t.Fatal("focus returned no command")
	}
	if got := cmd(); got != tea.RequestWindowSize() {
		t.Fatalf("focus produced %T, want a window-size query", got)
	}
}

// The resize arrives, the grid did not change, and the frame is byte-identical:
// a diff renderer would write nothing while the screen stays wrong.
func TestSameGeometryResizeForcesOneRepaint(t *testing.T) {
	m := newModel()
	defer m.Close()
	m.width, m.height = 100, 30
	_, cmd := m.update(tea.WindowSizeMsg{Width: 100, Height: 30})
	if cmd == nil {
		t.Fatal("same-size resize returned no command")
	}
	if got := cmd(); got != tea.ClearScreen() {
		t.Fatalf("same-size resize produced %T, want a clear-screen", got)
	}
	// A repaint must not ask for the grid again, or the answer would schedule
	// the next repaint forever.
	for _, message := range []tea.Msg{tea.ClearScreen(), tea.RequestWindowSize()} {
		if _, next := m.update(message); next != nil {
			if produced := next(); produced == tea.RequestWindowSize() {
				t.Fatalf("%T re-armed the size query", message)
			}
		}
	}
}

func TestChangedGeometryResizeNeedsNoExtraRepaint(t *testing.T) {
	m := newModel()
	defer m.Close()
	m.width, m.height = 100, 30
	next, cmd := m.update(tea.WindowSizeMsg{Width: 60, Height: 20})
	if cmd != nil {
		t.Fatalf("resize produced %T, want no command", cmd())
	}
	if resized := next.(model); resized.width != 60 || resized.height != 20 {
		t.Fatalf("resize not adopted: %dx%d", resized.width, resized.height)
	}
}

func TestFrameReportsTerminalFocus(t *testing.T) {
	m := newModel()
	defer m.Close()
	m.width, m.height = 80, 24
	if !m.renderView().ReportFocus {
		t.Fatal("frame does not request focus reporting")
	}
}

func TestCtrlLRepaintsTheWholeFrame(t *testing.T) {
	m := newModel()
	defer m.Close()
	m.width, m.height = 80, 24
	_, cmd := m.update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	if cmd == nil {
		t.Fatal("ctrl+l returned no command")
	}
	if got := cmd(); got != tea.ClearScreen() {
		t.Fatalf("ctrl+l produced %T, want a clear-screen", got)
	}
}
