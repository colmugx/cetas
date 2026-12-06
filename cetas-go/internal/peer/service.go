package peer

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/colmugx/cetas/cetas-go/internal/peertransport"
)

// InboundMode is the target-side policy for unsolicited cross-session mail.
type InboundMode string

const (
	// InboundAccept queues mail for the session (the same-user default).
	InboundAccept InboundMode = "accept"
	// InboundHold parks mail until the local user releases it.
	InboundHold InboundMode = "hold"
	// InboundRefuse rejects all cross-session mail.
	InboundRefuse InboundMode = "refuse"
)

// Policy is the local authority for inbound peer traffic. It is never derived
// from a message field.
type Policy struct {
	Inbound  InboundMode
	MaxInbox int32
	// MaxHeld bounds the local review queue for parked mail. Ten MiB-scale
	// frames are enough for a human to triage; a full queue reports
	// backpressure instead of growing without bound.
	MaxHeld      int32
	SenderBurst  int32
	SenderWindow time.Duration
	// MaxIdleNotices bounds concurrent one-shot idle subscriptions, so a peer
	// cannot park an unbounded set of connections waiting for this session to
	// go quiet. A full budget reports backpressure instead of queueing.
	MaxIdleNotices int32
	// IdleSettle is how long a subscription admitted into an apparently idle
	// session waits before it accepts that observation. It covers the window
	// in which the host's own delivery is starting the turn that will handle
	// the mail: without it, a subscription could report "idle" for the moment
	// just before that turn began.
	IdleSettle time.Duration
	// Delegate enables locally authorized bounded delegation. It is false
	// unless the host explicitly composes a delegate runner.
	Delegate bool
}

// DefaultPolicy is same-user acceptance with the documented bounds.
func DefaultPolicy() Policy {
	return Policy{
		Inbound:        InboundAccept,
		MaxInbox:       50,
		MaxHeld:        10,
		SenderBurst:    20,
		SenderWindow:   time.Minute,
		MaxIdleNotices: 8,
		IdleSettle:     150 * time.Millisecond,
	}
}

// DelegateBudget bounds one delegated task before the target runs it.
type DelegateBudget struct {
	Timeout        time.Duration
	MaxTools       int32
	MaxOutputChars int32
}

// DefaultDelegateBudget is the documented delegate ceiling.
func DefaultDelegateBudget() DelegateBudget {
	return DelegateBudget{Timeout: 10 * time.Minute, MaxTools: 8, MaxOutputChars: 16 * 1024}
}

// Config binds a Service to one session.
type Config struct {
	Dir            string
	SessionID      string
	Name           string
	Surface        Surface
	Cwd            string
	Model          string
	PermissionMode string
	StartedAt      time.Time
	Policy         Policy
	// Deliver hands an accepted envelope to the host's session scheduler.
	// Returning false reports that the host could not admit it; the message
	// is then acknowledged as backpressure instead of silently dropped.
	Deliver func(context.Context, Message, string) bool
	// Delegate runs a bounded task under local permissions. Nil means the
	// delegate capability is not advertised.
	Delegate func(context.Context, Message, DelegateBudget) (string, error)
	// OnSessionEvent receives real-time turn/transcript synchronization frames
	// broadcast by another local Cetas process occupying the same session.
	OnSessionEvent func(eventJSON []byte)
}

// Service is one live peer endpoint. It does not run an Agent; the host's
// Deliver callback is the only path into a session.
type Service struct {
	registry       *Registry
	lease          *peertransport.Lease
	listener       net.Listener
	occKey         string
	occLease       *peertransport.Lease
	occListener    net.Listener
	policy         Policy
	descriptor     Descriptor
	deliver        func(context.Context, Message, string) bool
	delegate       func(context.Context, Message, DelegateBudget) (string, error)
	onSessionEvent func(eventJSON []byte)

	acceptDone    chan struct{}
	occAcceptDone chan struct{}
	syncOut       chan []byte
	syncDone      chan struct{}
	closeOnce     sync.Once
	closed        atomic.Bool

	mu          sync.Mutex
	inboxDepth  int32
	held        []HeldMessage
	seen        map[string]time.Time
	senderLog   map[string][]time.Time
	pending     map[string]chan Reply
	autoTurns   int32
	autoTurnCap int32
	// busy is this host's own observation of session activity, reported at
	// turn boundaries through SetBusy. A subscription resolves against it and
	// never against a claim inside a frame.
	busy bool
	// idleWake is replaced (and the old one closed) on every activity
	// transition, so a waiter re-observes instead of trusting a snapshot.
	idleWake chan struct{}
	// idleNotices counts live subscriptions against Policy.MaxIdleNotices.
	idleNotices int32
	// closing is closed by Close, so no waiter outlives the endpoint.
	closing chan struct{}
}

// Start acquires the lease, binds the endpoint, publishes the descriptor, and
// serves accepted connections. A second live owner gets ErrLeaseHeld.
func Start(cfg Config) (*Service, error) {
	return startService(cfg, false)
}

// StartShared joins a session in symmetric same-session full-duplex mode.
// Each occupant binds its own per-occupant endpoint (`<session_id>.p<pid>`)
// for real-time cross-process turn/transcript event synchronization, while
// coordinating on the canonical `<session_id>.lock` lease so the session
// endpoint remains continuously active until all Cetas instances leave.
func StartShared(cfg Config) (*Service, error) {
	return startService(cfg, true)
}

func startService(cfg Config, shared bool) (*Service, error) {
	if !validRegistrySession(cfg.SessionID) {
		return nil, fmt.Errorf("%w: session_id", ErrInvalidField)
	}
	if cfg.Policy.Inbound == "" {
		cfg.Policy.Inbound = InboundAccept
	}
	if cfg.Policy.MaxInbox <= 0 {
		cfg.Policy.MaxInbox = 50
	}
	if cfg.Policy.MaxHeld <= 0 {
		cfg.Policy.MaxHeld = 10
	}
	if cfg.Policy.SenderBurst <= 0 {
		cfg.Policy.SenderBurst = 20
	}
	if cfg.Policy.SenderWindow <= 0 {
		cfg.Policy.SenderWindow = time.Minute
	}
	if cfg.Policy.MaxIdleNotices <= 0 {
		cfg.Policy.MaxIdleNotices = 8
	}
	if cfg.Policy.IdleSettle <= 0 {
		cfg.Policy.IdleSettle = 150 * time.Millisecond
	}
	if cfg.StartedAt.IsZero() {
		cfg.StartedAt = time.Now()
	}
	registry := NewRegistry(cfg.Dir)
	if err := registry.Ensure(); err != nil {
		return nil, err
	}
	s := &Service{
		registry:       registry,
		policy:         cfg.Policy,
		deliver:        cfg.Deliver,
		delegate:       cfg.Delegate,
		onSessionEvent: cfg.OnSessionEvent,
		acceptDone:     make(chan struct{}),
		occAcceptDone:  make(chan struct{}),
		syncOut:        make(chan []byte, 512),
		syncDone:       make(chan struct{}),
		seen:           map[string]time.Time{},
		senderLog:      map[string][]time.Time{},
		pending:        map[string]chan Reply{},
		autoTurnCap:    8,
		idleWake:       make(chan struct{}),
		closing:        make(chan struct{}),
	}
	s.descriptor = Descriptor{
		Protocol:       Protocol,
		SessionID:      cfg.SessionID,
		Name:           s.resolveName(cfg),
		Surface:        cfg.Surface,
		PID:            int32(os.Getpid()),
		Cwd:            cfg.Cwd,
		Model:          cfg.Model,
		PermissionMode: cfg.PermissionMode,
		Busy:           false,
		Endpoint:       registry.endpointFor(cfg.SessionID),
		StartedAtMS:    cfg.StartedAt.UnixMilli(),
		Capabilities:   s.capabilities(cfg),
	}
	if shared && s.bindOccupantEndpoint(cfg.SessionID) {
		go s.occAcceptLoop()
	} else {
		close(s.occAcceptDone)
	}
	go s.syncLoop()

	lease, err := peertransport.AcquireLease(registry.leasePath(cfg.SessionID))
	if err != nil {
		if shared && errors.Is(err, peertransport.ErrLeaseHeld) {
			go s.standbyLoop(cfg)
			return s, nil
		}
		s.abortStartup()
		return nil, err
	}
	endpoint := registry.endpointPath(cfg.SessionID)
	listener, err := lease.Listen(endpoint)
	if err != nil {
		_ = lease.Close()
		s.abortStartup()
		return nil, err
	}
	s.lease = lease
	s.listener = listener
	if err := s.registry.Publish(s.descriptor); err != nil {
		listener.Close()
		_ = lease.Close()
		s.abortStartup()
		return nil, err
	}
	go s.acceptLoop()
	return s, nil
}

func (s *Service) bindOccupantEndpoint(sessionID string) bool {
	base := fmt.Sprintf("%s.p%d", sessionID, s.descriptor.PID)
	for slot := 1; slot <= 16; slot++ {
		occKey := base
		if slot > 1 {
			occKey = fmt.Sprintf("%s-%d", base, slot)
		}
		if !validRegistrySession(occKey) {
			return false
		}
		occLease, err := peertransport.AcquireLease(s.registry.leasePath(occKey))
		if err != nil {
			if errors.Is(err, peertransport.ErrLeaseHeld) {
				continue
			}
			return false
		}
		occListener, err := occLease.Listen(s.registry.endpointPath(occKey))
		if err != nil {
			_ = occLease.Close()
			continue
		}
		s.occKey = occKey
		s.occLease = occLease
		s.occListener = occListener
		return true
	}
	return false
}

func (s *Service) abortStartup() {
	s.closed.Store(true)
	close(s.closing)
	if s.occListener != nil {
		_ = s.occListener.Close()
	}
	<-s.occAcceptDone
	<-s.syncDone
	if s.occLease != nil {
		_ = s.occLease.Close()
		_ = os.Remove(s.registry.leasePath(s.occKey))
		s.occLease = nil
		s.occListener = nil
	}
}

// standbyLoop waits for an earlier occupant of the same session to leave,
// then promotes this instance to hold the session lease and listener so the
// session stays continuously live until all occupants leave.
func (s *Service) standbyLoop(cfg Config) {
	defer close(s.acceptDone)
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-s.closing:
			return
		case <-ticker.C:
			if s.tryPromote(cfg) {
				s.acceptLoopBody()
				return
			}
		}
	}
}

func (s *Service) tryPromote(cfg Config) bool {
	if s.closed.Load() {
		return false
	}
	lease, err := peertransport.AcquireLease(s.registry.leasePath(cfg.SessionID))
	if err != nil {
		return false
	}
	endpoint := s.registry.endpointPath(cfg.SessionID)
	listener, err := lease.Listen(endpoint)
	if err != nil {
		_ = lease.Close()
		return false
	}
	s.mu.Lock()
	if s.closed.Load() {
		s.mu.Unlock()
		_ = listener.Close()
		_ = lease.Close()
		return false
	}
	s.lease = lease
	s.listener = listener
	s.descriptor.PID = int32(os.Getpid())
	s.descriptor.Surface = cfg.Surface
	s.descriptor.Busy = s.busy
	desc := s.descriptor
	s.mu.Unlock()
	if err := s.registry.Publish(desc); err != nil {
		s.mu.Lock()
		s.lease = nil
		s.listener = nil
		s.mu.Unlock()
		_ = listener.Close()
		_ = lease.Close()
		return false
	}
	return true
}

func (s *Service) capabilities(cfg Config) []Capability {
	// Every advertised capability is one this transport actually honours.
	// notify_when_idle is real here: a `send` subscription is answered with
	// exactly one notice on the connection the request arrived on.
	caps := []Capability{CapabilitySend, CapabilityAsk, CapabilityNotifyOnIdle}
	if cfg.Delegate != nil && s.policy.Delegate {
		caps = append(caps, CapabilityDelegate)
	}
	return caps
}

// resolveName keeps a human alias unique among live peers by suffixing `-2`,
// `-3`, ... and never exceeds the protocol's 64-byte display limit.
func (s *Service) resolveName(cfg Config) string {
	name := cfg.Name
	if name == "" {
		name = cfg.Surface.String() + "-" + cfg.SessionID
	}
	name = clipAlias(strings.ToValidUTF8(name, "\uFFFD"), 64)
	ctx, cancel := context.WithTimeout(context.Background(), 750*time.Millisecond)
	defer cancel()
	peers, _ := s.registry.List(ctx, cfg.SessionID)
	taken := map[string]bool{}
	for _, p := range peers {
		taken[p.Name] = true
	}
	if !taken[name] {
		return name
	}
	for i := 2; ; i++ {
		suffix := fmt.Sprintf("-%d", i)
		candidate := clipAlias(name, 64-len(suffix)) + suffix
		if !taken[candidate] {
			return candidate
		}
	}
}

// clipAlias trims a valid UTF-8 name at a code point boundary within limit.
func clipAlias(name string, limit int) string {
	if len(name) <= limit {
		return name
	}
	for !utf8.RuneStart(name[limit]) {
		limit--
	}
	return name[:limit]
}

// String is the wire spelling of a surface.
func (s Surface) String() string { return string(s) }

// SessionID is this service's session identity.
func (s *Service) SessionID() string { return s.descriptor.SessionID }

// Descriptor is a copy of the published metadata.
func (s *Service) Descriptor() Descriptor {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.descriptor
}

// SetBusy republishes presence and resolves idle subscriptions. The host calls
// it at turn boundaries, so both discovery and a waiting subscriber see this
// session's own activity report instead of another process guessing.
func (s *Service) SetBusy(busy bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed.Load() || s.descriptor.Busy == busy {
		return nil
	}
	s.descriptor.Busy = busy
	s.busy = busy
	// Every transition wakes the waiters so they re-observe the session; only
	// a transition to idle can actually resolve a notice.
	close(s.idleWake)
	s.idleWake = make(chan struct{})
	if s.lease == nil {
		return nil
	}
	return s.registry.Publish(s.descriptor)
}

// BroadcastSessionEvent queues a real-time session event frame for delivery in
// FIFO order to all other local Cetas instances currently occupying the same
// session.
func (s *Service) BroadcastSessionEvent(eventJSON []byte) {
	if s == nil || s.closed.Load() || len(eventJSON) == 0 {
		return
	}
	copied := append([]byte(nil), eventJSON...)
	select {
	case s.syncOut <- copied:
	case <-s.closing:
	default:
	}
}

func (s *Service) syncLoop() {
	defer close(s.syncDone)
	for {
		select {
		case <-s.closing:
			return
		case eventJSON := <-s.syncOut:
			s.deliverSyncEvent(eventJSON)
		}
	}
}

func (s *Service) deliverSyncEvent(eventJSON []byte) {
	if s.closed.Load() || len(eventJSON) == 0 {
		return
	}
	frame, err := json.Marshal(struct {
		Type         string          `json:"type"`
		Protocol     string          `json:"protocol"`
		SessionID    string          `json:"session_id"`
		FromPID      int32           `json:"from_pid"`
		FromOccupant string          `json:"from_occupant,omitempty"`
		FromSurface  Surface         `json:"from_surface"`
		Event        json.RawMessage `json:"event"`
	}{
		Type:         "peer.sync",
		Protocol:     Protocol,
		SessionID:    s.descriptor.SessionID,
		FromPID:      s.descriptor.PID,
		FromOccupant: s.occKey,
		FromSurface:  s.descriptor.Surface,
		Event:        json.RawMessage(eventJSON),
	})
	if err != nil || len(frame) > MaxFrameBytes {
		return
	}
	entries, err := os.ReadDir(s.registry.Dir)
	if err != nil {
		return
	}
	prefix := s.descriptor.SessionID + ".p"
	selfLock := s.occKey + ".lock"
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasPrefix(name, prefix) || !strings.HasSuffix(name, ".lock") || name == selfLock {
			continue
		}
		occKey := strings.TrimSuffix(name, ".lock")
		if !validRegistrySession(occKey) {
			continue
		}
		dialCtx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
		conn, err := s.registry.dial(dialCtx, occKey, s.registry.endpointFor(occKey))
		cancel()
		if err != nil {
			continue
		}
		_ = conn.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
		_ = peertransport.WriteFrame(conn, frame)
		_ = conn.Close()
	}
}

func (s *Service) decodeSyncFrame(line []byte) ([]byte, bool) {
	if !bytes.Contains(line, []byte(`"peer.sync"`)) {
		return nil, false
	}
	var env struct {
		Type         string          `json:"type"`
		Protocol     string          `json:"protocol"`
		SessionID    string          `json:"session_id"`
		FromPID      int32           `json:"from_pid"`
		FromOccupant string          `json:"from_occupant"`
		Event        json.RawMessage `json:"event"`
	}
	if err := json.Unmarshal(line, &env); err != nil || env.Type != "peer.sync" {
		return nil, false
	}
	sameOccupant := (env.FromOccupant != "" && env.FromOccupant == s.occKey) ||
		(env.FromOccupant == "" && env.FromPID == s.descriptor.PID)
	if env.Protocol != Protocol || env.SessionID != s.descriptor.SessionID || sameOccupant || len(env.Event) == 0 {
		return nil, true
	}
	return env.Event, true
}

// Close stops admission, removes only this session's registry entries when
// this occupant holds the active lease, and releases the lease.
func (s *Service) Close() error {
	var err error
	s.closeOnce.Do(func() {
		s.closed.Store(true)
		s.mu.Lock()
		listener := s.listener
		occListener := s.occListener
		close(s.closing)
		s.mu.Unlock()
		if listener != nil {
			_ = listener.Close()
		}
		if occListener != nil {
			_ = occListener.Close()
		}
		<-s.acceptDone
		<-s.occAcceptDone
		<-s.syncDone
		s.mu.Lock()
		for id, ch := range s.pending {
			delete(s.pending, id)
			close(ch)
		}
		// Parked mail dies with the endpoint: it belongs to this session's
		// identity, and a switched or closed session must not inherit it.
		s.held = nil
		lease := s.lease
		s.lease = nil
		s.listener = nil
		occLease := s.occLease
		occKey := s.occKey
		s.occLease = nil
		s.occListener = nil
		s.mu.Unlock()
		if occLease != nil {
			_ = occLease.Close()
			_ = os.Remove(s.registry.leasePath(occKey))
		}
		if lease != nil {
			if removeErr := s.registry.Remove(s.descriptor.SessionID); removeErr != nil {
				err = removeErr
			}
			if leaseErr := lease.Close(); leaseErr != nil && err == nil {
				err = leaseErr
			}
		}
	})
	return err
}

func (s *Service) acceptLoop() {
	defer close(s.acceptDone)
	s.acceptLoopBody()
}

func (s *Service) acceptLoopBody() {
	for {
		s.mu.Lock()
		listener := s.listener
		s.mu.Unlock()
		if listener == nil {
			return
		}
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go s.handleConn(conn)
	}
}

func (s *Service) occAcceptLoop() {
	defer close(s.occAcceptDone)
	for {
		s.mu.Lock()
		listener := s.occListener
		s.mu.Unlock()
		if listener == nil {
			return
		}
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go s.handleConn(conn)
	}
}

// handleConn serves exactly one request frame per authenticated connection.
// One-shot connections keep correlation simple: a reply can only travel back
// on the connection the request arrived on.
func (s *Service) handleConn(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	reader := bufio.NewReader(conn)
	line, err := peertransport.ReadFrame(reader)
	if err != nil {
		return
	}
	if syncEvent, isSync := s.decodeSyncFrame(line); isSync {
		if len(syncEvent) > 0 && s.onSessionEvent != nil {
			s.onSessionEvent(syncEvent)
		}
		return
	}
	msg, err := DecodeMessage(line)
	if err != nil {
		s.writeAck(conn, Ack{MessageID: "unknown", Status: AckRefused, Detail: err.Error()})
		return
	}
	envelope := Envelope(msg, msg.FromName)
	// ask/delegate reserve their correlation slot before the ack so a second
	// frame that reuses the correlation cannot overwrite it (see admit).
	var pending chan Reply
	if msg.Kind != KindSend {
		pending = make(chan Reply, 1)
	}
	ack, action := s.admit(msg, pending)
	if msg.Kind == KindSend && action == deliverNow {
		// One-way mail is acknowledged only after the host actually admitted
		// it: `accepted` never precedes delivery, and a host that cannot take
		// the message answers backpressure instead.
		if s.deliver == nil || !s.deliver(context.Background(), msg, envelope) {
			ack = s.withdraw(msg)
			action = stop
		}
	}
	s.writeAck(conn, ack)
	if action != deliverNow {
		return
	}
	if msg.Kind == KindSend {
		s.releaseInbox()
		// A subscription is answered on this connection only: the notice is
		// written here, never dialed back to an address the frame supplied.
		if msg.NotifyWhenIdle {
			s.serveIdleNotice(conn, msg)
		}
		return
	}
	// ask/delegate stay on the verified connection until the target answers.
	timeout := 600 * time.Second
	if msg.TimeoutMS != nil {
		timeout = time.Duration(*msg.TimeoutMS) * time.Millisecond
	}
	if msg.Kind == KindDelegate {
		s.handleDelegate(conn, msg, timeout)
		return
	}
	s.handleAsk(conn, msg, envelope, timeout, pending)
}

type admission int

const (
	deliverNow admission = iota
	stop
)

func (s *Service) admit(msg Message, pending chan Reply) (Ack, admission) {
	if msg.FromSession == s.descriptor.SessionID {
		return Ack{MessageID: msg.MessageID, Status: AckRefused, Detail: "self-delivery"}, stop
	}
	if s.policy.Inbound == InboundRefuse {
		return Ack{MessageID: msg.MessageID, Status: AckRefused, Detail: "cross-session inbound is refused"}, stop
	}
	if msg.Kind == KindDelegate && (s.delegate == nil || !s.policy.Delegate) {
		return Ack{MessageID: msg.MessageID, Status: AckRefused, Detail: "delegation is not enabled"}, stop
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	if seenAt, ok := s.seen[msg.MessageID]; ok && now.Sub(seenAt) < 10*time.Minute {
		return Ack{MessageID: msg.MessageID, Status: AckDuplicate, Detail: "message already accepted"}, stop
	}
	window := s.senderLog[msg.FromSession]
	kept := window[:0]
	for _, at := range window {
		if now.Sub(at) < s.policy.SenderWindow {
			kept = append(kept, at)
		}
	}
	if int32(len(kept)) >= s.policy.SenderBurst {
		s.senderLog[msg.FromSession] = kept
		return Ack{MessageID: msg.MessageID, Status: AckBackpressure, Detail: "sender rate window is full"}, stop
	}
	// Held mail is parked for an explicit local release, never dropped and
	// never delivered on its own. The queue is bounded like the inbox, and a
	// full queue is backpressure so the sender may retry later.
	if reason, hold := s.holdReason(msg); hold {
		if int32(len(s.held)) >= s.policy.MaxHeld {
			s.senderLog[msg.FromSession] = kept
			return Ack{MessageID: msg.MessageID, Status: AckBackpressure, Detail: "hold queue is full"}, stop
		}
		s.rememberLocked(msg, kept, now)
		s.insertHeldLocked(HeldMessage{Message: msg, Reason: reason, ReceivedAt: now})
		return Ack{MessageID: msg.MessageID, Status: AckHeld, Detail: reason}, stop
	}
	if s.inboxDepth >= s.policy.MaxInbox {
		s.senderLog[msg.FromSession] = kept
		return Ack{MessageID: msg.MessageID, Status: AckBackpressure, Detail: "inbox is full"}, stop
	}
	// A subscription keeps one connection open until this session goes idle,
	// so it is budgeted like the inbox: a peer cannot park an unbounded set of
	// waiters on one target.
	if msg.NotifyWhenIdle {
		if s.idleNotices >= s.policy.MaxIdleNotices {
			s.senderLog[msg.FromSession] = kept
			return Ack{MessageID: msg.MessageID, Status: AckBackpressure, Detail: "idle subscription budget is full"}, stop
		}
		s.idleNotices++
	}
	// Collision protection: one correlation id resolves exactly one pending
	// request. A second frame that reuses it is refused instead of stealing
	// the reply slot of the request the model is already answering.
	if pending != nil {
		if _, taken := s.pending[msg.CorrelationID]; taken {
			s.senderLog[msg.FromSession] = kept
			return Ack{MessageID: msg.MessageID, Status: AckRefused, Detail: "correlation id is already pending"}, stop
		}
	}
	s.rememberLocked(msg, kept, now)
	s.inboxDepth++
	if pending != nil {
		s.pending[msg.CorrelationID] = pending
	}
	return Ack{MessageID: msg.MessageID, Status: AckAccepted}, deliverNow
}

// rememberLocked records one admitted attempt so a retry is recognized as a
// duplicate and the sender's rate window keeps every attempt. The caller holds
// the lock; withheld mail is remembered too, so a sender cannot refill the
// review queue by resending the same frame.
func (s *Service) rememberLocked(msg Message, kept []time.Time, now time.Time) {
	if len(s.seen) > 512 {
		for id, at := range s.seen {
			if now.Sub(at) > 10*time.Minute {
				delete(s.seen, id)
			}
		}
	}
	s.seen[msg.MessageID] = now
	s.senderLog[msg.FromSession] = append(kept, now)
}

// withdraw undoes an admission whose delivery the host refused. The frame is
// acknowledged as backpressure and is no longer remembered as accepted, so an
// `accepted` ack never precedes real admission and the sender may retry the
// same message id. The attempt stays in the sender's rate window.
func (s *Service) withdraw(msg Message) Ack {
	s.mu.Lock()
	if s.inboxDepth > 0 {
		s.inboxDepth--
	}
	if msg.NotifyWhenIdle {
		s.releaseIdleLocked()
	}
	delete(s.seen, msg.MessageID)
	s.mu.Unlock()
	return Ack{MessageID: msg.MessageID, Status: AckBackpressure, Detail: "target session could not admit the message"}
}

func (s *Service) releaseInbox() {
	s.mu.Lock()
	if s.inboxDepth > 0 {
		s.inboxDepth--
	}
	s.mu.Unlock()
}

func (s *Service) releaseIdleLocked() {
	if s.idleNotices > 0 {
		s.idleNotices--
	}
}

// serveIdleNotice answers one accepted `send` subscription on the connection
// the request arrived on. Exactly one notice is written, never more: the
// subscription is one-shot, it is bounded by the deadline the sender stated,
// and it ends when the subscriber disconnects or this endpoint closes.
//
// Nothing here dials `reply_endpoint`. The notice can only travel back over an
// already authenticated connection, so a frame cannot redirect the answer to
// an address the receiver never verified.
func (s *Service) serveIdleNotice(conn net.Conn, msg Message) {
	defer func() {
		s.mu.Lock()
		s.releaseIdleLocked()
		s.mu.Unlock()
	}()
	// The frame was validated with a deadline, so this bound always exists.
	deadline := time.Now().Add(600 * time.Second)
	if msg.TimeoutMS != nil {
		deadline = time.Now().Add(time.Duration(*msg.TimeoutMS) * time.Millisecond)
	}
	// The request frame is complete, so the frame-read bound is replaced by the
	// subscription's own deadline before the watcher below reads anything.
	// A subscriber that disconnects or keeps writing ends its subscription
	// instead of holding a waiter for the whole deadline.
	_ = conn.SetReadDeadline(deadline)
	subscriberGone := make(chan struct{})
	go func() {
		defer close(subscriberGone)
		var scratch [256]byte
		for {
			if _, err := conn.Read(scratch[:]); err != nil {
				return
			}
		}
	}()
	if !s.awaitIdle(subscriberGone, deadline) {
		return
	}
	notice := IdleNotice{
		MessageID:     msg.MessageID,
		CorrelationID: msg.CorrelationID,
		FromSession:   s.descriptor.SessionID,
		IdleAtMS:      time.Now().UnixMilli(),
	}
	s.writeIdleNotice(conn, notice)
}

// awaitIdle reports whether this session was observed idle at or after the
// subscription, bounded by `deadline`.
//
// A subscription admitted between turns must not read the instant before the
// mail's own turn starts as idleness, so the first observation waits out
// Policy.IdleSettle. After that the waiter resolves when the host reports an
// idle boundary, and gives up at the deadline.
func (s *Service) awaitIdle(subscriberGone <-chan struct{}, deadline time.Time) bool {
	settle := time.NewTimer(s.policy.IdleSettle)
	defer settle.Stop()
	select {
	case <-settle.C:
	case <-subscriberGone:
		return false
	case <-s.closing:
		return false
	}
	for {
		s.mu.Lock()
		idle := !s.busy
		wake := s.idleWake
		s.mu.Unlock()
		if idle {
			return true
		}
		wait := time.Until(deadline)
		if wait <= 0 {
			return false
		}
		timer := time.NewTimer(wait)
		select {
		case <-wake:
			timer.Stop()
		case <-timer.C:
			return false
		case <-subscriberGone:
			timer.Stop()
			return false
		case <-s.closing:
			timer.Stop()
			return false
		}
	}
}

func (s *Service) writeIdleNotice(conn net.Conn, notice IdleNotice) {
	line, err := notice.Encode()
	if err != nil {
		return
	}
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_ = peertransport.WriteFrame(conn, line)
}

func (s *Service) handleAsk(conn net.Conn, msg Message, envelope string, timeout time.Duration, ch chan Reply) {
	defer func() {
		s.mu.Lock()
		// Only this request's reservation is removed: a later request that
		// reused the correlation after a reply was delivered keeps its slot.
		if s.pending[msg.CorrelationID] == ch {
			delete(s.pending, msg.CorrelationID)
		}
		s.mu.Unlock()
		s.releaseInbox()
	}()
	if s.deliver == nil || !s.deliver(context.Background(), msg, envelope) {
		s.writeReply(conn, Reply{
			CorrelationID: msg.CorrelationID, FromSession: s.descriptor.SessionID,
			OK: false, Code: "backpressure", Text: "target session could not admit the request",
			HopCount: msg.HopCount,
		})
		return
	}
	select {
	case reply, ok := <-ch:
		if ok {
			s.writeReply(conn, reply)
		}
	case <-time.After(timeout):
		s.writeReply(conn, Reply{
			CorrelationID: msg.CorrelationID, FromSession: s.descriptor.SessionID,
			OK: false, Code: "timeout", Text: "the target did not answer before the deadline",
			HopCount: msg.HopCount,
		})
	}
}

func (s *Service) handleDelegate(conn net.Conn, msg Message, timeout time.Duration) {
	defer s.releaseInbox()
	budget := DefaultDelegateBudget()
	if timeout < budget.Timeout {
		budget.Timeout = timeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), budget.Timeout)
	defer cancel()
	text, err := s.delegate(ctx, msg, budget)
	reply := Reply{
		CorrelationID: msg.CorrelationID, FromSession: s.descriptor.SessionID,
		OK: err == nil, HopCount: msg.HopCount,
	}
	if err != nil {
		reply.Code = "error"
		reply.Text = "delegated task failed: " + err.Error()
	} else {
		reply.Code = "ok"
		reply.Text = truncate(text, budget.MaxOutputChars)
	}
	s.writeReply(conn, reply)
}

// Reply resolves an unanswered inbound ask. It is the only path a model reply
// takes back to a remote sender, and it is bound to a correlation id this
// service issued for an accepted frame.
func (s *Service) Reply(correlationID, text string, ok bool, code string) error {
	s.mu.Lock()
	ch, found := s.pending[correlationID]
	if found {
		delete(s.pending, correlationID)
	}
	s.mu.Unlock()
	if !found {
		return fmt.Errorf("%w: no pending inbound correlation %q", ErrRefused, correlationID)
	}
	if code == "" {
		if ok {
			code = "ok"
		} else {
			code = "error"
		}
	}
	ch <- Reply{
		CorrelationID: correlationID, FromSession: s.descriptor.SessionID,
		OK: ok, Code: code, Text: text, HopCount: 1,
	}
	close(ch)
	return nil
}

func (s *Service) writeAck(conn net.Conn, ack Ack) {
	line, err := ack.Encode()
	if err != nil {
		return
	}
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_ = peertransport.WriteFrame(conn, line)
}

func (s *Service) writeReply(conn net.Conn, reply Reply) {
	line, err := reply.Encode()
	if err != nil {
		return
	}
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_ = peertransport.WriteFrame(conn, line)
}

// List discovers reachable peers, excluding this session.
func (s *Service) List(ctx context.Context) ([]Descriptor, error) {
	return s.registry.List(ctx, s.descriptor.SessionID)
}

// Inspect reads one peer's public metadata.
func (s *Service) Inspect(ctx context.Context, sessionID string) (Descriptor, error) {
	return s.registry.Inspect(ctx, sessionID, s.descriptor.SessionID)
}

// Send delivers one-way text and returns the transport acknowledgement.
func (s *Service) Send(ctx context.Context, target Descriptor, messageID, text string) (Ack, error) {
	msg := s.outbound(target, KindSend, messageID, "", text, nil)
	return s.request(ctx, target, msg, 30*time.Second)
}

// IdleSubscription is the outcome of one one-shot idle subscription: the
// transport acknowledgement, and the correlated notice when it arrived inside
// the deadline. A subscription that was accepted but never resolved is a
// truthful `Notified == false`, not an error: the target owed exactly one
// notice within the deadline and the deadline passed first.
type IdleSubscription struct {
	Ack      Ack
	Notice   IdleNotice
	Notified bool
}

// Subscribe delivers one-way text and asks for exactly one idle notice.
//
// The notice is read back on the connection this request opened, so no frame
// field decides where the answer goes. The target must advertise
// `notify_when_idle`; a target that does not is told nothing about a
// subscription and this method refuses instead of pretending one exists.
func (s *Service) Subscribe(
	ctx context.Context,
	target Descriptor,
	messageID, correlationID, text string,
	timeout time.Duration,
) (IdleSubscription, error) {
	advertised := false
	for _, c := range target.Capabilities {
		if c == CapabilityNotifyOnIdle {
			advertised = true
		}
	}
	if !advertised {
		return IdleSubscription{}, fmt.Errorf("%w: target does not advertise %s", ErrRefused, CapabilityNotifyOnIdle)
	}
	if !isToken(correlationID) {
		return IdleSubscription{}, fmt.Errorf("%w: a subscription needs a correlation_id", ErrInvalidField)
	}
	ms, err := subscriptionDeadlineMS(timeout)
	if err != nil {
		return IdleSubscription{}, err
	}
	msg := s.outbound(target, KindSend, messageID, correlationID, text, &ms)
	msg.NotifyWhenIdle = true
	ack, _, notice, err := s.exchangeFrame(ctx, target, msg, timeout)
	if err != nil {
		return IdleSubscription{}, err
	}
	outcome := IdleSubscription{Ack: ack}
	if notice != nil {
		outcome.Notice = *notice
		outcome.Notified = true
	}
	return outcome, nil
}

// subscriptionDeadlineMS converts a caller deadline into the wire bound, and
// refuses one the protocol cannot express.
func subscriptionDeadlineMS(timeout time.Duration) (int32, error) {
	ms := timeout / time.Millisecond
	if ms <= 0 || ms > 600000 {
		return 0, fmt.Errorf("%w: subscription deadline must be 1-600000 ms", ErrInvalidField)
	}
	return int32(ms), nil
}

// Ask delivers a correlated question and waits for the target's reply.
func (s *Service) Ask(ctx context.Context, target Descriptor, correlationID, text string, timeout time.Duration) (Reply, error) {
	ms := int32(timeout / time.Millisecond)
	msg := s.outbound(target, KindAsk, newMessageID(), correlationID, text, &ms)
	ack, reply, err := s.exchange(ctx, target, msg, timeout)
	if err != nil {
		return Reply{}, err
	}
	if ack.Status != AckAccepted {
		return Reply{}, ackError(ack)
	}
	if !reply.OK && reply.Code == "timeout" {
		return Reply{}, ErrTimeout
	}
	return reply, nil
}

// Delegate asks the target to run a bounded task under its own permissions.
func (s *Service) Delegate(ctx context.Context, target Descriptor, correlationID, task string, timeout time.Duration) (Reply, error) {
	for _, c := range target.Capabilities {
		if c == CapabilityDelegate {
			ms := int32(timeout / time.Millisecond)
			msg := s.outbound(target, KindDelegate, newMessageID(), correlationID, task, &ms)
			ack, reply, err := s.exchange(ctx, target, msg, timeout)
			if err != nil {
				return Reply{}, err
			}
			if ack.Status != AckAccepted {
				return Reply{}, ackError(ack)
			}
			if !reply.OK && reply.Code == "timeout" {
				return Reply{}, ErrTimeout
			}
			return reply, nil
		}
	}
	return Reply{}, fmt.Errorf("%w: target does not advertise %s", ErrRefused, CapabilityDelegate)
}

func (s *Service) outbound(target Descriptor, kind MessageKind, messageID, correlationID, text string, timeoutMS *int32) Message {
	_ = target
	msg := Message{
		Type:          "peer.message",
		Protocol:      Protocol,
		MessageID:     messageID,
		CorrelationID: correlationID,
		Kind:          kind,
		FromSession:   s.descriptor.SessionID,
		FromName:      s.descriptor.Name,
		FromSurface:   s.descriptor.Surface,
		FromCwd:       s.descriptor.Cwd,
		// Advisory only: the receiver answers on the authenticated connection
		// and never dials an address named by a frame.
		ReplyEndpoint: s.descriptor.Endpoint,
		HopCount:      1,
		Text:          text,
		TimeoutMS:     timeoutMS,
	}
	return msg
}

// ackError turns a non-accepted transport acknowledgement into a terminal
// error. A held frame is dropped by this host and never released later, so it
// fails immediately instead of waiting out the caller's deadline.
func ackError(ack Ack) error {
	if ack.Status == AckHeld {
		return fmt.Errorf("%w: %s", ErrHeld, ack.Detail)
	}
	return fmt.Errorf("%w: %s", ErrRefused, ack.Detail)
}

func (s *Service) request(ctx context.Context, target Descriptor, msg Message, timeout time.Duration) (Ack, error) {
	ack, _, err := s.exchange(ctx, target, msg, timeout)
	return ack, err
}

// exchange dials the target's verified endpoint spelling, sends one frame, and
// reads the acknowledgement (and, for ask/delegate, the correlated reply).
func (s *Service) exchange(ctx context.Context, target Descriptor, msg Message, timeout time.Duration) (Ack, Reply, error) {
	ack, reply, _, err := s.exchangeFrame(ctx, target, msg, timeout)
	return ack, reply, err
}

// idleNoticeGrace is the slack a subscriber allows past its own deadline for
// the notice to arrive. The target starts its bound when the ack is written,
// so the two deadlines differ by one round trip.
const idleNoticeGrace = 2 * time.Second

// exchangeFrame is the shared request path. It additionally returns the idle
// notice a subscription frame resolves with, which is only ever read on the
// connection this call opened.
func (s *Service) exchangeFrame(ctx context.Context, target Descriptor, msg Message, timeout time.Duration) (Ack, Reply, *IdleNotice, error) {
	if msg.FromSession == target.SessionID {
		return Ack{}, Reply{}, nil, ErrSelfDelivery
	}
	line, err := msg.Encode()
	if err != nil {
		return Ack{}, Reply{}, nil, err
	}
	deadline := time.Now().Add(timeout)
	if msg.NotifyWhenIdle {
		deadline = deadline.Add(idleNoticeGrace)
	}
	dialCtx, cancel := context.WithDeadline(ctx, deadline)
	defer cancel()
	conn, err := s.registry.dial(dialCtx, target.SessionID, target.Endpoint)
	if err != nil {
		return Ack{}, Reply{}, nil, err
	}
	defer conn.Close()
	// Cancellation without a deadline must also unblock frame I/O.
	stop := context.AfterFunc(dialCtx, func() { _ = conn.Close() })
	defer stop()
	if deadline, ok := dialCtx.Deadline(); ok {
		if err := conn.SetDeadline(deadline); err != nil {
			return Ack{}, Reply{}, nil, err
		}
	}
	if err := peertransport.WriteFrame(conn, line); err != nil {
		return Ack{}, Reply{}, nil, err
	}
	reader := bufio.NewReader(conn)
	ackLine, err := peertransport.ReadFrame(reader)
	if err != nil {
		return Ack{}, Reply{}, nil, err
	}
	ack, err := DecodeAck(ackLine)
	if err != nil {
		return Ack{}, Reply{}, nil, err
	}
	if ack.MessageID != msg.MessageID {
		return Ack{}, Reply{}, nil, fmt.Errorf("%w: acknowledgement does not match the request", ErrInvalidField)
	}
	if msg.Kind == KindSend {
		if !msg.NotifyWhenIdle || ack.Status != AckAccepted {
			return ack, Reply{}, nil, nil
		}
		// One notice, or none before the deadline. The target closes the
		// connection when it has nothing more to say, which is not an error.
		noticeLine, err := peertransport.ReadFrame(reader)
		if err != nil {
			return ack, Reply{}, nil, nil
		}
		notice, err := DecodeIdleNotice(noticeLine)
		if err != nil {
			return ack, Reply{}, nil, err
		}
		if !notice.answers(msg, target.SessionID) {
			return ack, Reply{}, nil, fmt.Errorf("%w: idle notice does not answer this subscription", ErrInvalidField)
		}
		return ack, Reply{}, &notice, nil
	}
	if ack.Status != AckAccepted {
		// A held or refused frame is never delivered, so no reply will follow
		// and the caller must not wait for one.
		return ack, Reply{}, nil, nil
	}
	replyLine, err := peertransport.ReadFrame(reader)
	if err != nil {
		var netErr net.Error
		if errors.Is(dialCtx.Err(), context.DeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) {
			return ack, Reply{}, nil, ErrTimeout
		}
		return ack, Reply{}, nil, err
	}
	reply, err := DecodeReply(replyLine)
	if err != nil {
		return ack, Reply{}, nil, err
	}
	if reply.CorrelationID != msg.CorrelationID {
		return ack, Reply{}, nil, fmt.Errorf("%w: reply correlation does not match", ErrInvalidField)
	}
	return ack, reply, nil, nil
}

func truncate(text string, limit int32) string {
	if limit <= 0 || int32(len(text)) <= limit {
		return text
	}
	return text[:limit] + "\n…(truncated)"
}

var messageSeq atomic.Uint64

func newMessageID() string {
	return fmt.Sprintf("msg_%d_%d", time.Now().UnixNano(), messageSeq.Add(1))
}
