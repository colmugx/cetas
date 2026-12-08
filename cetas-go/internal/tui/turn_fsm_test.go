package tui

import (
	"testing"

	"github.com/colmugx/cetas/cetas-go/internal/wire"
)

func TestTurnFSMAutonomousWakeupAndRateLimitResumeSettleToIdle(t *testing.T) {
	m := newModel()
	m.session = "s-resume"

	// Autonomous turn starts (no prior submitEditor / turn.accepted).
	m.applyEvent(wire.Event{Raw: []byte(`{"type":"turn.started","session_id":"s-resume"}`)})
	if !m.running || m.turnFSM.phase != turnPhaseRunning {
		t.Fatalf("expected running after autonomous turn.started, running=%v phase=%s", m.running, m.turnFSM.phase)
	}
	if ps := m.projectProgramStatus(); ps.state != "working" {
		t.Fatalf("expected OSC 7501 working during autonomous turn, got %+v", ps)
	}

	m.applyEvent(wire.Event{Raw: []byte(`{"type":"assistant.text_delta","session_id":"s-resume","delta":"continued answer"}`)})
	m.applyEvent(wire.Event{Raw: []byte(`{"type":"turn.completed","session_id":"s-resume","text":"continued answer"}`)})

	if m.running || m.aborting || m.turnFSM.phase != turnPhaseIdle {
		t.Fatalf("expected idle after autonomous turn.completed, running=%v aborting=%v phase=%s", m.running, m.aborting, m.turnFSM.phase)
	}
	if ps := m.projectProgramStatus(); ps.state != "done" {
		t.Fatalf("expected OSC 7501 done after autonomous turn.completed, got %+v", ps)
	}
	if len(m.transcript) != 1 || m.transcript[0] != "continued answer" {
		t.Fatalf("expected assistant reply in transcript, got %#v", m.transcript)
	}
}

func TestTurnFSMIdleSnapshotRecoversStuckRunningState(t *testing.T) {
	m := newModel()
	m.session = "s-snap"

	m.applyEvent(wire.Event{Raw: []byte(`{"type":"turn.started","session_id":"s-snap"}`)})
	if !m.running {
		t.Fatal("expected running after turn.started")
	}

	// Even if a terminal frame were dropped, an authoritative busy=false snapshot
	// must transition the FSM back to Idle and clear working status.
	m.applyEvent(wire.Event{Raw: []byte(`{"type":"session.snapshot","session_id":"s-snap","busy":false}`)})
	if m.running || m.aborting || m.turnFSM.phase != turnPhaseIdle {
		t.Fatalf("expected idle after busy=false snapshot, running=%v aborting=%v phase=%s", m.running, m.aborting, m.turnFSM.phase)
	}
	if ps := m.projectProgramStatus(); ps.state != "idle" {
		t.Fatalf("expected OSC 7501 idle after busy=false snapshot, got %+v", ps)
	}
}

func TestTurnFSMRetryAndAbortTransitions(t *testing.T) {
	var fsm turnFSM
	fsm.OnSubmit()
	if fsm.phase != turnPhaseRunning {
		t.Fatalf("expected running, got %s", fsm.phase)
	}
	fsm.OnRetrying("retrying 1/3 (503) in 2s")
	if fsm.phase != turnPhaseRetrying || fsm.RetryDetail() != "retrying 1/3 (503) in 2s" {
		t.Fatalf("expected retrying with detail, got phase=%s detail=%q", fsm.phase, fsm.RetryDetail())
	}
	if !fsm.OnAbortRequested() {
		t.Fatal("expected first abort request to succeed")
	}
	if fsm.phase != turnPhaseCancelling || fsm.OnAbortRequested() {
		t.Fatalf("expected cancelling and deduped second abort, got %s", fsm.phase)
	}
	fsm.OnTurnCancelled()
	if fsm.IsBusy() || fsm.IsAborting() || fsm.phase != turnPhaseIdle {
		t.Fatalf("expected idle after cancel, got %s", fsm.phase)
	}
}
