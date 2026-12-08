package tui

import "strings"

// turnPhase is the explicit finite state of the active session's turn
// lifecycle in the Go TUI. All turn-related busy, abort, retry, and terminal
// transitions flow through turnFSM so autonomous turns (wakeup, rate-limit
// resume) and host-initiated turns always return cleanly to turnPhaseIdle.
type turnPhase int

const (
	turnPhaseIdle turnPhase = iota
	turnPhaseRunning
	turnPhaseRetrying
	turnPhaseCancelling
)

func (p turnPhase) String() string {
	switch p {
	case turnPhaseIdle:
		return "idle"
	case turnPhaseRunning:
		return "running"
	case turnPhaseRetrying:
		return "retrying"
	case turnPhaseCancelling:
		return "cancelling"
	default:
		return "idle"
	}
}

type turnFSM struct {
	phase         turnPhase
	retryDetail   string
	outcome       string
	outcomeDetail string
}

func (f *turnFSM) IsBusy() bool {
	return f.phase != turnPhaseIdle
}

func (f *turnFSM) IsAborting() bool {
	return f.phase == turnPhaseCancelling
}

func (f *turnFSM) IsRetrying() bool {
	return f.phase == turnPhaseRetrying
}

func (f *turnFSM) RetryDetail() string {
	return f.retryDetail
}

func (f *turnFSM) OnSubmit() {
	f.phase = turnPhaseRunning
	f.retryDetail = ""
	f.outcome = ""
	f.outcomeDetail = ""
}

func (f *turnFSM) OnTurnStarted() {
	if f.phase != turnPhaseCancelling {
		f.phase = turnPhaseRunning
	}
	f.retryDetail = ""
	f.outcome = ""
	f.outcomeDetail = ""
}

func (f *turnFSM) OnRetrying(detail string) {
	trimmed := strings.TrimSpace(detail)
	if trimmed == "" {
		if f.phase == turnPhaseRetrying {
			f.phase = turnPhaseRunning
		}
		f.retryDetail = ""
		return
	}
	if f.phase != turnPhaseCancelling {
		f.phase = turnPhaseRetrying
		f.retryDetail = trimmed
	}
}

// OnAbortRequested transitions Running/Retrying -> Cancelling and reports
// whether a new abort RPC should be dispatched. Repeated calls while already
// Cancelling or Idle return false.
func (f *turnFSM) OnAbortRequested() bool {
	if f.phase != turnPhaseRunning && f.phase != turnPhaseRetrying {
		return false
	}
	f.phase = turnPhaseCancelling
	f.retryDetail = ""
	return true
}

func (f *turnFSM) OnTurnCompleted(detail string) {
	f.phase = turnPhaseIdle
	f.retryDetail = ""
	f.outcome = turnDone
	f.outcomeDetail = detail
}

func (f *turnFSM) OnTurnFailed(detail string) {
	f.phase = turnPhaseIdle
	f.retryDetail = ""
	f.outcome = turnFailed
	if strings.TrimSpace(detail) == "" {
		f.outcomeDetail = "Turn failed"
	} else {
		f.outcomeDetail = detail
	}
}

func (f *turnFSM) OnTurnCancelled() {
	f.phase = turnPhaseIdle
	f.retryDetail = ""
	f.outcome = ""
	f.outcomeDetail = ""
}

func (f *turnFSM) OnDispatchRejected() {
	f.phase = turnPhaseIdle
	f.retryDetail = ""
}

// OnSessionSnapshot reconciles the FSM with an authoritative runtime busy
// snapshot. An idle snapshot always clears any lingering running/retrying/
// cancelling phase; a busy snapshot promotes Idle -> Running without
// overriding Cancelling or Retrying.
func (f *turnFSM) OnSessionSnapshot(busy bool) {
	if !busy {
		f.phase = turnPhaseIdle
		f.retryDetail = ""
		return
	}
	if f.phase == turnPhaseIdle {
		f.phase = turnPhaseRunning
	}
}

// OnSessionReset clears all turn state when switching, redirecting, rewinding,
// or detaching from a session.
func (f *turnFSM) OnSessionReset() {
	f.phase = turnPhaseIdle
	f.retryDetail = ""
	f.outcome = ""
	f.outcomeDetail = ""
}

func (f *turnFSM) ClearOutcome() {
	f.outcome = ""
	f.outcomeDetail = ""
}

// syncTurnFlags mirrors turnFSM onto the legacy model fields read across views
// and existing unit tests so there is one source of truth.
func (m *model) syncTurnFlags() {
	m.running = m.turnFSM.IsBusy()
	m.aborting = m.turnFSM.IsAborting()
	m.turnOutcome = m.turnFSM.outcome
	m.turnOutcomeDetail = m.turnFSM.outcomeDetail
}
