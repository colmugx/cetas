package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/colmugx/cetas/cetas-go/internal/peer"
)

// peerHost binds the Go process's M7 runtime to this Harness: the registry and
// transport live here, while every model-facing action travels over the
// EventHub tool bridge and every delivery enters the session through the
// ordinary `turn_start` command.
//
// Web, ACP, Run, and Memoh never construct a Harness, so this wiring cannot
// reach them.
type peerHost struct {
	host *Host

	mu        sync.Mutex
	service   *peer.Service
	sessionID string
	cwd       string
	model     string
	perm      string
	home      string
	busy      bool
	// waking is true between submitting a wake `turn_start` and the matching
	// `turn.started`. It closes the window in which two inbound messages could
	// both observe an idle session and race two turns at the same console.
	waking     bool
	queue      []peer.Message
	envelopes  []string
	autoTurns  int32
	expectAuto bool
	delegates  map[string]chan delegateOutcome
	// injected holds envelopes folded into a running turn, keyed by the Agent's
	// command id. A queued step message is not a delivery: the turn can end
	// before applying it, and `message.undelivered` is what turns that back
	// into queued mail instead of a lost message.
	injected map[string]injectedMail
}

// injectedMail is one envelope waiting for its delivery fact.
type injectedMail struct {
	msg      peer.Message
	envelope string
}

const (
	// peerWakeTurnCap is the fixed ceiling on consecutive automatic wake turns
	// between human turns. Reaching it parks mail in the inbox instead of
	// letting two sessions ping-pong without bound.
	peerWakeTurnCap int32 = 8
	// peerInboxLimit mirrors the transport's bounded inbox.
	peerInboxLimit = 50
)

type delegateOutcome struct {
	ok   bool
	text string
}

func newPeerHost(host *Host) *peerHost {
	return &peerHost{
		host:      host,
		delegates: map[string]chan delegateOutcome{},
		injected:  map[string]injectedMail{},
	}
}

// handle observes one EventHub frame. It never blocks the pump: tool requests
// and delegate results are dispatched on their own goroutines.
func (p *peerHost) handle(kind string, payload []byte) {
	if p == nil {
		return
	}
	switch kind {
	case "infra.boot", "infra.state", "infra.ready":
		var frame struct {
			Status   string `json:"status"`
			Snapshot struct {
				SessionID  string `json:"session_id"`
				Model      string `json:"model"`
				Cwd        string `json:"cwd"`
				Permission string `json:"permission"`
			} `json:"snapshot"`
		}
		if err := json.Unmarshal(payload, &frame); err != nil {
			return
		}
		if frame.Status != "ready" && (kind != "infra.ready" || frame.Snapshot.SessionID == "") {
			return
		}
		p.bind(frame.Snapshot.SessionID, frame.Snapshot.Cwd, frame.Snapshot.Model, frame.Snapshot.Permission)
	case "session.switched":
		var frame struct {
			Snapshot struct {
				SessionID  string `json:"session_id"`
				Model      string `json:"model"`
				Cwd        string `json:"cwd"`
				Permission string `json:"permission"`
			} `json:"snapshot"`
			Fresh bool `json:"fresh"`
		}
		if err := json.Unmarshal(payload, &frame); err != nil {
			return
		}
		p.bind(frame.Snapshot.SessionID, frame.Snapshot.Cwd, frame.Snapshot.Model, frame.Snapshot.Permission)
	case "session.redirect":
		var frame struct {
			From string `json:"from"`
			To   string `json:"to"`
		}
		if err := json.Unmarshal(payload, &frame); err != nil || frame.To == "" {
			return
		}
		p.mu.Lock()
		match := frame.From == p.sessionID
		cwd, model, perm := p.cwd, p.model, p.perm
		p.mu.Unlock()
		if match {
			p.bind(frame.To, cwd, model, perm)
		}
	case "turn.accepted":
		p.broadcastSessionFrame(payload)
	case "turn.started":
		p.mu.Lock()
		p.busy = true
		p.waking = false
		if p.expectAuto {
			p.expectAuto = false
		} else {
			// Human (or command) input resets the automatic round budget.
			p.autoTurns = 0
		}
		service := p.service
		p.mu.Unlock()
		if service != nil {
			_ = service.SetBusy(true)
		}
		p.broadcastSessionFrame(payload)
	case "assistant.text_delta", "assistant.reasoning_delta", "tool.args_delta", "tool.started", "tool.completed":
		p.broadcastSessionFrame(payload)
	case "turn.completed", "turn.failed", "turn.abort_result", "turn.cancelled":
		p.mu.Lock()
		p.busy = false
		// A terminal without a `turn.started` means the wake command was
		// accepted but the turn never began; release the in-flight marker so a
		// later human turn is not mistaken for an automatic one.
		if p.expectAuto {
			p.expectAuto = false
			p.waking = false
		}
		service := p.service
		p.mu.Unlock()
		if service != nil {
			_ = service.SetBusy(false)
		}
		p.broadcastSessionFrame(payload)
		go p.flush()
	case "message.applied":
		p.settleInjected(payload, true)
	case "message.undelivered":
		p.settleInjected(payload, false)
	case "peer.host.request":
		go p.handleToolRequest(payload)
	case "peer.host.delegate_result":
		p.handleDelegateResult(payload)
	}
}

func (p *peerHost) broadcastSessionFrame(payload []byte) {
	p.mu.Lock()
	service := p.service
	sessionID := p.sessionID
	p.mu.Unlock()
	if service == nil || sessionID == "" {
		return
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return
	}
	var isRemote bool
	if rem, ok := raw["remote"]; ok && json.Unmarshal(rem, &isRemote) == nil && isRemote {
		return
	}
	var frameSession string
	if sidRaw, ok := raw["session_id"]; ok && json.Unmarshal(sidRaw, &frameSession) == nil && frameSession != "" && frameSession != sessionID {
		return
	}
	sidBytes, _ := json.Marshal(sessionID)
	raw["session_id"] = sidBytes
	raw["remote"] = json.RawMessage("true")
	delete(raw, "runtime_epoch")
	delete(raw, "cursor")
	delete(raw, "cursor_advance")
	delete(raw, "high_water_cursor")
	delete(raw, "seq")
	delete(raw, "event_id")
	encoded, err := json.Marshal(raw)
	if err != nil {
		return
	}
	service.BroadcastSessionEvent(encoded)
}

func (p *peerHost) onSessionEvent(eventJSON []byte) {
	if p == nil || p.host == nil || len(eventJSON) == 0 {
		return
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(eventJSON, &raw); err != nil {
		return
	}
	var eventType string
	if typeRaw, ok := raw["type"]; !ok || json.Unmarshal(typeRaw, &eventType) != nil || eventType == "" {
		return
	}
	p.mu.Lock()
	sessionID := p.sessionID
	if sessionID == "" {
		p.mu.Unlock()
		return
	}
	switch eventType {
	case "turn.accepted", "turn.started":
		p.busy = true
	case "turn.completed", "turn.failed", "turn.abort_result", "turn.cancelled":
		p.busy = false
	}
	p.mu.Unlock()

	sidBytes, _ := json.Marshal(sessionID)
	raw["session_id"] = sidBytes
	raw["remote"] = json.RawMessage("true")
	delete(raw, "runtime_epoch")
	delete(raw, "cursor")
	delete(raw, "cursor_advance")
	delete(raw, "high_water_cursor")
	normalized, err := json.Marshal(raw)
	if err != nil {
		return
	}
	p.host.injectPeerEvent(Event{
		Type: eventType,
		Raw:  json.RawMessage(normalized),
	})
}

// bind starts or rebinds the service to the active session. A session switch
// closes the previous endpoint and republishes under the new identity; if
// another Cetas instance already occupies `sessionID`, `StartShared` joins the
// session symmetrically without master/slave distinction and takes over the
// lease when earlier occupants leave.
func (p *peerHost) bind(sessionID, cwd, model, permission string) {
	if sessionID == "" || cwd == "" {
		return
	}
	p.mu.Lock()
	if p.service != nil && p.sessionID == sessionID {
		p.cwd, p.model, p.perm = cwd, model, permission
		p.mu.Unlock()
		return
	}
	previous := p.service
	p.service = nil
	p.sessionID = sessionID
	p.cwd, p.model, p.perm = cwd, model, permission
	p.queue = nil
	p.envelopes = nil
	p.autoTurns = 0
	p.expectAuto = false
	p.waking = false
	p.busy = false
	p.mu.Unlock()
	if previous != nil {
		_ = previous.Close()
	}
	home := cetasHome()
	p.mu.Lock()
	p.home = home
	p.mu.Unlock()
	policy := peer.DefaultPolicy()
	inbound, err := readPeerInbound(home, os.Getenv("CETAS_PEER_INBOUND"))
	if err != nil {
		p.host.report(fmt.Errorf("peer inbound policy: %w", err))
		return
	}
	policy.Inbound = inbound
	policy.Delegate = os.Getenv("CETAS_PEER_DELEGATE") == "1"
	cfg := peer.Config{
		Dir:            filepath.Join(home, ".cetas", "peers"),
		SessionID:      sessionID,
		Surface:        peer.SurfaceGo,
		Cwd:            cwd,
		Model:          model,
		PermissionMode: permission,
		Policy:         policy,
		Deliver:        p.deliver,
		OnSessionEvent: p.onSessionEvent,
	}
	if policy.Delegate {
		cfg.Delegate = p.delegate
	}
	service, err := peer.StartShared(cfg)
	if err != nil {
		p.host.report(fmt.Errorf("peer endpoint %s: %w", sessionID, err))
		return
	}
	p.mu.Lock()
	if p.sessionID != sessionID {
		// A switch landed while this endpoint was binding; the newer bind owns
		// the session and this one must not linger.
		p.mu.Unlock()
		_ = service.Close()
		return
	}
	p.service = service
	busy := p.busy
	p.mu.Unlock()
	if busy {
		_ = service.SetBusy(true)
	}
}

// cetasHome mirrors `cetas_core.cetas_home`: CETAS_HOME, then the platform
// home. Peer state lives under `<home>/.cetas/peers`.
func cetasHome() string {
	if home := strings.TrimSpace(os.Getenv("CETAS_HOME")); home != "" {
		return home
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return home
	}
	return "."
}

// deliver hands mail to the running turn when there is one, and otherwise
// starts one bounded wake turn. Returning false turns into an explicit
// transport backpressure, never a silent drop.
//
// While a turn runs the mail is injected at the Agent's next step boundary —
// before the next model call, never inside a running tool. Injection is only
// an admission attempt: a turn that ends first, or an Agent that refuses the
// step target, leaves the mail queued for the next legal scheduling point.
func (p *peerHost) deliver(ctx context.Context, msg peer.Message, envelope string) bool {
	p.mu.Lock()
	if p.service == nil {
		p.mu.Unlock()
		return false
	}
	if p.busy {
		sessionID := p.sessionID
		p.mu.Unlock()
		injected := p.inject(ctx, sessionID, msg, envelope)
		p.mu.Lock()
		if injected {
			// The envelope is already inside the running turn; it must not
			// also sit in the queue and be replayed at the next boundary.
			p.mu.Unlock()
			return true
		}
	}
	if p.busy || p.waking || len(p.queue) > 0 || p.autoTurns >= peerWakeTurnCap {
		// The wake budget is a park, not a rejection: mail stays in the inbox
		// and is delivered after the next human turn resets the budget. Only a
		// full inbox is backpressure.
		if len(p.queue) >= peerInboxLimit {
			p.mu.Unlock()
			return false
		}
		p.queue = append(p.queue, msg)
		p.envelopes = append(p.envelopes, envelope)
		p.mu.Unlock()
		return true
	}
	p.autoTurns++
	p.expectAuto = true
	p.waking = true
	sessionID := p.sessionID
	service := p.service
	p.mu.Unlock()
	// Report the coming turn before asking for it: a concurrent idle
	// subscription must not read the instant before this turn as an idle
	// boundary and answer with a notice the turn immediately contradicts.
	markBusy(service, true)
	if p.startTurn(ctx, sessionID, envelope, msg) {
		return true
	}
	// The turn never started, so the session is idle again — and any
	// subscription waiting on it is now right to resolve.
	markBusy(service, false)
	// Another actor may have won the turn race. Keep the accepted message for
	// the next boundary instead of losing it, or report backpressure when the
	// queue is already at its bound.
	p.mu.Lock()
	if p.autoTurns > 0 {
		p.autoTurns--
	}
	p.expectAuto = false
	p.waking = false
	if len(p.queue) < peerInboxLimit {
		p.queue = append(p.queue, msg)
		p.envelopes = append(p.envelopes, envelope)
		p.mu.Unlock()
		return true
	}
	p.mu.Unlock()
	return false
}

// inject asks the Agent to fold one accepted envelope into the turn that is
// already running. It is called without `p.mu` held: the command round trip
// must never block the event pump.
func (p *peerHost) inject(ctx context.Context, sessionID string, msg peer.Message, envelope string) bool {
	injectCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	payload, err := p.host.requestNative(injectCtx, "peer_inject", map[string]any{
		"session_id": sessionID,
		"envelope":   envelope,
	})
	if err != nil {
		// A shim without the command, or a refusal, is not a delivery.
		return false
	}
	// The id is the Agent's own correlation for this queued message: an
	// accepted step message is not a delivery, so the envelope is held here
	// until `message.applied` or `message.undelivered` says what happened.
	var result struct {
		Accepted  bool   `json:"accepted"`
		CommandID string `json:"command_id"`
	}
	if err := json.Unmarshal(payload, &result); err != nil || !result.Accepted {
		return false
	}
	p.mu.Lock()
	if len(p.injected) >= peerInboxLimit {
		p.mu.Unlock()
		return false
	}
	p.injected[result.CommandID] = injectedMail{msg: msg, envelope: envelope}
	p.mu.Unlock()
	return true
}

// settleInjected applies one delivery fact. An applied envelope is done; one
// the turn ended before applying goes back into the inbox and a wake turn is
// scheduled, so mid-turn delivery can never lose mail.
func (p *peerHost) settleInjected(payload []byte, applied bool) {
	var frame struct {
		CommandID string `json:"command_id"`
	}
	if err := json.Unmarshal(payload, &frame); err != nil || frame.CommandID == "" {
		return
	}
	p.mu.Lock()
	entry, found := p.injected[frame.CommandID]
	if found {
		delete(p.injected, frame.CommandID)
	}
	if !found || applied || p.service == nil {
		p.mu.Unlock()
		return
	}
	if len(p.queue) >= peerInboxLimit {
		p.mu.Unlock()
		p.host.report(fmt.Errorf("peer mail from %s was not applied and the inbox is full", entry.msg.FromSession))
		return
	}
	p.queue = append(p.queue, entry.msg)
	p.envelopes = append(p.envelopes, entry.envelope)
	p.mu.Unlock()
	go p.flush()
}

// flush starts the next queued wake turn after a turn ends. It runs one
// message at a time so a burst cannot starve the interactive session.
func (p *peerHost) flush() {
	for {
		p.mu.Lock()
		if p.service == nil || p.busy || p.waking || len(p.queue) == 0 {
			p.mu.Unlock()
			return
		}
		if p.autoTurns >= peerWakeTurnCap {
			p.mu.Unlock()
			return
		}
		msg := p.queue[0]
		envelope := p.envelopes[0]
		p.queue = p.queue[1:]
		p.envelopes = p.envelopes[1:]
		p.autoTurns++
		p.expectAuto = true
		p.waking = true
		sessionID := p.sessionID
		service := p.service
		p.mu.Unlock()
		markBusy(service, true)
		if !p.startTurn(context.Background(), sessionID, envelope, msg) {
			markBusy(service, false)
			p.mu.Lock()
			if p.autoTurns > 0 {
				p.autoTurns--
			}
			p.expectAuto = false
			p.waking = false
			// Put it back at the front: a failed start is a scheduling race,
			// not a reason to drop an already-acknowledged message.
			p.queue = append([]peer.Message{msg}, p.queue...)
			p.envelopes = append([]string{envelope}, p.envelopes...)
			p.mu.Unlock()
			return
		}
		return
	}
}

// markBusy republishes this session's activity to the peer runtime. It is the
// host's own report — never a peer's claim — and it is what resolves and
// bounds idle subscriptions.
func markBusy(service *peer.Service, busy bool) {
	if service == nil {
		return
	}
	if err := service.SetBusy(busy); err != nil {
		// Presence is advisory: a failed republish must not stop a turn.
		_ = err
	}
}

func (p *peerHost) startTurn(ctx context.Context, sessionID, envelope string, msg peer.Message) bool {
	startCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	_, err := p.host.Request(startCtx, "turn_start", map[string]any{
		"session_id": sessionID,
		"prompt":     envelope,
	})
	if err != nil {
		p.host.report(fmt.Errorf("peer wake for %s: %w", msg.FromSession, err))
		return false
	}
	return true
}

// handleToolRequest serves one peer_* tool call and answers through the same
// correlated bridge the Agent is waiting on.
//
// The operation set is closed: it is the six composed peer tools and nothing
// else. `peer_send` with `notify_when_idle` uses the one-shot subscription this
// host advertises: the target answers on the connection the send opened, so no
// frame field can redirect the notice. No operation here lists, releases, or
// discards held mail — that queue belongs to the local user.
func (p *peerHost) handleToolRequest(payload []byte) {
	var frame struct {
		SessionID string          `json:"session_id"`
		RequestID string          `json:"request_id"`
		Request   json.RawMessage `json:"request"`
	}
	if err := json.Unmarshal(payload, &frame); err != nil || frame.RequestID == "" {
		return
	}
	var request struct {
		Op             string `json:"op"`
		SessionID      string `json:"session_id"`
		Text           string `json:"text"`
		Task           string `json:"task"`
		TimeoutMS      int32  `json:"timeout_ms"`
		Correlation    string `json:"correlation_id"`
		NotifyWhenIdle bool   `json:"notify_when_idle"`
	}
	if err := json.Unmarshal(frame.Request, &request); err != nil {
		p.answerTool(frame.SessionID, frame.RequestID, false, "peer request is malformed", nil)
		return
	}
	p.mu.Lock()
	service := p.service
	self := p.sessionID
	p.mu.Unlock()
	if service == nil {
		p.answerTool(frame.SessionID, frame.RequestID, false, "peer transport is not enabled for this session", nil)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 11*time.Minute)
	defer cancel()
	switch request.Op {
	case "list":
		peers, err := service.List(ctx)
		if err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		details := make([]map[string]any, 0, len(peers))
		var lines []string
		for _, d := range peers {
			details = append(details, map[string]any{
				"session_id": d.SessionID, "name": d.Name, "surface": d.Surface,
				"cwd": d.Cwd, "model": d.Model, "busy": d.Busy,
				"capabilities": d.Capabilities,
			})
			lines = append(lines, fmt.Sprintf("%s (%s, %s)%s", d.SessionID, d.Name, d.Surface, map[bool]string{true: " [busy]", false: ""}[d.Busy]))
		}
		if len(lines) == 0 {
			lines = []string{"no other live Cetas sessions"}
		}
		p.answerTool(frame.SessionID, frame.RequestID, true, strings.Join(lines, "\n"), map[string]any{"peers": details, "self": self})
	case "inspect":
		d, err := service.Inspect(ctx, request.SessionID)
		if err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		raw, _ := json.Marshal(d)
		p.answerTool(frame.SessionID, frame.RequestID, true, string(raw), map[string]any{"peer": d})
	case "send":
		d, err := service.Inspect(ctx, request.SessionID)
		if err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		// The subscription is opt-in and only meaningful for a target that
		// honours it; asking anyway would advertise a notice the sender can
		// never receive.
		if request.NotifyWhenIdle && advertisesIdle(d) {
			outcome, err := service.Subscribe(ctx, d, newPeerMessageID(), newPeerCorrelationID(), request.Text, peerTimeout(request.TimeoutMS))
			if err != nil {
				p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
				return
			}
			ok := outcome.Ack.Status == peer.AckAccepted
			details := map[string]any{"status": outcome.Ack.Status, "notified": outcome.Notified}
			content := fmt.Sprintf("%s: %s", outcome.Ack.Status, admittedDetail(outcome.Ack))
			if outcome.Notified {
				details["correlation_id"] = outcome.Notice.CorrelationID
				details["idle_at_ms"] = outcome.Notice.IdleAtMS
				content = fmt.Sprintf("%s: %s; the target reported idle at %d", outcome.Ack.Status, admittedDetail(outcome.Ack), outcome.Notice.IdleAtMS)
			} else if ok {
				content = fmt.Sprintf("%s: %s; no idle notice arrived before the deadline", outcome.Ack.Status, admittedDetail(outcome.Ack))
			}
			p.answerTool(frame.SessionID, frame.RequestID, ok, content, details)
			return
		}
		ack, err := service.Send(ctx, d, newPeerMessageID(), request.Text)
		if err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		// Only `accepted` means the target admitted the text. `held` means the
		// target parked it for its own user to release, so the model must not
		// report the message as delivered or wait for an answer.
		ok := ack.Status == peer.AckAccepted
		p.answerTool(frame.SessionID, frame.RequestID, ok, fmt.Sprintf("%s: %s", ack.Status, admittedDetail(ack)), map[string]any{"status": ack.Status})
	case "ask", "delegate":
		d, err := service.Inspect(ctx, request.SessionID)
		if err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		timeout := peerTimeout(request.TimeoutMS)
		var reply peer.Reply
		if request.Op == "ask" {
			reply, err = service.Ask(ctx, d, newPeerCorrelationID(), request.Text, timeout)
		} else {
			reply, err = service.Delegate(ctx, d, newPeerCorrelationID(), request.Task, timeout)
		}
		if err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		p.answerTool(frame.SessionID, frame.RequestID, reply.OK, reply.Envelope(d.Surface), map[string]any{
			"correlation_id": reply.CorrelationID, "code": reply.Code,
		})
	case "reply":
		if err := service.Reply(request.Correlation, request.Text, true, "ok"); err != nil {
			p.answerTool(frame.SessionID, frame.RequestID, false, err.Error(), nil)
			return
		}
		p.answerTool(frame.SessionID, frame.RequestID, true, "reply delivered", nil)
	default:
		p.answerTool(frame.SessionID, frame.RequestID, false, "unknown peer operation: "+request.Op, nil)
	}
}

// advertisesIdle reports whether a target honours the one-shot idle
// subscription this host can open.
func advertisesIdle(d peer.Descriptor) bool {
	for _, capability := range d.Capabilities {
		if capability == peer.CapabilityNotifyOnIdle {
			return true
		}
	}
	return false
}

// admittedDetail keeps the ack detail readable when the target sent none.
func admittedDetail(ack peer.Ack) string {
	if ack.Detail == "" {
		return "message admitted"
	}
	return ack.Detail
}

// holdCommand serves the terminal's local review queue for parked peer mail.
//
// This is the human-only path. The model-facing tool bridge in
// `handleToolRequest` has a closed set of operations and none of them lists,
// releases, or discards held mail, so delivering withheld mail is always an
// explicit decision made in the terminal.
func (p *peerHost) holdCommand(command string, args any) (json.RawMessage, error) {
	if p == nil {
		return nil, errors.New("peer transport is not available in this process")
	}
	p.mu.Lock()
	service := p.service
	p.mu.Unlock()
	if service == nil {
		return nil, errors.New("peer transport is not enabled for this session")
	}
	if command == "peer_held" {
		return peerHeldReply(service.Held())
	}
	fields, _ := args.(map[string]any)
	messageID, _ := fields["message_id"].(string)
	action, _ := fields["action"].(string)
	if messageID == "" {
		return nil, errors.New("peer hold release needs a message id")
	}
	if action == "discard" {
		if err := service.DiscardHeld(messageID); err != nil {
			return nil, err
		}
		return peerHeldReply(service.Held(), "discarded "+messageID)
	}
	if action != "release" {
		return nil, fmt.Errorf("unknown peer hold action %q", action)
	}
	released, err := service.ReleaseHeld(messageID)
	if err != nil {
		return nil, err
	}
	return peerHeldReply(service.Held(), fmt.Sprintf("released %s from %s into this session",
		released.Message.MessageID, released.Message.FromName))
}

// peerHeldReply renders the review queue as terminal transcript lines. The
// queue is bounded and every line stays short enough to read at a glance.
func peerHeldReply(held []peer.HeldMessage, notice ...string) (json.RawMessage, error) {
	lines := make([]string, 0, len(held)+2)
	// The outcome of the release the user just asked for comes first; the
	// remaining queue follows.
	lines = append(lines, notice...)
	if len(held) == 0 {
		lines = append(lines, "no held peer mail")
	} else {
		lines = append(lines, fmt.Sprintf("held peer mail (%d) — /peer release <id> · /peer discard <id>", len(held)))
	}
	for _, item := range held {
		lines = append(lines, fmt.Sprintf("%s · %s · %s (%s %s) · %s · %s",
			item.Message.MessageID, item.Message.Kind, item.Message.FromName,
			item.Message.FromSurface, item.Message.FromSession, item.Reason,
			peerPreview(item.Message.Text)))
	}
	return json.Marshal(map[string]any{"lines": lines})
}

// peerPreview keeps one held body to a single readable line.
func peerPreview(text string) string {
	const limit = 80
	text = strings.Join(strings.Fields(text), " ")
	runes := []rune(text)
	if len(runes) <= limit {
		return text
	}
	// Peer bodies are arbitrary text; clip by rune so a UTF-8 character is
	// never split in the terminal.
	return string(runes[:limit]) + "…"
}

func (p *peerHost) answerTool(sessionID, requestID string, ok bool, content string, details map[string]any) {
	result := map[string]any{"ok": ok, "content": content}
	if details != nil {
		result["details"] = details
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_, err := p.host.requestNative(ctx, "peer_host_result", map[string]any{
		"session_id": sessionID,
		"request_id": requestID,
		"result":     result,
	})
	if err != nil {
		p.host.report(fmt.Errorf("peer tool result %s: %w", requestID, err))
	}
}

// delegate runs one inbound delegated task through the target's own MoonBit
// subagent composition and waits for its bounded summary.
func (p *peerHost) delegate(ctx context.Context, msg peer.Message, budget peer.DelegateBudget) (string, error) {
	p.mu.Lock()
	sessionID := p.sessionID
	p.mu.Unlock()
	requestID := newPeerMessageID()
	answer := make(chan delegateOutcome, 1)
	p.mu.Lock()
	p.delegates[requestID] = answer
	p.mu.Unlock()
	defer func() {
		p.mu.Lock()
		delete(p.delegates, requestID)
		p.mu.Unlock()
	}()
	startCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	_, err := p.host.requestNative(startCtx, "peer_delegate_start", map[string]any{
		"session_id": sessionID,
		"request_id": requestID,
		"task":       peer.Envelope(msg, msg.FromName),
		"timeout_ms": int32(budget.Timeout / time.Millisecond),
	})
	if err != nil {
		return "", err
	}
	select {
	case outcome := <-answer:
		if !outcome.ok {
			return "", fmt.Errorf("%s", outcome.text)
		}
		return outcome.text, nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (p *peerHost) handleDelegateResult(payload []byte) {
	var frame struct {
		SessionID string `json:"session_id"`
		RequestID string `json:"request_id"`
		OK        bool   `json:"ok"`
		Text      string `json:"text"`
	}
	if err := json.Unmarshal(payload, &frame); err != nil {
		return
	}
	p.mu.Lock()
	// A result belongs to the session that requested it. A frame from a
	// previous (switched-away) session must not settle the current one.
	if frame.SessionID != "" && frame.SessionID != p.sessionID {
		p.mu.Unlock()
		return
	}
	answer := p.delegates[frame.RequestID]
	p.mu.Unlock()
	if answer != nil {
		select {
		case answer <- delegateOutcome{ok: frame.OK, text: frame.Text}:
		default:
		}
	}
}

// close releases the endpoint and any queued wakeups.
func (p *peerHost) close() {
	p.mu.Lock()
	service := p.service
	p.service = nil
	p.queue = nil
	p.envelopes = nil
	p.waking = false
	p.expectAuto = false
	p.busy = false
	p.mu.Unlock()
	if service != nil {
		_ = service.Close()
	}
}

func peerTimeout(ms int32) time.Duration {
	if ms <= 0 {
		return 120 * time.Second
	}
	if ms > 600000 {
		ms = 600000
	}
	return time.Duration(ms) * time.Millisecond
}

var (
	peerSeqMu sync.Mutex
	peerSeq   uint64
)

func newPeerMessageID() string {
	peerSeqMu.Lock()
	peerSeq++
	seq := peerSeq
	peerSeqMu.Unlock()
	return fmt.Sprintf("msg_%d_%d", time.Now().UnixNano(), seq)
}

func newPeerCorrelationID() string {
	peerSeqMu.Lock()
	peerSeq++
	seq := peerSeq
	peerSeqMu.Unlock()
	return fmt.Sprintf("corr_%d_%d", time.Now().UnixNano(), seq)
}
