// Package tui hosts the Cetas terminal in Bubble Tea v2. MoonBit/Posoco
// remains the sole authority for provider, session and turn state.
package tui

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/colmugx/cetas/cetas-go/harness"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
	"os"
	"strconv"
	"strings"
	"time"

	"charm.land/bubbles/v2/viewport"
	tea "charm.land/bubbletea/v2"
	"charm.land/glamour/v2"
	ui "github.com/colmugx/cetas/cetas-go/internal/tui/components"
	"github.com/colmugx/cetas/cetas-go/internal/tui/composer"
	"github.com/colmugx/cetas/cetas-go/internal/tui/overlays"
	transcriptui "github.com/colmugx/cetas/cetas-go/internal/tui/transcript"

	"github.com/colmugx/cetas/cetas-go/internal/wire"
	sb "github.com/colmugx/posoco-extension/posoco-ext-session-bridge/go"
)

type Runtime interface {
	Request(context.Context, string, any) (json.RawMessage, error)
	Events() <-chan wire.Event
	Errors() <-chan error
	Close(context.Context) error
}

// Optional capability: existing Runtime implementations retain their
// independent local behavior. A native owner can attach a read-only viewer
// without creating a second Agent or opening its Journal for writing.
type foreignSessionObserver interface {
	ObserveSession(context.Context, string) (*sb.Observer, error)
}

// Optional capability beside the observer: the owner's bridge also serves
// the paged-history channel for the observed Session.
type replayDialer interface {
	DialSessionReplay(context.Context, string) (*harness.ReplayHost, error)
}

type remoteAttachResult struct {
	sessionID string
	entry     overlays.SessionEntry
	observer  *sb.Observer
	replay    runtimeHost
	err       error
}

const freshSessionSwitch = "/new"

type remoteEventResult struct {
	observer *sb.Observer
	event    wire.Event
	err      error
}

func receiveRemote(observer *sb.Observer) tea.Cmd {
	return func() tea.Msg {
		raw, err := observer.Next()
		if err != nil {
			return remoteEventResult{observer: observer, err: err}
		}
		var meta struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(raw, &meta); err != nil || meta.Type == "" {
			return remoteEventResult{observer: observer, err: fmt.Errorf("invalid remote EventHub frame")}
		}
		return remoteEventResult{observer: observer, event: wire.Event{Type: meta.Type, Raw: raw}}
	}
}

type runtimeHost = Runtime
type Startup func() (Runtime, bool, error)

type clockTick time.Time

type commandResult struct {
	name             string
	payload          json.RawMessage
	err              error
	requestSession   string
	requestRevision  string
	replayGeneration uint64
	// Typed `/sessions` tags: the picker identity a session_catalog reply was
	// asked for, so staleness is decided from the reply, not the state it lands
	// on.
	pickerEpoch      uint64
	pickerGeneration int
	pickerScope      overlays.SessionsScope
	pickerSession    string
}
type eventResult struct {
	event wire.Event
	ok    bool
}
type eventBatchResult struct {
	events []wire.Event
	closed bool
}
type errorResult struct {
	err error
	ok  bool
}
type uiPrompt struct {
	id, kind, prompt string
	options          []string
	defaultValue     json.RawMessage
}

type bootResult struct {
	host       Runtime
	needsSetup bool
	err        error
}

// Event-driven queue caps: without them a host that out-produces the user grows
// memory without bound.
const (
	pendingUICap       = 32
	deferredDialogsCap = 64
	followupsCap       = 16
	// toolFragmentCap bounds the streamed tool-argument accumulators.
	toolFragmentCap = 256
	// Attachment-tray thumbnail geometry, in cells.
	trayThumbCols = 8
	trayThumbRows = 3

	// Turn outcomes for the program-status record (spec state names).
	turnDone   = "done"
	turnFailed = "failed"
)

type model struct {
	start          Startup
	version        string
	fragments      map[int]toolFragment
	surface        surfaceState
	host           runtimeHost
	remoteObserver *sb.Observer
	// Paged-history channel for the observed Session: a bridge replay
	// connection that serves the transcript_* family only. Nil whenever
	// remoteObserver is nil.
	remoteReplay runtimeHost
	// Keep a foreign Session read-only after its socket has disconnected.
	// Only an acknowledged LOCAL session switch can retire this latch.
	remoteSessionID string
	localCwd        string
	localPermission string
	feed            <-chan wire.Event
	textarea        composer.Model
	blocks          map[int]transcriptui.Block
	viewport        viewport.Model
	virtualScroll   *virtualTranscript
	document        documentState
	presentation    presentationFrame
	replay          *pagedReplay
	// replayLiveFrom is the document's live-tail watermark: the journal
	// boundary the last successful index/install left behind, for the session
	// the document was built for. Only blocks past it may be adopted into the
	// paged document; a replay reset (session switch, rewind) cannot be fooled
	// into adopting history that a previous generation already owns.
	replayLiveFrom     int
	replayLiveSession  string
	replayGeneration   uint64
	replayIndexPending bool
	replayIndexSince   time.Time
	// Runtime epoch + selected-session broadcast cursor for gap-free live delivery.
	runtimeEpoch                string
	eventCursor                 int32
	eventResyncPending          bool
	eventResyncAwaitingSnapshot bool
	replayIndexTimeouts         int
	replayBackpressure          int
	replayRetryAt               time.Time
	copyGeneration              uint64
	copyCancel                  context.CancelFunc
	width, height               int
	transcript                  []string
	searchQuery                 string
	searchHits                  []transcriptSearchHit
	searchActive                int
	hiddenSearchSources         []hiddenTranscriptSource
	markdownRaw                 map[int]string
	toolIndex                   map[string]int
	markdownCache               *markdownCache
	markdownRenderer            *glamour.TermRenderer
	markdownWarming             bool
	markdownThemeKey            string
	streaming                   string
	reasoning                   string
	running                     bool
	// aborting marks a turn_abort in flight, so Esc re-presses are ignored until a
	// snapshot or a terminal turn event settles the posture.
	aborting            bool
	needsSetup          bool
	welcomeHidden       bool
	initialReplayLoaded bool
	modal               string
	modalItems          []string
	modalValues         []string
	modalIndex          int
	modalRequestID      string
	modalPrompt         string
	modalBuffer         []rune
	pendingUI           []uiPrompt
	deferredDialogs     []commandResult
	followups           []string
	completionPrefix    string
	completionToken     string
	// completionDueAt stages the debounced completion request; the update pump
	// fires it when typing settles.
	completionDueAt time.Time
	// completionInFlight is the request id of the outstanding completion; replies
	// carrying any other id are stale and dropped.
	completionInFlight string
	nextCompletionID   int
	// turnOutcome latches the last finished turn so the OSC 7501 record reports
	// done/error while the user is elsewhere. Any user input resets it.
	turnOutcome        string
	turnOutcomeDetail  string
	modelSlots         []overlays.ModelSlot
	modelPicker        overlays.Models
	sessionPicker      sessionPickerState
	sessionPickerEpoch uint64
	// pickerPanel memoizes the typed picker's panel and composited rect, keyed on
	// every render input.
	pickerPanel *pickerPanelMemo
	// switchInFlight holds the target id of a session switch whose ack arrived but
	// whose `session.switched` event has not: a second choose in that window must
	// not issue a second switch.
	switchInFlight string
	// pendingSessionCmd carries ask-cancellation commands produced while reducing
	// a `session.switched` event: applyEvent cannot return them.
	pendingSessionCmd tea.Cmd
	// pendingAskReject settles an unsupported ui.request with a typed cancellation
	// once the event pump can issue commands.
	pendingAskReject   string
	nextPicker         string
	lastEscape         time.Time
	pendingProvider    string
	authID             string
	providerMethods    map[string][]string
	dynamicCommands    map[string]registeredCommand
	commandSession     string
	nextCommandRequest int
	// commandRequestInFlight is the request_id of the outstanding dynamic command;
	// completions that do not match it are stale and dropped.
	commandRequestInFlight string
	session                string
	status                 string
	err                    string
	// Retain the original startup cause even when the user later presses
	// Enter or opens a picker without a connected host.
	startupFailure  string
	presentedError  string
	clockGeneration uint64
	clockDue        time.Time
	showThinking    bool
	showTools       bool
	// lastProgramStatus dedupes OSC 7501 reports: one frame per state change.
	lastProgramStatus string
	// focused tracks terminal focus reporting (Ghostty-class terminals):
	// unfocused turn completions become OSC 9 desktop notifications.
	focused bool
	// pendingTitle / lastTitle drive the OSC 2 terminal title; pendingNotice
	// carries one OSC 9 notification out of applyEvent.
	pendingTitle  string
	lastTitle     string
	pendingNotice string
	// pendingImages are staged attachments waiting for the next submit.
	pendingImages []imageAttachment
	// kittyThumbs registers tray thumbnails separately, so one image can be a chip
	// now and a transcript block later.
	kittyThumbs map[string]kittyImageLayout
	// kittyImages registers inline-displayed images (base64 → layout), which the
	// block renderer materializes as unicode-placeholder rows.
	kittyImages map[string]kittyImageLayout
	// pendingKitty carries transmit+virtual-placement sequences that must reach
	// the terminal before the first frame that displays placeholders.
	pendingKitty []string
	nextKittyID  int
}

func newModel() model {
	ta := composer.New()
	ta.Placeholder = i18n.T("status.ask_placeholder")
	ta.Prompt = "> "
	ta.SetWidth(78)
	ta.SetHeight(1)
	ta.Focus()
	// The Markdown renderer warms lazily (see warmMarkdown): an idle load —
	// fresh boot, resumed history nobody reads, a DLL host mounting the TUI —
	// never pays for the styling pipeline's tables and code pages.
	vp := viewport.New(viewport.WithWidth(80), viewport.WithHeight(18))
	vp.SetWidth(80)
	vp.SetHeight(18)
	// The document supplies cell-wrapped rows already; viewport.View would repeat
	// the ANSI/grapheme work on every scroll.
	vp.SoftWrap = false
	return model{textarea: ta, viewport: vp, markdownCache: newMarkdownCache(markdownCacheBudget), pickerPanel: &pickerPanelMemo{}, status: i18n.T("status.connecting"), searchActive: -1, surface: initialSurface(), version: "0.11.0", focused: true}
}

// warmMarkdown creates the styling renderer on first presence (user input,
// wheel, or a live turn starting) — never at boot. Idempotent and safe from
// Update and the feed path alike. Every render site already degrades to the
// truthful plain source while the renderer is nil, so an idle process carries
// no styling pages at all.
func (m *model) warmMarkdown() {
	if m.markdownRenderer != nil || m.markdownWarming {
		return
	}
	// One attempt: a deterministic styling failure must not retry on every
	// event; the transcript stays plain, which is always truthful.
	m.markdownWarming = true
	renderer, err := newMarkdownRenderer(max(1, m.viewport.Width()), m.theme())
	if err != nil {
		return
	}
	m.markdownRenderer = renderer
	m.markdownCache.reset()
	m.document.live.valid = false
	// No explicit repaint: Update's own reflow/refresh cycle later in this
	// same message rebuilds the presentation with the warm renderer.
}

func New(start Startup, version string) tea.Model {
	m := newModel()
	m.start = start
	m.version = version
	return m
}
func (m model) boot() tea.Msg {
	if m.start == nil {
		return bootResult{err: fmt.Errorf("runtime startup was not supplied")}
	}
	host, setup, err := m.start()
	return bootResult{host: host, needsSetup: setup, err: err}
}
func receive(events <-chan wire.Event) tea.Cmd {
	return func() tea.Msg {
		first, ok := <-events
		if !ok {
			return eventBatchResult{closed: true}
		}
		result := eventBatchResult{events: []wire.Event{first}}
		// One native command drains a bounded burst in EventHub order, so a single
		// render covers many rapid token deltas.
		for len(result.events) < 64 {
			select {
			case e, ok := <-events:
				if !ok {
					result.closed = true
					return result
				}
				result.events = append(result.events, e)
			default:
				return result
			}
		}
		return result
	}
}
func receiveErrors(errors <-chan error) tea.Cmd {
	return func() tea.Msg { err, ok := <-errors; return errorResult{err: err, ok: ok} }
}
func request(host runtimeHost, command string, args any) tea.Cmd {
	return requestAs(host, command, command, args)
}

// installCompletion stacks candidates bottom-up: the best match sits on the row
// nearest the composer and the cursor starts there, so up walks away into the
// alternatives.
func (m *model) installCompletion(kind string, items, values []string) {
	if len(items) == 0 {
		return
	}
	count := len(items)
	m.modal = kind
	m.modalItems = make([]string, count)
	m.modalValues = make([]string, count)
	for i := range items {
		m.modalItems[count-1-i] = items[i]
		m.modalValues[count-1-i] = values[i]
	}
	m.modalIndex = count - 1
}

// closeRemoteObserver tears down both observer channels together: the event
// stream and the paged-history connection die as one unit on disconnect,
// cursor gap, or an acknowledged local switch.
func (m *model) closeRemoteObserver() {
	if m.remoteObserver != nil {
		_ = m.remoteObserver.Close()
		m.remoteObserver = nil
	}
	if m.remoteReplay != nil {
		_ = m.remoteReplay.Close(context.Background())
		m.remoteReplay = nil
	}
}

func (m *model) finishSessionSwitch() tea.Cmd {
	retired := m.retireSessionPresentation()
	m.closeRemoteObserver()
	if m.remoteSessionID != "" {
		m.surface.cwd = m.localCwd
		m.surface.branch = workspaceBranch(m.localCwd)
		m.surface.permission = m.localPermission
		m.localCwd, m.localPermission = "", ""
	}
	m.remoteSessionID = ""
	m.switchInFlight = ""
	m.eventCursor = 0
	m.runtimeEpoch = ""
	m.eventResyncPending = false
	m.eventResyncAwaitingSnapshot = false
	m.aborting = false
	m.err = ""
	return retired
}

func (m *model) sessionSwitchFailed() {
	m.switchInFlight = ""
	switch {
	case m.running:
		m.status = i18n.T("status.working_lower")
	case m.remoteObserver != nil:
		m.status = "observing Session (read-only)"
	case m.remoteSessionID != "":
		m.status = "Session observation disconnected"
	default:
		m.status = i18n.T("status.ready_lower")
	}
}

// pagedHost routes transcript paging: a local session pages through its own
// harness, an observed session through the owner's bridge connection.
func (m *model) pagedHost() runtimeHost {
	if m.remoteObserver != nil && m.remoteReplay != nil {
		return m.remoteReplay
	}
	return m.host
}

// requestAs preserves the wire command while distinguishing independent UI
// intents that otherwise race on the same asynchronous reply.
func requestAs(host runtimeHost, name, command string, args any) tea.Cmd {
	var session, revision string
	if fields, ok := args.(map[string]any); ok {
		session, _ = fields["session_id"].(string)
		revision, _ = fields["revision"].(string)
	}
	return func() tea.Msg {
		timeout := 30 * time.Second
		if command == "experimental" {
			if fields, ok := args.(map[string]any); ok && fields["action"] == "prepare" {
				timeout = 4 * time.Minute
			}
		}
		if command == "switch_model_manager" {
			// The switch retires every live handle and recomposes the active
			// session; a Magpie activation may refresh the gateway catalog on
			// first start, so the default 30s budget is too tight.
			timeout = 2 * time.Minute
		}
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		if command == "pi_packages" {
			if fields, ok := args.(map[string]any); ok {
				if action, valid := fields["args"].(string); valid &&
					(strings.HasPrefix(action, "install ") || strings.HasPrefix(action, "remove ")) {
					timeout = 10 * time.Minute
				}
			}
		}
		result, err := host.Request(ctx, command, args)
		return commandResult{name: name, payload: result, err: err, requestSession: session, requestRevision: revision}
	}
}

// Close releases presentation workers after Program.Run returns, including the
// QuitMsg and context-cancellation paths that bypass Model.Update.
func (m model) Close() {
	if m.remoteObserver != nil {
		_ = m.remoteObserver.Close()
	}
	if m.remoteReplay != nil {
		_ = m.remoteReplay.Close(context.Background())
	}
	m.cancelPagedCopy()
	m.closeHistoryMarkdown()
	if worker := m.document.markdown; worker != nil {
		worker.stop()
	}
}

// requestWindowSize asks the program to query the terminal grid and deliver a
// WindowSizeMsg. It reads the tty directly, so it corrects a resize whose signal
// never arrived.
func requestWindowSize() tea.Msg { return tea.RequestWindowSize() }

// repaintScreen forces one erase-and-redraw. A diff renderer skips a frame it
// has already written, so it cannot repaint cells the terminal dropped.
func repaintScreen() tea.Msg { return tea.ClearScreen() }

func (m model) Init() tea.Cmd {
	return tea.Batch(m.boot, tea.RequestBackgroundColor, tea.RequestForegroundColor)
}
func (m model) Update(message tea.Msg) (tea.Model, tea.Cmd) {
	if tick, ok := message.(scheduledUITick); ok {
		if tick.generation != m.clockGeneration || m.clockDue.IsZero() {
			return m, nil // An obsolete deadline cannot restart an idle timer chain.
		}
		m.clockDue = time.Time{}
		message = clockTick(tick.at)
	}
	m.presentation.deferMount = true
	m.presentation.layout = nil
	// First presence warms the styling pipeline: a key or wheel event means a
	// human is driving, so the one-time renderer build happens here and an
	// idle (loaded-but-unused) process never touches it.
	if m.markdownRenderer == nil {
		switch message.(type) {
		case tea.KeyMsg, tea.MouseMsg:
			m.warmMarkdown()
		}
	}
	next, cmd := m.update(message)
	state := next.(model)
	state.presentation.deferMount = false
	state.presentErrorNotice()
	state.reflow()
	if page := state.ensureTranscriptPages(); page != nil {
		cmd = tea.Batch(cmd, page)
	}
	if timer := state.scheduleUIClock(time.Now()); timer != nil {
		cmd = tea.Batch(cmd, timer)
	}
	if raw := state.emitProgramStatus(); raw != nil {
		cmd = tea.Batch(cmd, raw)
	}
	if chrome := state.emitTerminalChrome(); chrome != nil {
		cmd = tea.Batch(cmd, chrome)
	}
	if len(state.pendingKitty) > 0 {
		sequences := state.pendingKitty
		state.pendingKitty = nil
		cmd = tea.Batch(cmd, tea.Raw(strings.Join(sequences, "")))
	}
	if due := state.fireCompletion(); due != nil {
		cmd = tea.Batch(cmd, due)
	}
	if state.modal == "" && state.modalRequestID == "" && len(state.deferredDialogs) > 0 {
		reply := state.deferredDialogs[0]
		state.deferredDialogs = state.deferredDialogs[1:]
		resume := func() tea.Msg { return reply }
		if cmd == nil {
			cmd = resume
		} else {
			cmd = tea.Batch(cmd, resume)
		}
	}
	view := state.renderView()
	state.presentation.snapshot = &view
	return state, cmd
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
	case clockTick:
		m.surface.frame = (m.surface.frame + 1) % 10
		m.expireSurface(time.Time(msg))
		m.surface.activities.expire(time.Time(msg))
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
			return m, tea.Batch(receive(m.feed), receiveErrors(m.host.Errors()), request(m.host, "providers", map[string]any{}))
		}
		m.status = i18n.T("status.ready_lower")
		return m, tea.Batch(receive(m.feed), receiveErrors(m.host.Errors()), request(m.host, "runtime_state", map[string]string{}))
	case remoteAttachResult:
		if msg.sessionID != m.switchInFlight {
			if msg.observer != nil {
				_ = msg.observer.Close()
			}
			if msg.replay != nil {
				_ = msg.replay.Close(context.Background())
			}
			return m, nil
		}
		m.switchInFlight = ""
		if msg.err != nil {
			if msg.observer != nil {
				_ = msg.observer.Close()
			}
			// The native switch must still acquire the target's writer lease.
			if errors.Is(msg.err, harness.ErrNoForeignOwner) ||
				errors.Is(msg.err, sb.ErrSessionNotComposed) {
				if !m.sessionPickerSameCwd(msg.entry) {
					return m, m.resumeForeignSession(msg.entry)
				}
				return m, m.sessionPickerChooseLocal(msg.entry)
			}
			m.err = "cannot observe Session safely: " + msg.err.Error()
			return m, nil
		}
		if m.remoteSessionID == "" {
			m.localCwd, m.localPermission = m.surface.cwd, m.surface.permission
		}
		retired := m.retireSessionPresentation()
		m.closeRemoteObserver()
		m.err = ""
		m.remoteObserver = msg.observer
		m.remoteReplay = msg.replay
		m.remoteSessionID = msg.sessionID
		m.closeSessionPicker()
		m.session = msg.sessionID
		m.welcomeHidden = true
		m.streaming = ""
		m.reasoning = ""
		m.transcript = nil
		m.fragments = nil
		m.followups = nil
		m.aborting = false
		m.eventResyncPending = false
		m.eventResyncAwaitingSnapshot = false
		m.runtimeEpoch = msg.observer.Epoch
		m.eventCursor = 0
		m.applyEvent(wire.Event{Type: "session.snapshot", Raw: msg.observer.Snapshot})
		m.refreshTranscript()
		if m.running {
			m.status = i18n.T("status.working_lower")
		} else {
			m.status = "observing Session (read-only)"
		}
		// The owner holds the journal; the snapshot carries no transcript, so
		// history loads through the same paged replay a local resume uses.
		return m, tea.Batch(retired, receiveRemote(msg.observer), m.startPagedReplay())
	case remoteEventResult:
		if msg.observer != m.remoteObserver {
			return m, nil
		}
		if msg.err != nil {
			m.closeRemoteObserver()
			m.running = false
			m.err = "Session owner stream stopped; reconnect from /session: " + msg.err.Error()
			m.status = "Session observation disconnected"
			return m, nil
		}
		if msg.event.Type == "session.released" {
			m.closeRemoteObserver()
			m.running = false
			m.status = "Session released; reopen with /sessions"
			return m, nil
		}
		m.applyEvent(msg.event)
		if m.eventResyncPending {
			m.closeRemoteObserver()
			m.running = false
			m.err = "Session event cursor gap; rejoin from /session to resynchronize"
			return m, nil
		}
		m.refreshTranscript()
		return m, receiveRemote(msg.observer)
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
			if m.remoteSessionID != "" && meta.Type != "session.switched" && meta.Type != "session.switch_failed" {
				continue
			}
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
			return m, tea.Batch(receive(m.feed), m.startPagedReplay(), request(m.host, "commands", map[string]any{}))
		}
		if switched {
			// applyEvent already moved onto the target session; settle the departed
			// session's abandoned asks beside the fresh replay and command catalog.
			retired := m.pendingSessionCmd
			m.pendingSessionCmd = nil
			if !m.running {
				m.status = i18n.T("status.ready_lower")
			}
			return m, tea.Batch(receive(m.feed), retired, m.startPagedReplay(), request(m.host, "commands", map[string]any{}))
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
		isSwitch := msg.name == "switch_session" || msg.name == "new_session"
		if msg.err != nil {
			m.err = msg.name + ": " + msg.err.Error()
			if msg.name == "turn_start" {
				m.running = false
				m.aborting = false
				m.followups = nil
			}
			if isSwitch {
				m.sessionSwitchFailed()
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
			}
			if isSwitch {
				m.sessionSwitchFailed()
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
				} `json:"skills"`
			}
			if json.Unmarshal(msg.payload, &data) == nil {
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
					items = append(items, v.Name+" "+v.Description)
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
					m.modalItems = append(m.modalItems, point.Preview)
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
					m.modalPrompt = "First-run setup — choose an authentication provider"
				}
				for _, v := range payload.Providers {
					m.providerMethods[v.ID] = append([]string(nil), v.Methods...)
					title := v.Name
					if title == "" {
						title = v.ID
					}
					if v.SignedIn {
						title += " (signed in)"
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
		if isSwitch {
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
				m.closeSessionPicker()
				retired := m.finishSessionSwitch()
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
				return m, tea.Batch(retired, m.startPagedReplay(), request(m.host, "commands", map[string]any{}))
			}
			m.sessionSwitchFailed()
			m.err = "invalid session switch reply"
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
		if msg.name == "experimental_status" {
			var result struct {
				Installed bool   `json:"installed"`
				Enabled   bool   `json:"enabled"`
				Version   string `json:"version"`
			}
			if json.Unmarshal(msg.payload, &result) == nil {
				m.modal = "experimental"
				m.modalPrompt = "Experimental features"
				m.modalIndex = 0
				if !result.Installed {
					m.modalItems = []string{"Install Bun Runtime (Currently not installed)"}
					m.modalValues = []string{"prepare"}
				} else if result.Enabled {
					m.modalItems = []string{"Disable Bun Runtime (Currently ON)"}
					m.modalValues = []string{"disable"}
				} else {
					m.modalItems = []string{"Enable Bun Runtime (Currently OFF)"}
					m.modalValues = []string{"enable"}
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
					return m, tea.Batch(m.startPagedReplay(), request(m.host, "commands", map[string]any{}))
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
			return m, tea.Quit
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
		if m.remoteSessionID == "" && m.switchInFlight == "" && key != "ctrl+c" && key != "esc" && key != "ctrl+o" && key != "ctrl+t" && m.textarea.Value() == "" {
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
			if m.remoteSessionID != "" && m.running {
				m.err = "cannot stop a read-only Session from this window"
				return m, nil
			}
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
			if m.host != nil && m.remoteSessionID == "" && !m.lastEscape.IsZero() && time.Since(m.lastEscape) < 500*time.Millisecond {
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
	if m.remoteSessionID != "" {
		switch command {
		case "/session", "/sessions", "/new", "/exit", "/quit":
		default:
			m.err = "this Session belongs to another runtime (read-only); use /sessions or /new"
			return nil
		}
	}
	if m.switchInFlight != "" && command != "/exit" && command != "/quit" {
		m.err = "a Session switch is already in progress"
		return nil
	}
	m.textarea.Remember(value)
	m.textarea.Reset()
	if strings.HasPrefix(value, "/") {
		return m.command(value)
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
		m.switchInFlight = freshSessionSwitch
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
	case "/session", "/sessions":
		// One bounded page of session_catalog metadata; the whole-list `sessions`
		// reply stays supported for hosts that still answer it.
		return m.openSessionPicker()
	case "/rewind":
		return request(m.host, "rewind_points", map[string]any{})
	case "/skills":
		return requestAs(m.host, "skills_browse", "skills", map[string]any{})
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
	case "/help":
		return func() tea.Msg { return commandResult{name: "help", payload: json.RawMessage(`{"ok":true}`)} }
	}
	return m.invokeDynamicCommand(value)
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
			if !epochChanged && cursor < previous {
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
		// A failed turn never produces the idle snapshot follow-ups wait for, so
		// keeping them strands prompts forever.
		if len(m.followups) > 0 {
			m.followups = nil
		}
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
		// A cancelled turn never produces the idle snapshot follow-ups wait
		// for, so keeping them strands prompts forever.
		if len(m.followups) > 0 {
			m.followups = nil
		}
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
		var data struct {
			SessionID string          `json:"session_id"`
			Fresh     bool            `json:"fresh"`
			Snapshot  json.RawMessage `json:"snapshot"`
		}
		if err := json.Unmarshal(e.Raw, &data); err != nil || data.SessionID == "" {
			m.sessionSwitchFailed()
			m.err = "invalid session.switched event"
			return
		}
		if m.switchInFlight != "" && m.switchInFlight != freshSessionSwitch && m.switchInFlight != data.SessionID {
			return
		}
		m.pendingSessionCmd = m.finishSessionSwitch()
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
			var state struct {
				Busy bool `json:"busy"`
			}
			if json.Unmarshal(data.Snapshot, &state) == nil {
				m.running = state.Busy
			}
		}
		m.status = i18n.T("status.loading_transcript")
		if m.running {
			m.status = i18n.T("status.working_lower")
		}
	case "session.switch_failed":
		var data struct {
			Target string `json:"target"`
			Detail string `json:"detail"`
		}
		if json.Unmarshal(e.Raw, &data) != nil {
			m.sessionSwitchFailed()
			m.err = "invalid session switch failure"
			return
		}
		if data.Target != "" && m.switchInFlight != "" && data.Target != m.switchInFlight {
			return
		}
		m.sessionSwitchFailed()
		m.err = "switch_session: " + data.Detail
	case "session.snapshot":
		m.running = frame.Busy
		// The runtime's busy flag is authoritative: a snapshot settles the abort
		// posture either way.
		m.aborting = m.aborting && frame.Busy
	case "ui.request":
		if m.remoteSessionID != "" {
			m.protocolNotice("Session has a pending input request in its owner window")
			return
		}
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
