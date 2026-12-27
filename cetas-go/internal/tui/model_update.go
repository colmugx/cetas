// Package tui hosts the Cetas terminal in Bubble Tea v2. MoonBit/Posoco
// remains the sole authority for provider, session and turn state.
package tui

import (
	"encoding/json"
	"strconv"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
	ui "github.com/colmugx/cetas/cetas-go/internal/tui/components"
	"github.com/colmugx/cetas/cetas-go/internal/tui/overlays"
	"github.com/colmugx/cetas/cetas-go/internal/wire"
)

// maybeDispatchInitial drives CLI-supplied `--session <id>` and initial prompt
// submission once the runtime is attached and ready. If provider setup or a
// startup/session-switch failure blocks auto-submission, the initial prompt is
// placed in the composer so it is never lost or sent to the wrong session.
func (m *model) maybeDispatchInitial() tea.Cmd {
	if m.host == nil {
		return nil
	}
	if m.needsSetup {
		m.parkInitialPromptInComposer()
		return nil
	}
	if m.session == "" || m.switchInFlight != "" {
		return nil
	}
	if m.initialSession != "" {
		target := m.initialSession
		m.initialSession = ""
		if target != m.session {
			m.switchInFlight = target
			return request(m.host, "switch_session", map[string]any{"id": target})
		}
	}
	if m.initialPrompt != "" && !m.initialDispatched {
		prompt := m.initialPrompt
		m.initialPrompt = ""
		m.initialDispatched = true
		m.textarea.SetValue(prompt)
		return m.submitEditor()
	}
	return nil
}

func (m *model) parkInitialPromptInComposer() {
	if m.initialPrompt != "" && !m.initialDispatched {
		m.textarea.SetValue(m.initialPrompt)
		m.initialPrompt = ""
		m.initialDispatched = true
	}
}

func (m model) update(message tea.Msg) (tea.Model, tea.Cmd) {
	// Test/embedded single-event adapters share the production batch reducer.
	if single, ok := message.(eventResult); ok {
		message = eventBatchResult{events: []wire.Event{single.event}, closed: !single.ok}
		if !single.ok {
			message = eventBatchResult{closed: true}
		}
	}
	if mouse, ok := message.(tea.MouseMsg); ok {
		if m.sessionPickerFocused() {
			switch mouse.(type) {
			case tea.MouseClickMsg, tea.MouseMotionMsg, tea.MouseReleaseMsg:
				// The centred picker owns the pointer: a press or drag must not
				// select the transcript it covers.
				return m, nil
			}
		}
		if cmd, handled := m.handleTranscriptMouse(mouse); handled {
			return m, cmd
		}
	}
	switch msg := message.(type) {
	case tea.FocusMsg:
		m.focused = true
		// The terminal may have repainted or reflowed itself while we were
		// unfocused (lock screen, display switch) and the resize signal does not
		// always follow. Ask for the grid instead of trusting the last size we
		// were told.
		return m, requestWindowSize
	case tea.BlurMsg:
		m.focused = false
		return m, nil
	case pagedCopyResult:
		return m, m.applyPagedCopyResult(msg)
	case warmMarkdownMsg:
		m.warmMarkdown()
		return m, nil
	case clockTick:
		now := time.Time(msg)
		m.surface.frame = (m.surface.frame + 1) % 10
		m.expireSurface(now)
		m.surface.activities.expire(now)
		m.expireExitConfirm(now)
		m.autoScrollTranscriptSelection()
		return m, nil

	case tea.BackgroundColorMsg:
		m.surface.bg = msg.Color
		return m, nil
	case tea.ForegroundColorMsg:
		m.surface.fg = msg.Color
		return m, nil
	case tea.KeyReleaseMsg:
		return m, nil
	case tea.WindowSizeMsg:
		unchanged := m.width == msg.Width && m.height == msg.Height
		m.width, m.height = msg.Width, msg.Height
		if unchanged {
			// The frame would be byte-identical, so a diff renderer writes
			// nothing; the cells it skips are the ones the terminal lost.
			return m, repaintScreen
		}
		return m, nil
	case bootResult:
		if msg.err != nil {
			m.status = i18n.T("status.startup_failed")
			m.startupFailure = msg.err.Error()
			m.err = m.startupFailure
			m.parkInitialPromptInComposer()
			return m, nil
		}
		m.startupFailure = ""
		m.host = msg.host
		m.feed = msg.host.Events()
		if m.nativePiUnavailable() {
			m.protocolNotice(i18n.T("notice.native_pi_en"))
			m.refreshTranscript()
		}
		if msg.needsSetup {
			m.needsSetup = true
			m.status = i18n.T("status.setup_choose_provider")
			m.parkInitialPromptInComposer()
			return m, tea.Batch(receive(m.feed), receiveErrors(m.host.Errors()), request(m.host, "providers", map[string]any{}), request(m.host, "skills", map[string]any{}))
		}
		m.status = i18n.T("status.ready_lower")
		return m, tea.Batch(receive(m.feed), receiveErrors(m.host.Errors()), request(m.host, "runtime_state", map[string]string{}), request(m.host, "skills", map[string]any{}), func() tea.Msg {
			return warmMarkdownMsg{}
		})
	case errorResult:
		if !msg.ok {
			return m, nil
		}
		if msg.err != nil {
			m.err = msg.err.Error()
			m.status = i18n.T("status.runtime_problem")
		}
		return m, receiveErrors(m.host.Errors())
	case eventBatchResult:
		var next string
		ready := false
		switched := false
		turnSettled := false
		piCommandsChanged := false
		for _, e := range msg.events {
			var meta struct {
				Type      string `json:"type"`
				Busy      bool   `json:"busy"`
				SessionID string `json:"session_id"`
			}
			_ = json.Unmarshal(e.Raw, &meta)
			before := m.session
			m.applyEvent(e)
			if meta.Type == "infra.ready" {
				ready = true
			}
			if meta.Type == "pi.commands.changed" && meta.SessionID == m.session {
				piCommandsChanged = true
			}
			if (meta.Type == "session.switched" && meta.SessionID == m.session) || (meta.Type == "session.redirect" && m.session != before) {
				switched = true
			}
			if meta.Type == "turn.completed" || meta.Type == "turn.failed" {
				turnSettled = true
			}
			if meta.Type == "session.snapshot" && !meta.Busy && meta.SessionID == m.session && len(m.followups) > 0 && next == "" {
				next = m.followups[0]
				m.followups = m.followups[1:]
				m.running = true
			}
		}
		m.refreshTranscript()
		if m.eventResyncPending && !msg.closed {
			m.eventResyncPending = false
			m.eventResyncAwaitingSnapshot = true
			m.status = "resynchronizing session history"
			return m, tea.Batch(
				receive(m.feed),
				request(m.host, "attach", map[string]any{}),
				m.startPagedReplay(),
			)
		}
		if msg.closed {
			m.flushAssistant()
			m.running = false
			m.aborting = false
			m.followups = nil
			m.authID = ""
			m.Close()
			m.document.markdown = nil
			m.document.live = liveMarkdown{}
			m.status = "MoonBit host stopped"
			// Report clear once so a supporting terminal drops the status before
			// the exit restore.
			return m, tea.Raw(formatProgramStatus(programStatus{state: "clear"}))
		}
		if ready {
			initial := m.maybeDispatchInitial()
			return m, tea.Batch(receive(m.feed), m.startPagedReplay(), request(m.host, "commands", map[string]any{}), initial)
		}
		if switched {
			// applyEvent already moved onto the target session; settle the departed
			// session's abandoned asks beside the fresh replay and command catalog.
			retired := m.pendingSessionCmd
			m.pendingSessionCmd = nil
			if !m.running {
				m.status = i18n.T("status.ready_lower")
			}
			initial := m.maybeDispatchInitial()
			return m, tea.Batch(receive(m.feed), retired, m.startPagedReplay(), request(m.host, "commands", map[string]any{}), initial)
		}
		if reject := m.pendingAskReject; reject != "" {
			m.pendingAskReject = ""
			return m, tea.Batch(receive(m.feed), request(m.host, "ui_response", map[string]any{"request_id": reject, "cancelled": true, "reason": "unsupported ask kind"}))
		}
		if piCommandsChanged {
			return m, tea.Batch(receive(m.feed), request(m.host, "commands", map[string]any{}))
		}
		if turnSettled {
			// A settled turn closed the journal for the blocks the live path
			// appended; a heavy enough tail is re-indexed so adoption can hand
			// it to the resident budget. The reply must carry this document's
			// replay generation or applyPagedReply retires it as stale.
			if growth := m.replay.refreshForTailGrowth(&m); growth != nil {
				return m, tea.Batch(receive(m.feed), replayCommand(growth, m.replayGeneration))
			}
		}
		if next != "" {
			return m, tea.Batch(receive(m.feed), request(m.host, "turn_start", map[string]any{"prompt": next, "session_id": m.session}))
		}
		return m, receive(m.feed)
	case commandResult:
		if follow, handled := m.applyPagedReply(msg); handled {
			return m, follow
		}
		if strings.HasPrefix(msg.name, "complete:") {
			// Identity is the request id minted at dispatch, not a value snapshot, so
			// a reply that no longer matches the outstanding request is stale whatever
			// the editor holds now. Format: "complete:<request-id>:<wire command>".
			parts := strings.SplitN(msg.name, ":", 3)
			if len(parts) != 3 || parts[1] != m.completionInFlight {
				return m, nil
			}
			msg.name = parts[2]
		}
		// A catalog reply is matched against the picker request it answers before
		// generic error handling, so a stale failure is dropped silently.
		if msg.name == "session_catalog" {
			return m, m.applySessionCatalogReply(msg)
		}
		if msg.err != nil {
			m.err = msg.name + ": " + msg.err.Error()
			if msg.name == "turn_start" {
				m.running = false
				m.aborting = false
				m.restoreFollowupsToComposer()
			}
			if msg.name == "switch_session" {
				// The switch never started server-side: release the choose latch
				// instead of waiting for a session.switched that cannot come.
				m.switchInFlight = ""
				m.status = i18n.T("status.ready_lower")
				m.parkInitialPromptInComposer()
			}
			return m, nil
		}
		// A protocol-level error inside an otherwise valid correlated response is
		// not a transport failure: render it, and never treat it as a successful
		// rewind/login/turn dispatch.
		var failure struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(msg.payload, &failure) == nil && failure.Error != "" {
			m.err = msg.name + ": " + failure.Error
			if msg.name == "turn_start" {
				m.running = false
				m.aborting = false
				m.restoreFollowupsToComposer()
			}
			if msg.name == "switch_session" {
				m.switchInFlight = ""
				m.status = i18n.T("status.ready_lower")
				m.parkInitialPromptInComposer()
			}
			return m, nil
		}
		if m.modalRequestID != "" && opensDialog(msg.name) {
			if len(m.deferredDialogs) >= deferredDialogsCap {
				// The oldest deferred reply is the stalest; dropping it keeps the
				// queue bounded without losing the freshest dialog.
				m.deferredDialogs = m.deferredDialogs[1:]
			}
			m.deferredDialogs = append(m.deferredDialogs, msg)
			return m, nil
		}
		if msg.name == "credentials" {
			var outcome struct {
				Status   string `json:"status"`
				Type     string `json:"type"`
				Feedback string `json:"feedback"`
				Reason   string `json:"reason"`
			}
			if json.Unmarshal(msg.payload, &outcome) == nil && outcome.Status != "started" && outcome.Type != "" {
				m.commandRequestInFlight = ""
				switch outcome.Type {
				case "success":
					m.status = "/credentials complete"
					if outcome.Feedback != "" {
						m.transcript = append(m.transcript, ui.SanitizeSGR(outcome.Feedback))
						m.refreshTranscript()
					}
				case "failure":
					m.err = "/credentials: " + outcome.Reason
				}
			}
		}
		if msg.name == "login" {
			var started struct {
				Status   string `json:"status"`
				AuthID   string `json:"auth_id"`
				Provider string `json:"provider"`
			}
			if json.Unmarshal(msg.payload, &started) == nil && started.Status == "started" && started.AuthID != "" {
				m.authID = started.AuthID
				m.status = i18n.Format("status.authenticating", map[string]any{"provider": started.Provider})
			}
		}
		if msg.name == "login_cancel" {
			var outcome struct {
				Cancelled bool   `json:"cancelled"`
				AuthID    string `json:"auth_id"`
			}
			if json.Unmarshal(msg.payload, &outcome) == nil && outcome.AuthID == m.authID && !outcome.Cancelled {
				m.status = i18n.T("status.auth_settled")
				m.authID = ""
			}
		}
		if msg.name == "models" {
			var x struct {
				Models []overlays.ModelSlot `json:"models"`
				Slots  []overlays.ModelSlot `json:"slots"`
			}
			if json.Unmarshal(msg.payload, &x) == nil {
				m.modelSlots = x.Models
				if len(m.modelSlots) == 0 {
					m.modelSlots = x.Slots
				}
				m.modal = "models"
				m.modalItems = nil
				m.modalIndex = 0
				m.modalValues = nil
				if m.nextPicker == "efforts" {
					m.modal = "efforts"
					for _, slot := range m.modelSlots {
						if slot.Active {
							for _, effort := range slot.Efforts {
								m.modalItems = append(m.modalItems, effort)
								m.modalValues = append(m.modalValues, effort)
							}
						}
					}
				} else {
					m.openModelPicker()
				}
				m.nextPicker = ""
			}
		}
		if msg.name == "file_search" {
			var data struct {
				Query   string `json:"query"`
				Entries []struct {
					Path string `json:"path"`
				} `json:"entries"`
			}
			if json.Unmarshal(msg.payload, &data) == nil && m.completionToken == "@"+data.Query && strings.HasSuffix(m.textarea.Value(), m.completionToken) {
				var items, values []string
				for _, v := range data.Entries {
					items = append(items, v.Path)
					values = append(values, v.Path)
				}
				m.installCompletion("files", items, values)
			}
		}
		if msg.name == "skills" || msg.name == "skills_browse" {
			var data struct {
				Skills []struct {
					Name        string `json:"name"`
					Description string `json:"description"`
					Scope       string `json:"scope"`
				} `json:"skills"`
			}
			if json.Unmarshal(msg.payload, &data) == nil {
				names := make(map[string]bool, len(data.Skills))
				for _, v := range data.Skills {
					names[v.Name] = true
				}
				m.skillNames = names
				// A delayed skills catalog must not steal focus from an approval or an
				// unrelated picker opened after the request was sent.
				if m.modal != "" {
					return m, nil
				}
				if msg.name == "skills" && (m.completionToken == "" || !strings.HasSuffix(m.textarea.Value(), m.completionToken)) {
					return m, nil
				}
				kind := "skills"
				if msg.name == "skills_browse" {
					kind = "skills_browse"
				}
				var items, values []string
				for _, v := range data.Skills {
					if msg.name == "skills" && !strings.Contains(strings.ToLower(v.Name), strings.ToLower(strings.TrimPrefix(m.completionToken, "$"))) {
						continue
					}
					label := v.Name + " " + v.Description
					if kind == "skills_browse" {
						if badge := skillScopeBadge(v.Scope); badge != "" {
							label = badge + " " + label
						}
					}
					items = append(items, label)
					values = append(values, v.Name)
				}
				m.installCompletion(kind, items, values)
			}
		}
		if msg.name == "rewind_points" {
			var data struct {
				Points []struct {
					MessageIndex int    `json:"message_index"`
					Preview      string `json:"preview"`
				} `json:"points"`
			}
			if json.Unmarshal(msg.payload, &data) == nil {
				m.modal = "rewind"
				m.modalIndex = 0
				m.modalItems = nil
				m.modalValues = nil
				for _, point := range data.Points {
					m.modalItems = append(m.modalItems, point.Preview+"  ·  message #"+strconv.Itoa(point.MessageIndex))
					m.modalValues = append(m.modalValues, strconv.Itoa(point.MessageIndex))
				}
				if len(m.modalItems) == 0 {
					m.modal = ""
					m.status = i18n.T("status.no_rewind")
				}
			}
		}
		if msg.name == "rewind_apply" {
			var data struct {
				Text      string `json:"text"`
				SessionID string `json:"session_id"`
			}
			if json.Unmarshal(msg.payload, &data) == nil {
				m.textarea.SetValue(data.Text)
				m.textarea.Focus()
				m.streaming = ""
				m.reasoning = ""
				m.running = false
				m.followups = nil
				return m, m.startPagedReplay()
			}
		}
		if msg.name == "sessions" {
			var payload struct {
				Sessions []struct {
					ID     string `json:"id"`
					Title  string `json:"title"`
					Active bool   `json:"active"`
				} `json:"sessions"`
			}
			if json.Unmarshal(msg.payload, &payload) == nil {
				m.modal = "sessions"
				m.modalIndex = 0
				m.modalItems = nil
				m.modalValues = nil
				for _, v := range payload.Sessions {
					title := v.Title
					if title == "" {
						title = v.ID
					}
					if v.Active {
						title = "● " + title
					}
					m.modalItems = append(m.modalItems, title)
					m.modalValues = append(m.modalValues, v.ID)
				}
			}
		}
		if msg.name == "providers" {
			var payload struct {
				Providers []struct {
					ID       string   `json:"id"`
					Name     string   `json:"name"`
					SignedIn bool     `json:"signed_in"`
					Methods  []string `json:"methods"`
				} `json:"providers"`
			}
			if json.Unmarshal(msg.payload, &payload) == nil {
				m.modal = "providers"
				m.modalIndex = 0
				m.modalItems = nil
				m.modalValues = nil
				m.providerMethods = map[string][]string{}
				if m.needsSetup {
					m.modalPrompt = "First-run setup: choose a provider to connect"
				}
				for _, v := range payload.Providers {
					title := v.Name
					if title == "" {
						title = v.ID
					}
					m.providerMethods[v.ID] = v.Methods
					if v.SignedIn {
						title = "● " + title
					}
					if len(v.Methods) > 0 {
						title += " (" + strings.Join(v.Methods, "/") + ")"
					}
					m.modalItems = append(m.modalItems, title)
					m.modalValues = append(m.modalValues, v.ID)
				}
				if m.needsSetup && len(m.modalItems) == 0 {
					m.modal = ""
					m.err = "No authentication providers are available. Check the provider configuration."
					m.modalPrompt = ""
				}
			}
		}
		if msg.name == "switch_session" || msg.name == "new_session" {
			var ack struct {
				Status string `json:"status"`
			}
			if json.Unmarshal(msg.payload, &ack) == nil && ack.Status == "switching" {
				// The runtime composes the target in the background; the picker's job
				// is done and `session.switched` completes the switch as an event.
				if m.switchInFlight != "" {
					m.closeSessionPicker()
					m.status = i18n.T("status.loading_session")
				}
				return m, nil
			}
			var payload struct {
				SessionID string `json:"session_id"`
			}
			if json.Unmarshal(msg.payload, &payload) == nil && payload.SessionID != "" {
				// A synchronous host reply: retire the picker and its epoch so the
				// window cannot be chosen from twice, then restart the replay.
				m.switchInFlight = ""
				m.closeSessionPicker()
				retired := m.retireSessionPresentation()
				m.session = payload.SessionID
				m.welcomeHidden = msg.name != "new_session"
				m.snapshotSurface(msg.payload)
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
				initial := m.maybeDispatchInitial()
				return m, tea.Batch(retired, m.startPagedReplay(), request(m.host, "commands", map[string]any{}), initial)
			}
			m.switchInFlight = ""
			m.status = i18n.T("status.ready_lower")
			m.err = "invalid session switch reply"
			m.parkInitialPromptInComposer()
			return m, nil
		}
		if msg.name == "switch_workspace" {
			// A successful workspace switch retires the picker that asked for it.
			m.closeSessionPicker()
		}
		if msg.name == "session_transcript" {
			m.restoreTranscript(msg.payload)
		}
		if msg.name == "commands" {
			m.installCommandCatalog(msg.payload)
		}
		if msg.name == "pi_packages" {
			var answer struct {
				Lines []string `json:"lines"`
			}
			if json.Unmarshal(msg.payload, &answer) == nil {
				m.transcript = append(m.transcript, ui.SanitizeSGR(strings.Join(answer.Lines, "\n")))
				m.refreshTranscript()
			}
		}
		if msg.name == "peer_held" || msg.name == "peer_hold_release" {
			m.applyPeerHoldReply(msg.payload)
		}
		if msg.name == "experimental_status" {
			var result struct {
				Installed        bool   `json:"installed"`
				Enabled          bool   `json:"enabled"`
				Version          string `json:"version"`
				SandboxEnabled   bool   `json:"sandbox_enabled"`
				SandboxSupported bool   `json:"sandbox_supported"`
			}
			if json.Unmarshal(msg.payload, &result) == nil {
				m.modal = "experimental"
				m.modalPrompt = "Experimental features"
				m.modalIndex = 0
				m.modalItems = nil
				m.modalValues = nil
				if !result.SandboxSupported {
					m.modalItems = append(m.modalItems, "Fuwabox Sandbox (Unsupported on Windows)")
					m.modalValues = append(m.modalValues, "sandbox_unsupported")
				} else if result.SandboxEnabled {
					m.modalItems = append(m.modalItems, "Disable Fuwabox Sandbox (Currently ON)")
					m.modalValues = append(m.modalValues, "sandbox_disable")
				} else {
					m.modalItems = append(m.modalItems, "Enable Fuwabox Sandbox (Currently OFF)")
					m.modalValues = append(m.modalValues, "sandbox_enable")
				}
				if !result.Installed {
					m.modalItems = append(m.modalItems, "Install Bun Runtime (Currently not installed)")
					m.modalValues = append(m.modalValues, "prepare")
				} else if result.Enabled {
					m.modalItems = append(m.modalItems, "Disable Bun Runtime (Currently ON)")
					m.modalValues = append(m.modalValues, "disable")
				} else {
					m.modalItems = append(m.modalItems, "Enable Bun Runtime (Currently OFF)")
					m.modalValues = append(m.modalValues, "enable")
				}
			}
		}
		if msg.name == "experimental_action" {
			var answer struct {
				Lines []string `json:"lines"`
			}
			if json.Unmarshal(msg.payload, &answer) == nil {
				m.transcript = append(m.transcript, ui.SanitizeSGR(strings.Join(answer.Lines, "\n")))
				m.refreshTranscript()
			}
		}
		if msg.name == "help" {
			content := nativeSlashHelp()
			if m.commandSession == m.session {
				for _, def := range m.dynamicCommands {
					if def.Visible && !strings.Contains(content, "/"+def.ID+" — ") {
						content += "\n/" + def.ID + " — " + def.Description
					}
				}
			}
			m.transcript = append(m.transcript, content)
			m.refreshTranscript()
		}
		if msg.name == "runtime_state" || msg.name == "switch_model" || msg.name == "select_effort" || msg.name == "set_permission" || msg.name == "switch_model_manager" {
			m.snapshotSurface(msg.payload)
		}
		if msg.name == "switch_model_manager" {
			m.status = i18n.Format("status.model_manager_set", map[string]any{"manager": m.surface.manager})
		}
		if msg.name == "runtime_state" {
			var snapshot struct {
				SessionID string `json:"session_id"`
				Status    string `json:"status"`
			}
			if json.Unmarshal(msg.payload, &snapshot) == nil && snapshot.SessionID != "" {
				firstAttach := m.session == ""
				m.session = snapshot.SessionID
				if firstAttach {
					initial := m.maybeDispatchInitial()
					return m, tea.Batch(m.startPagedReplay(), request(m.host, "commands", map[string]any{}), initial)
				}
			}
		}
		return m, nil
	case WheelDeltaMsg:
		if cmd := m.wheelRoute(msg.Mouse.X, msg.Mouse.Y, msg.DeltaY); cmd != nil {
			return m, tea.Batch(cmd, msg.FlushCmd())
		}
		return m, msg.FlushCmd()
	case tea.MouseWheelMsg:
		// Embedded adapters call Update directly without the root filter, so keep
		// the production one-row-per-notch contract, pointer routing included.
		switch msg.Button {
		case tea.MouseWheelUp:
			return m, m.wheelRoute(msg.X, msg.Y, -1)
		case tea.MouseWheelDown:
			return m, m.wheelRoute(msg.X, msg.Y, 1)
		}
		return m, nil
	case tea.PasteMsg:
		if m.sessionPickerFocused() {
			// The overlay owns input, so a paste cannot edit the composer it covers.
			return m, nil
		}
		if m.modalRequestID != "" && (m.modal == "secret" || m.modal == "input") {
			m.modalBuffer = append(m.modalBuffer, []rune(msg.Content)...)
			return m, nil
		}
		if m.modal != "" {
			// No other dialog accepts a paste: falling through would mutate the
			// composer and its completion popup behind the dialog.
			return m, nil
		}
		if msg.Content == "" {
			// An empty bracketed paste is how a terminal reports an image on the
			// clipboard: no bytes cross stdin.
			if attachment, ok := readClipboardImage(); ok {
				m.stageImageAttachments([]imageAttachment{attachment})
				m.status = m.stagedImageSummary()
				m.lastProgramStatus = formatProgramStatus(m.projectProgramStatus())
				return m, nil
			}
		}
		// Some terminals (Ghostty among them) deliver a pasted image as its file
		// path; a paste whose whole body is one attachable path becomes an
		// attachment instead of composer text.
		if token, ok := pasteImagePath(msg.Content, m.surface.cwd); ok {
			resolved, warnings := resolveImageMentions("@"+token, m.surface.cwd)
			if len(resolved) == 1 {
				m.stageImageAttachments(resolved)
				for _, warning := range warnings {
					m.protocolNotice(warning)
				}
				m.status = m.stagedImageSummary()
				m.lastProgramStatus = formatProgramStatus(m.projectProgramStatus())
				return m, nil
			}
		}
	case tea.KeyPressMsg:
		key := msg.String()
		if m.turnOutcome != "" {
			// Typing resets the done/error record; the next report replaces it.
			m.turnOutcome, m.turnOutcomeDetail = "", ""
		}
		if key == "ctrl+c" {
			return m, m.handleExitInterrupt(time.Now())
		}
		if key == "ctrl+l" {
			// Manual repair for a terminal that dropped our cells (lock screen,
			// display switch) without telling us.
			return m, repaintScreen
		}
		if m.searchPanelKey(msg) {
			return m, nil
		}
		if m.modelPickerKey(key, msg.Text) {
			return m, nil
		}
		if m.completing() {
			if key == "tab" {
				key = "enter"
			}
			switch key {
			case "up", "down", "ctrl+p", "ctrl+n", "enter", "esc":
			default:
				m.closeCompletion()
			}
		}
		if m.modal != "" {
			// The skills browser is display-only; `q` mirrors esc as in
			// cetas-js/ui/skills-overlay.ts.
			if m.modal == "skills_browse" && key == "q" {
				m.modal = ""
				m.modalItems = nil
				m.modalValues = nil
				return m, nil
			}
			if m.modalRequestID != "" {
				switch key {
				case "pgup", "pageup", "pgdown", "pagedown":
					// Page keys scroll the transcript under an ask, so the plan or log
					// the question is about stays readable while the answer waits.
					if key == "pgup" || key == "pageup" {
						m.scrollTranscript(-max(1, m.viewport.Height()/2))
					} else {
						m.scrollTranscript(max(1, m.viewport.Height()/2))
					}
					return m, nil
				case "ctrl+o":
					m.surface.askExpanded = !m.surface.askExpanded
					return m, nil
				case "left":
					if m.modalIndex > 0 {
						m.modalIndex--
					}
					return m, nil
				case "right":
					if m.modalIndex+1 < len(m.modalItems) {
						m.modalIndex++
					}
					return m, nil
				case "esc":
					return m, m.answerModal(map[string]any{"cancelled": true})
				case "enter":
					switch m.modal {
					case "input", "secret":
						return m, m.answerModal(map[string]any{"text": string(m.modalBuffer)})
					case "select":
						return m, m.answerModal(map[string]any{"selected": m.modalIndex})
					case "confirm":
						if m.modalIndex == 0 {
							return m, m.answerModal(map[string]any{"yes": true})
						}
						return m, m.answerModal(map[string]any{"no": false})
					}
				case "up", "ctrl+p":
					if m.modalIndex > 0 {
						m.modalIndex--
					}
					return m, nil
				case "down", "ctrl+n":
					if m.modalIndex+1 < len(m.modalItems) {
						m.modalIndex++
					}
					return m, nil
				case "backspace":
					if (m.modal == "input" || m.modal == "secret") && len(m.modalBuffer) > 0 {
						m.modalBuffer = m.modalBuffer[:len(m.modalBuffer)-1]
					}
					return m, nil
				default:
					if (m.modal == "input" || m.modal == "secret") && msg.Text != "" {
						m.modalBuffer = append(m.modalBuffer, []rune(msg.Text)...)
					}
					return m, nil
				}
			}
			switch key {
			case "esc":
				m.modal = ""
				m.modalItems = nil
				m.modalValues = nil
			case "up", "ctrl+p":
				if m.modalIndex > 0 {
					m.modalIndex--
				}
			case "down", "ctrl+n":
				if m.modalIndex+1 < len(m.modalItems) {
					m.modalIndex++
				}
			case "enter":
				if m.modalIndex < len(m.modalValues) && (m.host != nil || m.modal == "slash" || m.modal == "skills" || m.modal == "skills_browse" || m.modal == "files" || m.modal == "questions") {
					chosen := m.modalValues[m.modalIndex]
					switch m.modal {
					case "questions":
						m.modal = ""
						m.openQuestion(chosen)
						return m, nil
					case "experimental":
						m.modal = ""
						m.modalItems = nil
						m.modalValues = nil
						m.modalPrompt = ""
						return m, requestAs(m.host, "experimental_action", "experimental", map[string]any{"action": chosen})
					case "models":
						cmd := m.chooseModel(chosen)
						m.modal = ""
						m.modalValues = nil
						m.modalPrompt = ""
						return m, cmd
					case "manager":
						m.modal = ""
						m.modalItems = nil
						m.modalValues = nil
						m.modalPrompt = ""
						if chosen == m.surface.manager {
							m.status = i18n.Format("status.model_manager_set", map[string]any{"manager": chosen})
							return m, nil
						}
						m.status = i18n.T("status.model_manager_switching")
						return m, request(m.host, "switch_model_manager", map[string]any{"choice": chosen})
					case "sessions":
						m.modal = ""
						m.modalValues = nil
						m.switchInFlight = chosen
						return m, request(m.host, "switch_session", map[string]any{"id": chosen})
					case "providers":
						methods := m.providerMethods[chosen]
						if len(methods) > 1 {
							m.pendingProvider = chosen
							m.modal = "login_methods"
							m.modalItems = append([]string(nil), methods...)
							m.modalValues = append([]string(nil), methods...)
							m.modalIndex = 0
							return m, nil
						}
						method := ""
						if len(methods) == 1 {
							method = methods[0]
						}
						m.modal = ""
						m.modalValues = nil
						return m, request(m.host, "login", map[string]any{"provider": chosen, "method": method})
					case "login_methods":
						provider := m.pendingProvider
						m.pendingProvider = ""
						m.modal = ""
						m.modalValues = nil
						return m, request(m.host, "login", map[string]any{"provider": provider, "method": chosen})
					case "efforts":
						m.modal = ""
						m.modalValues = nil
						return m, request(m.host, "select_effort", map[string]any{"effort": chosen})
					case "rewind":
						index, err := strconv.Atoi(chosen)
						m.modal = ""
						m.modalValues = nil
						if err != nil {
							m.err = "invalid rewind index"
							return m, nil
						}
						return m, request(m.host, "rewind_apply", map[string]any{"message_index": index})
					case "slash":
						m.textarea.SetValue(m.commandInsertion(chosen))
						m.textarea.Focus()
						m.closeCompletion()
						m.completionToken = ""
						// Tab only applies a slash completion, Enter submits: the physical
						// key stays distinct from the list's shared confirm navigation.
						if msg.String() == "tab" {
							return m, nil
						}
						cmd := m.submitEditor()
						return m, cmd
					case "skills_browse":
						m.modal = ""
						m.modalItems = nil
						m.modalValues = nil
						return m, nil
					case "files", "skills":
						symbol := "@"
						if m.modal == "skills" {
							symbol = "$"
						}
						inserted := m.completionPrefix + symbol + chosen
						if !strings.HasSuffix(chosen, "/") {
							inserted += " "
						}
						m.textarea.SetValue(inserted)
						m.textarea.Focus()
						m.modal = ""
						m.modalValues = nil
						m.completionToken = ""
						return m, nil
					}
				}
				m.modal = ""
				m.modalValues = nil
			}
			return m, nil
		}
		if m.sessionPickerFocused() {
			// The picker is the focus owner until it closes, an ask arrives or a
			// switch retires it; it consumes every key, so the composer never sees
			// them.
			return m, m.sessionPickerKey(key)
		}
		// Pi shortcuts run only when the composer is not holding an input.
		// Reserve native exit/turn-control bindings before checking extensions.
		if key != "ctrl+c" && key != "esc" && key != "ctrl+o" && key != "ctrl+t" && m.textarea.Value() == "" {
			if shortcut := m.piShortcutCommand(key); shortcut != nil {
				return m, shortcut
			}
		}
		switch key {
		case "tab":
			value := m.textarea.Value()
			if strings.HasPrefix(value, "/") {
				choices := m.commandSuggestions(value)
				var items, values []string
				for _, choice := range choices {
					items = append(items, choice.label)
					values = append(values, choice.insert)
				}
				m.installCompletion("slash", items, values)
				return m, nil
			}
			if m.host == nil {
				return m, nil
			}
			at := strings.LastIndexAny(value, "@$")
			if at >= 0 && !strings.ContainsAny(value[at:], " \t\n") {
				m.completionPrefix = value[:at]
				m.completionToken = value[at:]
				if value[at] == '@' {
					return m, request(m.host, "file_search", map[string]any{"q": value[at+1:]})
				}
				return m, request(m.host, "skills", map[string]any{})
			}
			return m, nil
		case "ctrl+o":
			m.showTools = !m.showTools
			m.refreshTranscript()
			return m, nil
		case "ctrl+t":
			m.showThinking = !m.showThinking
			m.refreshTranscript()
			return m, nil
		case "esc":
			if m.host != nil && m.running {
				if m.aborting {
					// One abort is already in flight; re-issuing per press only floods
					// the dispatcher.
					return m, nil
				}
				m.lastEscape = time.Time{}
				m.aborting = true
				m.status = i18n.T("status.aborting")
				return m, request(m.host, "turn_abort", map[string]any{})
			}
			if m.host != nil && m.authID != "" {
				m.status = i18n.T("status.cancel_auth")
				return m, request(m.host, "login_cancel", map[string]any{"auth_id": m.authID})
			}
			if len(m.pendingImages) > 0 {
				// Staged attachments clear first; a second Esc arms rewind.
				m.clearStagedImages()
				m.status = i18n.T("status.ready_lower")
				return m, nil
			}
			if m.host != nil && !m.lastEscape.IsZero() && time.Since(m.lastEscape) < 500*time.Millisecond {
				m.lastEscape = time.Time{}
				return m, request(m.host, "rewind_points", map[string]any{})
			}
			m.lastEscape = time.Now()
			m.textarea.Reset()
			return m, nil
		case "pgup", "pageup":
			m.scrollTranscript(-max(1, m.viewport.Height()/2))
			return m, nil
		case "pgdown", "pagedown":
			m.scrollTranscript(max(1, m.viewport.Height()/2))
			return m, nil
		case "enter":
			cmd := m.submitEditor()
			return m, cmd
		}
	}
	var cmd tea.Cmd
	m.textarea, cmd = m.textarea.Update(message)
	if _, ok := message.(tea.KeyPressMsg); ok {
		return m, tea.Batch(cmd, m.autocomplete())
	}
	if _, ok := message.(tea.PasteMsg); ok {
		return m, tea.Batch(cmd, m.autocomplete())
	}
	return m, cmd
}
