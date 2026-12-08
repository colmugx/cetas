// Package tui hosts the Cetas terminal in Bubble Tea v2. MoonBit/Posoco
// remains the sole authority for provider, session and turn state.
package tui

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"charm.land/bubbles/v2/viewport"
	tea "charm.land/bubbletea/v2"
	"charm.land/glamour/v2"
	"github.com/colmugx/cetas/cetas-go/internal/i18n"
	"github.com/colmugx/cetas/cetas-go/internal/tui/composer"
	"github.com/colmugx/cetas/cetas-go/internal/tui/overlays"
	transcriptui "github.com/colmugx/cetas/cetas-go/internal/tui/transcript"
	"github.com/colmugx/cetas/cetas-go/internal/wire"
)

type Runtime interface {
	Request(context.Context, string, any) (json.RawMessage, error)
	Events() <-chan wire.Event
	Errors() <-chan error
	Close(context.Context) error
}

type runtimeHost = Runtime
type Startup func() (Runtime, bool, error)

// LaunchOptions configures optional direct-message startup and session resume
// when Cetas is launched from the CLI or an external agent/multiplexer.
type LaunchOptions struct {
	InitialPrompt  string
	InitialSession string
}

type clockTick time.Time
type warmMarkdownMsg struct{}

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
	start         Startup
	version       string
	fragments     map[int]toolFragment
	surface       surfaceState
	host          runtimeHost
	feed          <-chan wire.Event
	textarea      composer.Model
	blocks        map[int]transcriptui.Block
	viewport      viewport.Model
	virtualScroll *virtualTranscript
	document      documentState
	presentation  presentationFrame
	replay        *pagedReplay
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
	turnFSM                     turnFSM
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
	pendingAskReject string
	nextPicker       string
	lastEscape       time.Time
	pendingProvider  string
	authID           string
	providerMethods  map[string][]string
	dynamicCommands  map[string]registeredCommand
	// skillNames is the composed catalog snapshot used to label `$name`
	// mentions in the live transcript; replay derives the same rows from the
	// persisted activation envelopes.
	skillNames         map[string]bool
	commandSession     string
	nextCommandRequest int
	// commandRequestInFlight is the request_id of the outstanding dynamic command;
	// completions that do not match it are stale and dropped.
	commandRequestInFlight string
	session                string
	status                 string
	err                    string
	// CLI-supplied initial session and prompt, dispatched once the runtime
	// attaches and settles on the target session.
	initialPrompt     string
	initialSession    string
	initialDispatched bool
	// Retain the original startup cause even when the user later presses
	// Enter or opens a picker without a connected host.
	startupFailure  string
	presentedError  string
	clockGeneration uint64
	clockDue        time.Time
	// A first ctrl+c arms the two-press exit confirmation; the prior status is
	// restored if the window expires without a second press.
	exitConfirmAt         time.Time
	exitConfirmPrevStatus string
	showThinking          bool
	showTools             bool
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
	return NewWithOptions(start, version, LaunchOptions{})
}

func NewWithOptions(start Startup, version string, opts LaunchOptions) tea.Model {
	m := newModel()
	m.start = start
	m.version = version
	m.initialPrompt = strings.TrimSpace(opts.InitialPrompt)
	m.initialSession = strings.TrimSpace(opts.InitialSession)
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
// alternatives. The skills browser is a top-down list like cetas-js's overlay,
// so it keeps the catalog order and starts on the first row.
func (m *model) installCompletion(kind string, items, values []string) {
	if len(items) == 0 {
		return
	}
	count := len(items)
	m.modal = kind
	m.modalItems = make([]string, count)
	m.modalValues = make([]string, count)
	if kind == "skills_browse" {
		copy(m.modalItems, items)
		copy(m.modalValues, values)
		m.modalIndex = 0
		return
	}
	for i := range items {
		m.modalItems[count-1-i] = items[i]
		m.modalValues[count-1-i] = values[i]
	}
	m.modalIndex = count - 1
}

// pagedHost routes transcript paging through this process's own harness.
func (m *model) pagedHost() runtimeHost {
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
