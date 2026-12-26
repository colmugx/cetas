// Package tui hosts the Cetas terminal in Bubble Tea v2. MoonBit/Posoco
// remains the sole authority for provider, session and turn state.
package tui

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
	ui "github.com/colmugx/cetas/cetas-go/internal/tui/components"
	transcriptui "github.com/colmugx/cetas/cetas-go/internal/tui/transcript"
	"github.com/colmugx/cetas/cetas-go/internal/wire"
)

// runtimeUnavailableReason preserves the actionable boot failure instead of
// replacing an owner/IPC startup error with a misleading Posoco message.
func (m model) runtimeUnavailableReason() string {
	if m.startupFailure != "" {
		return m.startupFailure
	}
	return "Posoco is not connected"
}

// Shared by ordinary Enter and confirmed slash completion; file/skill completion
// deliberately never enters this path.
func (m *model) submitEditor() tea.Cmd {
	value := strings.TrimSpace(m.textarea.Submission())
	if value == "" {
		return nil
	}
	if m.host == nil {
		m.err = m.runtimeUnavailableReason()
		return nil
	}
	command := strings.Fields(value)[0]
	if m.switchInFlight != "" && command != "/exit" && command != "/quit" {
		m.err = "a Session switch is already in progress"
		return nil
	}
	m.textarea.Remember(value)
	m.textarea.Reset()
	if strings.HasPrefix(value, "/") {
		return m.command(value)
	}
	if name, ok := leadingSkillMention(value); ok && m.skillNames[name] {
		m.appendActivatedSkill(name)
	}
	m.appendUser(value)
	// @mentions resolve against the workspace and ride the staged set with pasted
	// images; warnings surface as notices and the text mentions stay in the prompt
	// for provenance.
	attachments, warnings := resolveImageMentions(value, m.surface.cwd)
	attachments = append(append([]imageAttachment{}, m.pendingImages...), attachments...)
	for _, warning := range warnings {
		m.err = warning
	}
	if len(attachments) > 0 {
		if echo := m.transcript[len(m.transcript)-1]; !strings.Contains(echo, "🖼") {
			m.transcript[len(m.transcript)-1] = echo + "  " + strings.TrimSuffix(m.stagedImageSummary(), " — Enter sends, Esc clears")
		}
		// Each attachment also becomes its own block: inline placeholder rows on
		// Ghostty/kitty, the fallback chip line elsewhere.
		for _, attachment := range attachments {
			at := len(m.transcript)
			block := transcriptui.Block{Kind: "image", Text: fmt.Sprintf("🖼 %s (%s)", attachment.Label, formatImageBytes(attachment.Bytes))}
			if layout, ok := m.stageKittyImage(attachment, m.viewport.Width()-2); ok {
				block.ImageID = layout.id
				block.ImageRows = layout.rows
				m.pendingKitty = append(m.pendingKitty, layout.transmits)
			}
			m.transcript = append(m.transcript, block.Text)
			m.blocks[at] = block
			m.addHiddenSource(at, block.Text)
		}
	}
	m.pendingImages = nil
	// The transcript blocks supersede the tray thumbnails; delete them so the same
	// pixels do not show twice.
	for _, thumb := range m.kittyThumbs {
		m.pendingKitty = append(m.pendingKitty, kittyDeleteImage(thumb.id))
	}
	m.kittyThumbs = nil
	if m.running {
		if len(m.followups) >= followupsCap {
			m.err = "follow-up queue full; prompt dropped"
			return nil
		}
		m.followups = append(m.followups, value)
		m.status = i18n.Format("status.queued_followups", map[string]any{"count": len(m.followups)})
		m.refreshTranscript()
		return nil
	}
	m.running = true
	m.refreshTranscript()
	args := map[string]any{"prompt": value, "session_id": m.session}
	if len(attachments) > 0 {
		wire := make([]map[string]string, 0, len(attachments))
		for _, attachment := range attachments {
			wire = append(wire, map[string]string{"media_type": attachment.MediaType, "data": attachment.Data})
		}
		args["images"] = wire
	}
	return request(m.host, "turn_start", args)
}

// clearModalBuffer wipes the typed input before dropping the slice: a
// kind=="secret" answer would otherwise linger in the unreachable backing array.
func (m *model) clearModalBuffer() {
	for i := range m.modalBuffer {
		m.modalBuffer[i] = 0
	}
	m.modalBuffer = nil
}

// dismissUI consumes a completion/cancellation event only for the indicated
// request: the runtime can finish a UiPort coroutine independently of the
// focused picker, so a stale dismissal must not close the next question.
func (m *model) dismissUI(id string) {
	if id == "" {
		return
	}
	if id == m.modalRequestID {
		m.modal = ""
		m.modalRequestID = ""
		m.modalItems = nil
		m.modalValues = nil
		m.clearModalBuffer()
		m.modalPrompt = ""
		m.modalIndex = 0
		if len(m.pendingUI) > 0 {
			m.activateUI(m.takePendingUI())
			m.status = i18n.T("status.waiting_input")
		} else {
			m.status = i18n.T("status.ready_lower")
		}
		return
	}
	for i, req := range m.pendingUI {
		if req.id == id {
			m.pendingUI = append(m.pendingUI[:i:i], m.pendingUI[i+1:]...)
			return
		}
	}
}

func (m *model) answerModal(answer map[string]any) tea.Cmd {
	id := m.modalRequestID
	answer["request_id"] = id
	m.modal = ""
	m.modalRequestID = ""
	m.modalItems = nil
	m.clearModalBuffer()
	m.modalPrompt = ""
	if len(m.pendingUI) > 0 {
		m.activateUI(m.takePendingUI())
	}
	return request(m.host, "ui_response", answer)
}

func (m *model) takePendingUI() uiPrompt {
	next := m.pendingUI[0]
	m.pendingUI[0] = uiPrompt{}
	m.pendingUI = m.pendingUI[1:]
	if len(m.pendingUI) == 0 {
		m.pendingUI = nil
	}
	return next
}

func (m *model) activateUI(req uiPrompt) {
	m.modalRequestID = req.id
	m.modal = req.kind
	m.modalPrompt = req.prompt
	m.modalIndex = 0
	m.modalItems = append([]string(nil), req.options...)
	m.clearModalBuffer()
	m.surface.askExpanded = false
	if req.kind == "confirm" {
		m.modalItems = []string{"Yes", "No"}
		var yes bool
		if len(req.defaultValue) > 0 && json.Unmarshal(req.defaultValue, &yes) == nil && !yes {
			m.modalIndex = 1
		}
	}
	if req.kind == "select" {
		var index int
		if len(req.defaultValue) > 0 && json.Unmarshal(req.defaultValue, &index) == nil && index >= 0 && index < len(req.options) {
			m.modalIndex = index
		}
	}
	if req.kind == "input" && len(req.defaultValue) > 0 {
		var text string
		if json.Unmarshal(req.defaultValue, &text) == nil {
			m.modalBuffer = []rune(text)
		}
	}
}

func (m *model) command(value string) tea.Cmd {
	m.presentation.snapshot = nil
	if cmd, handled := m.questionCommand(value); handled {
		return cmd
	}
	parts := strings.Fields(value)
	if len(parts) == 0 {
		return nil
	}
	switch parts[0] {
	case "/exit", "/quit":
		return tea.Quit
	case "/model":
		m.nextPicker = "models"
		return request(m.host, "models", map[string]any{})
	case "/manager":
		m.openManagerPicker()
		return nil
	case "/effort":
		if len(parts) > 1 {
			return request(m.host, "select_effort", map[string]any{"effort": parts[1]})
		}
		m.nextPicker = "efforts"
		return request(m.host, "models", map[string]any{})
	case "/new":
		if m.switchInFlight != "" {
			return nil
		}
		m.switchInFlight = "/new"
		return requestAs(m.host, "new_session", "switch_session", map[string]any{})
	case "/login":
		if len(parts) > 1 && parts[1] == "magpie" {
			// Gateway setup is a server-driven prompt flow (select, origin,
			// hidden key) riding the same ui.request seam as provider logins.
			return request(m.host, "login_magpie", map[string]any{})
		}
		if len(parts) > 1 {
			method := ""
			if len(parts) > 2 {
				method = parts[2]
			}
			return request(m.host, "login", map[string]any{"provider": parts[1], "method": method})
		}
		return request(m.host, "providers", map[string]any{})
	case "/logout":
		if len(parts) > 1 {
			return request(m.host, "logout", map[string]any{"provider": parts[1]})
		}
	case "/credentials":
		// Storage backends are `file` or `keychain`; anything else is rejected
		// by the shared command, so no local validation table is duplicated.
		m.nextCommandRequest++
		id := fmt.Sprintf("command-%d", m.nextCommandRequest)
		m.commandRequestInFlight = id
		m.status = "running /credentials"
		args := map[string]any{"request_id": id}
		if len(parts) > 1 {
			args["backend"] = parts[1]
		}
		return request(m.host, "credentials", args)
	case "/session", "/sessions":
		// One bounded page of session_catalog metadata; the whole-list `sessions`
		// reply stays supported for hosts that still answer it.
		return m.openSessionPicker()
	case "/rewind":
		return request(m.host, "rewind_points", map[string]any{})
	case "/skills":
		return requestAs(m.host, "skills_browse", "skills", map[string]any{})
	case "/status":
		// The model manager extension owns status facts when it registers one;
		// folded into command completion otherwise the host answers itself, as
		// cetas-js does in runStatusCommand.
		if _, ok := m.lookupCommand("status"); ok {
			return m.invokeDynamicCommand(value)
		}
		m.protocolNotice(m.localStatusLine())
		return nil
	case "/compact":
		return request(m.host, "session_compact", map[string]any{})
	case "/pi":
		if m.nativePiUnavailable() {
			m.protocolNotice(i18n.T("notice.native_pi_en"))
			m.refreshTranscript()
		}
		return request(m.host, "pi_packages", map[string]any{"args": strings.TrimSpace(strings.TrimPrefix(value, "/pi"))})
	case "/experimental":
		return requestAs(m.host, "experimental_status", "experimental", map[string]any{"action": "status"})
	case "/find":
		m.findTranscript(strings.TrimSpace(strings.TrimPrefix(value, "/find")))
		return nil
	case "/find-next":
		m.navigateTranscriptSearch(false)
		return nil
	case "/find-prev":
		m.navigateTranscriptSearch(true)
		return nil
	case "/copyhistory":
		if m.replay.active() {
			first, last, err := copyHistoryRange(parts, len(m.transcript))
			if err != nil {
				m.err = err.Error()
				return nil
			}
			return m.pagedCopyRangeCommand(first-1, last-1)
		}
		text, err := m.copyHistoryCommand(parts)
		if err != nil {
			m.err = err.Error()
			return nil
		}
		return tea.SetClipboard(text)
	case "/permission":
		if len(parts) > 1 {
			return request(m.host, "set_permission", map[string]any{"mode": parts[1]})
		}
	case "/language":
		if len(parts) == 1 {
			m.protocolNotice(i18n.Format("notice.language_current", map[string]any{"locale": i18n.Current()}))
			return nil
		}
		locale := i18n.Normalize(parts[1])
		if locale == "" || len(parts) != 2 {
			m.protocolNotice(i18n.T("notice.language_invalid"))
			return nil
		}
		home, err := os.UserHomeDir()
		if err == nil {
			err = i18n.Save(home, locale)
		}
		if err != nil {
			m.protocolNotice(i18n.Format("notice.language_save_failed", map[string]any{"error": err.Error()}))
			return nil
		}
		m.protocolNotice(i18n.T("notice.language_saved"))
		return nil
	case "/peer":
		return m.peerCommand(parts)
	case "/help":
		return func() tea.Msg { return commandResult{name: "help", payload: json.RawMessage(`{"ok":true}`)} }
	}
	return m.invokeDynamicCommand(value)
}

// localStatusLine answers /status without an extension: the same
// state/session/model triple cetas-js prints when no command claims status.
func (m model) localStatusLine() string {
	state := "ready"
	if m.needsSetup {
		state = "needs_setup"
	} else if m.running {
		state = "running"
	}
	session := m.session
	if session == "" {
		session = "none"
	}
	model := "unselected"
	for _, slot := range m.modelSlots {
		if !slot.Active {
			continue
		}
		switch {
		case slot.Label != "":
			model = slot.Label
		case slot.Model != "":
			model = slot.Model
		case slot.ID != "":
			model = slot.ID
		}
		break
	}
	if model == "unselected" && m.surface.model != "" {
		model = m.surface.model
	}
	return fmt.Sprintf("status: %s; session %s; model %s", state, session, model)
}

// The EventHub carries tool results as text and auth.login outcomes as structured
// JSON, so decode the payload as either.
func toolResultText(raw json.RawMessage) string {
	if len(raw) == 0 || string(raw) == "null" {
		return ""
	}
	var value string
	if json.Unmarshal(raw, &value) == nil {
		return ui.SanitizeSGR(value)
	}
	return ui.SanitizeSGR(string(raw))
}

func (m *model) applyEvent(e wire.Event) {
	// Injected events mutate the presentation too, so they cannot reuse chrome
	// from a previous Update's completed layout.
	m.presentation.layout = nil
	var frame struct {
		Type       string          `json:"type"`
		Text       string          `json:"text"`
		Delta      string          `json:"delta"`
		Token      string          `json:"token"`
		Message    string          `json:"message"`
		ToolName   string          `json:"tool_name"`
		ToolCallID string          `json:"tool_call_id"`
		Result     json.RawMessage `json:"result"`
		IsError    bool            `json:"is_error"`
		Title      string          `json:"title"`
		Entries    []struct {
			Key   string `json:"key"`
			Value string `json:"value"`
		} `json:"entries"`
		SessionID     string          `json:"session_id"`
		RequestID     string          `json:"request_id"`
		Kind          string          `json:"kind"`
		Prompt        string          `json:"prompt"`
		Remote        bool            `json:"remote"`
		Options       []string        `json:"options"`
		Slot          string          `json:"slot"`
		Lines         []string        `json:"lines"`
		Default       json.RawMessage `json:"default"`
		Busy          bool            `json:"busy"`
		RuntimeEpoch  string          `json:"runtime_epoch"`
		Cursor        int32           `json:"cursor"`
		HighWater     int32           `json:"high_water_cursor"`
		CursorAdvance bool            `json:"cursor_advance"`
		From          string          `json:"from"`
		To            string          `json:"to"`
	}
	if err := json.Unmarshal(e.Raw, &frame); err != nil {
		m.err = "invalid event: " + err.Error()
		return
	}
	if (m.eventResyncPending || m.eventResyncAwaitingSnapshot) && frame.Type != "session.snapshot" && frame.Type != "session.switched" && frame.Type != "session.switch_failed" {
		return
	}
	if frame.SessionID != "" {
		if m.session == "" {
			m.session = frame.SessionID
		}
		// Another running session must not mutate the visible transcript;
		// host-level lifecycle facts are exempt, being scoped to the target on
		// purpose.
		if frame.SessionID != m.session && frame.Type != "auth.login" && frame.Type != "auth.cancelled" && frame.Type != "session.switched" && frame.Type != "session.switch_failed" {
			return
		}
	}
	if frame.SessionID == m.session && frame.RuntimeEpoch != "" && frame.Type != "session.switched" && frame.Type != "session.switch_failed" {
		if frame.Type != "session.snapshot" && m.runtimeEpoch != "" && frame.RuntimeEpoch != m.runtimeEpoch {
			m.eventResyncPending = true
			return
		}
		switch frame.Type {
		case "session.snapshot":
			epochChanged := m.runtimeEpoch != "" && m.runtimeEpoch != frame.RuntimeEpoch
			previous := m.eventCursor
			cursor := frame.HighWater
			if cursor == 0 {
				cursor = frame.Cursor
			}
			if !epochChanged && cursor < previous && !m.eventResyncAwaitingSnapshot {
				return
			}
			m.runtimeEpoch = frame.RuntimeEpoch
			if epochChanged {
				m.eventCursor = cursor
				if m.eventResyncAwaitingSnapshot {
					m.eventResyncAwaitingSnapshot = false
					m.eventResyncPending = false
				} else {
					m.eventResyncPending = true
				}
			} else {
				expected := previous
				if frame.CursorAdvance {
					expected++
				}
				if previous > 0 && cursor > expected {
					m.eventResyncPending = true
				}
				if m.eventResyncAwaitingSnapshot {
					m.eventResyncAwaitingSnapshot = false
					m.eventResyncPending = false
				}
				m.eventCursor = cursor
			}
		default:
			if frame.CursorAdvance {
				if frame.Cursor <= m.eventCursor {
					return
				}
				if frame.Cursor != m.eventCursor+1 {
					m.eventResyncPending = true
					return
				}
				m.eventCursor = frame.Cursor
			}
		}
	}
	if m.activityEvent(frame.Type, e.Raw) {
		return
	}
	if m.surfaceEvent(frame.Type, e.Raw) {
		return
	}
	if m.projectToolEvent(frame.Type, e.Raw) {
		if len(m.toolIndex) > 0 || len(m.fragments) > 0 {
			m.welcomeHidden = true
		}
		return
	}
	switch frame.Type {
	case "infra.error":
		var diagnostic struct {
			Detail string `json:"detail"`
		}
		if err := json.Unmarshal(e.Raw, &diagnostic); err != nil {
			m.err = "invalid native runtime diagnostic: " + err.Error()
		} else if diagnostic.Detail != "" {
			m.err = "Native runtime: " + diagnostic.Detail
		} else {
			m.err = "Native runtime reported an error without detail"
		}
	case "infra.ready":
		var data struct {
			Snapshot struct {
				SessionID string `json:"session_id"`
			} `json:"snapshot"`
		}
		if json.Unmarshal(e.Raw, &data) == nil && data.Snapshot.SessionID != "" {
			m.needsSetup = false
			m.session = data.Snapshot.SessionID
			m.requestTitle()
			m.status = i18n.T("status.ready_lower")
			m.err = ""
			m.modal = ""
			m.modalPrompt = ""
			m.modalValues = nil
		}
	case "infra.boot.progress":
		// The terminal paints the composition phase instead of a static connecting
		// line.
		var data struct {
			Phase string `json:"phase"`
			MS    int64  `json:"ms"`
		}
		if json.Unmarshal(e.Raw, &data) == nil && data.Phase != "" && !m.needsSetup {
			if data.Phase == "composed" {
				m.status = fmt.Sprintf("connected in %d ms", data.MS)
			} else {
				m.status = "connecting: " + data.Phase + "…"
			}
		}
	case "infra.setup_failed":
		m.needsSetup = true
		m.status = i18n.T("status.setup_incomplete")
		m.err = "Authentication saved, but no usable model is configured. Choose another provider or configure a model, then restart."
	case "command.completed":
		m.handleCommandCompletion(e.Raw)
	case "pi.message":
		// Background Pi notifications are host events, not new Agent turns.
		// The SessionPort remains the sole authority for persistent entries.
		if frame.SessionID == m.session && frame.Message != "" {
			m.protocolNotice("Pi: " + frame.Message)
		}
	case "turn.accepted", "turn.started":
		if frame.Type == "turn.accepted" && frame.Remote && frame.Prompt != "" {
			m.appendUser(frame.Prompt)
		}
		m.welcomeHidden = true
		m.fragments = nil
		m.running = true
		m.status = i18n.T("status.working_lower")
	case "assistant.text_delta":
		delta := frame.Delta
		if delta == "" {
			delta = frame.Text
		}
		if delta == "" {
			delta = frame.Token
		}
		if delta != "" {
			m.welcomeHidden = true
		}
		m.streaming += delta
	case "assistant.reasoning_delta":
		if m.streaming != "" {
			m.flushAssistant()
		}
		delta := frame.Delta
		if delta == "" {
			delta = frame.Text
		}
		if delta == "" {
			delta = frame.Token
		}
		if delta != "" {
			m.welcomeHidden = true
		}
		m.reasoning += delta
	case "turn.completed":
		text := m.streaming
		if text == "" {
			text = frame.Text
		}
		m.streaming = text
		m.flushAssistant()

		m.streaming = ""
		m.reasoning = ""
		m.running = false
		m.aborting = false
		m.status = i18n.T("status.ready_lower")
		m.turnOutcome, m.turnOutcomeDetail = turnDone, "Finished"
		m.requestNotice(i18n.T("status.turn_completed_notice"))
	case "turn.failed":
		m.flushAssistant()
		// The failed-turn row is a UI fact, not a journal projection (the
		// journal never persists it), so it carries an error block like every
		// other diagnostic: live-tail adoption then classifies it correctly
		// and the presentation matches presentError's styled row.
		message := ui.SanitizeSGR(frame.Message)
		at := len(m.transcript)
		m.transcript = append(m.transcript, "Error: "+message)
		if m.blocks == nil {
			m.blocks = map[int]transcriptui.Block{}
		}
		m.blocks[at] = transcriptui.Block{Kind: "error", Text: message}
		m.streaming = ""
		m.reasoning = ""
		m.running = false
		m.aborting = false
		// Restore queued follow-ups into the composer instead of dropping
		// user input silently when a turn fails.
		m.restoreFollowupsToComposer()
		m.status = "failed"
		m.turnOutcome = turnFailed
		m.turnOutcomeDetail = ui.SanitizeSGR(frame.Message)
		if m.turnOutcomeDetail == "" {
			m.turnOutcomeDetail = "Turn failed"
		}
		m.requestNotice(i18n.T("status.turn_failed_notice"))
	case "turn.abort_result", "turn.cancelled":
		// Two planes carry the owner-cancel terminal — the native
		// turn.abort_result and the observer-plane turn.cancelled — and both
		// were dropped before, leaving running stuck on "working". js folds
		// the cancelled terminal into an idle completion
		// (applyForeignEvent); go mirrors turn.failed's cleanup with a
		// cancelled disposition instead.
		m.flushAssistant()
		m.streaming = ""
		m.reasoning = ""
		m.running = false
		m.aborting = false
		// Restore queued follow-ups into the composer instead of dropping
		// user input silently when a turn is cancelled.
		m.restoreFollowupsToComposer()
		m.status = i18n.T("status.ready_lower")
		m.turnOutcome, m.turnOutcomeDetail = "", ""
		m.protocolNotice("turn cancelled")
	case "session.redirect":
		if frame.From == m.session && frame.To != "" {
			// A redirect retires the picker that asked for it.
			m.closeSessionPicker()
			// A rewritten journal is a new document: adopt the id and retire the old
			// presentation like a switch, or the in-flight index reply is dropped as
			// stale before it can clear replayIndexPending and pagination latches dead.
			m.pendingSessionCmd = m.retireSessionPresentation()
			m.eventCursor = 0
			m.eventResyncPending = false
			m.eventResyncAwaitingSnapshot = false
			m.session = frame.To
			m.dynamicCommands = nil
			m.commandSession = ""
			m.clearTranscriptSearch()
			m.resetVirtualTranscript()
			m.transcript = nil
			m.markdownRaw = nil
			m.markdownCache.reset()
			m.toolIndex = nil
			m.streaming = ""
			m.reasoning = ""
			m.running = false
			m.followups = nil
			m.requestTitle()
		}
		m.switchInFlight = ""
		m.status = i18n.T("status.session_redirected")
	case "session.switched":
		// applyEvent cannot return commands, so the ask-cancellation batch rides
		// pendingSessionCmd and the event pump restarts the paged replay beside it.
		var data struct {
			SessionID string          `json:"session_id"`
			Fresh     bool            `json:"fresh"`
			Snapshot  json.RawMessage `json:"snapshot"`
		}
		if err := json.Unmarshal(e.Raw, &data); err != nil || data.SessionID == "" {
			m.err = "invalid session.switched event"
			return
		}
		m.switchInFlight = ""
		m.aborting = false
		m.pendingSessionCmd = m.retireSessionPresentation()
		m.eventCursor = 0
		m.eventResyncPending = false
		m.eventResyncAwaitingSnapshot = false
		m.session = data.SessionID
		m.requestTitle()
		// A brand-new session shows the welcome; resuming a journal keeps working
		// content on screen.
		m.welcomeHidden = !data.Fresh
		m.dynamicCommands = nil
		m.commandSession = ""
		m.clearTranscriptSearch()
		m.resetVirtualTranscript()
		m.transcript = nil
		m.markdownRaw = nil
		m.markdownCache.reset()
		m.toolIndex = nil
		m.streaming = ""
		m.reasoning = ""
		m.running = false
		m.followups = nil
		if len(data.Snapshot) > 0 {
			m.snapshotSurface(data.Snapshot)
		}
		m.status = i18n.T("status.loading_transcript")
	case "session.switch_failed":
		var data struct {
			Target string `json:"target"`
			Detail string `json:"detail"`
		}
		m.switchInFlight = ""
		m.status = i18n.T("status.ready_lower")
		if json.Unmarshal(e.Raw, &data) == nil && data.Detail != "" {
			m.err = "switch_session: " + data.Detail
		} else {
			m.err = "switch_session failed"
		}
	case "session.snapshot":
		m.running = frame.Busy
		// The runtime's busy flag is authoritative: a snapshot settles the abort
		// posture either way.
		m.aborting = m.aborting && frame.Busy
	case "ui.request":
		if frame.RequestID == "" {
			m.err = "ui.request missing request_id"
			return
		}
		switch frame.Kind {
		case "input", "secret", "select", "confirm":
		default:
			// An unknown or empty kind would park the runtime coroutine on a modal no
			// key branch can answer. Reject at ingest: settle the request with a typed
			// cancellation and keep the composer usable.
			m.err = "unsupported ui.request kind: " + strconv.Quote(frame.Kind)
			m.pendingAskReject = frame.RequestID
			return
		}
		prompt := uiPrompt{id: frame.RequestID, kind: frame.Kind, prompt: frame.Prompt, options: frame.Options, defaultValue: frame.Default}
		if m.modalRequestID != "" {
			if len(m.pendingUI) >= pendingUICap {
				// An event-driven queue must not grow without bound: settle the
				// overflow ask instead of stacking it.
				m.err = "ask queue full; request cancelled"
				m.pendingAskReject = frame.RequestID
				return
			}
			m.pendingUI = append(m.pendingUI, prompt)
		} else {
			m.activateUI(prompt)
		}
		m.status = i18n.T("status.waiting_input")
	case "ui.dismiss":
		m.dismissUI(frame.RequestID)
	case "auth.cancelled":
		var payload struct {
			AuthID string `json:"auth_id"`
		}
		if json.Unmarshal(e.Raw, &payload) == nil && payload.AuthID != "" && payload.AuthID == m.authID {
			m.authID = ""
			m.err = ""
			m.status = i18n.T("status.auth_cancelled")
		}
	case "auth.login":
		// Login outcomes are provider-neutral and contain no credentials: never dump
		// the raw result into the transcript or an error.
		var result struct {
			Type     string `json:"type"`
			Feedback string `json:"feedback"`
			Error    string `json:"error"`
		}
		var payload struct {
			Provider string          `json:"provider"`
			AuthID   string          `json:"auth_id"`
			Result   json.RawMessage `json:"result"`
		}
		// A cancelled or replaced task must not mutate the visible login state.
		if payloadErr := json.Unmarshal(e.Raw, &payload); payloadErr != nil {
			return
		}
		if payload.AuthID != "" && payload.AuthID != m.authID {
			return
		}
		m.authID = ""
		if json.Unmarshal(payload.Result, &result) != nil {
			m.err = "authentication returned an invalid result"
			m.status = i18n.T("status.auth_failed")
		} else if result.Type == "success" {
			m.err = ""
			if m.needsSetup {
				m.status = i18n.Format("status.signed_in_initializing", map[string]any{"provider": payload.Provider})
			} else {
				m.status = i18n.Format("status.signed_in", map[string]any{"provider": payload.Provider})
			}
		} else {
			m.status = i18n.T("status.auth_failed")
			// A provider may echo the submitted API key in its error detail, so keep
			// it out of the UI.
			m.err = "login failed for " + payload.Provider
		}

	}
}

func (m *model) restoreFollowupsToComposer() {
	if len(m.followups) == 0 {
		return
	}
	restored := strings.Join(m.followups, "\n")
	m.followups = nil
	if existing := strings.TrimSpace(m.textarea.Value()); existing != "" {
		m.textarea.SetValue(restored + "\n" + existing)
	} else {
		m.textarea.SetValue(restored)
	}
}

func (m *model) appendAssistant(text string) {
	if m.markdownRaw == nil {
		m.markdownRaw = make(map[int]string)
	}
	idx := len(m.transcript)
	m.transcript = append(m.transcript, text)
	m.markdownRaw[idx] = text
	if m.reasoning != "" {
		if m.blocks == nil {
			m.blocks = make(map[int]transcriptui.Block)
		}
		m.blocks[idx] = transcriptui.Block{Kind: "assistant", Reasoning: m.reasoning}
		m.addHiddenSource(idx, "Thinking: "+m.reasoning)
	}
}
