package peer

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/colmugx/cetas/cetas-go/internal/peertransport"
)

type recorder struct {
	mu       sync.Mutex
	messages []Message
	envelope []string
	// release, when set, answers each accepted ask on the target side.
	release func(Message)
}

func (r *recorder) deliver(ctx context.Context, msg Message, envelope string) bool {
	r.mu.Lock()
	r.messages = append(r.messages, msg)
	r.envelope = append(r.envelope, envelope)
	release := r.release
	r.mu.Unlock()
	if release != nil {
		release(msg)
	}
	return true
}

func (r *recorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.messages)
}

// shortDir keeps Unix socket paths inside the platform's sun_path limit; the
// transport reports an explicit error when a real CETAS_HOME is too long.
func shortDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "cp")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func startTarget(t *testing.T, dir, session string, mutate func(*Config)) (*Service, *recorder) {
	t.Helper()
	rec := &recorder{}
	cfg := Config{
		Dir:            dir,
		SessionID:      session,
		Surface:        SurfaceGo,
		Cwd:            "/workspace/target",
		Model:          "test/model",
		PermissionMode: "workspace_write",
		Deliver:        rec.deliver,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	service, err := Start(cfg)
	if err != nil {
		t.Fatalf("start target: %v", err)
	}
	t.Cleanup(func() { _ = service.Close() })
	return service, rec
}

func startSender(t *testing.T, dir, session string) *Service {
	t.Helper()
	service, err := Start(Config{
		Dir:            dir,
		SessionID:      session,
		Surface:        SurfaceJS,
		Cwd:            "/workspace/sender",
		Model:          "test/model",
		PermissionMode: "workspace_write",
		Deliver:        func(context.Context, Message, string) bool { return true },
	})
	if err != nil {
		t.Fatalf("start sender: %v", err)
	}
	t.Cleanup(func() { _ = service.Close() })
	return service
}

func TestDiscoveryListsLivePeersAndHidesSelf(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := startTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")

	peers, err := sender.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(peers) != 1 || peers[0].SessionID != target.SessionID() {
		t.Fatalf("unexpected peers: %+v", peers)
	}
	for _, p := range peers {
		if p.SessionID == sender.SessionID() {
			t.Fatal("discovery returned the caller")
		}
		if p.Endpoint != sender.registry.endpointFor("cetas-1-0") {
			t.Fatalf("endpoint is not the registry endpoint: %s", p.Endpoint)
		}
	}
	inspected, err := sender.Inspect(context.Background(), target.SessionID())
	if err != nil || inspected.Name != target.Descriptor().Name {
		t.Fatalf("inspect: %+v, %v", inspected, err)
	}
	if _, err := sender.Inspect(context.Background(), sender.SessionID()); !errors.Is(err, ErrNotFound) {
		t.Fatalf("inspect of self: %v", err)
	}
}

func TestDiscoveryAndOutboundRequireLeaseAndCanonicalEndpoint(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	ctx := context.Background()
	desc := target.Descriptor()

	wrong := desc
	wrong.Endpoint = sender.Descriptor().Endpoint
	if _, err := sender.Send(ctx, wrong, "msg_wrong_endpoint", "test"); !errors.Is(err, ErrInvalidField) {
		t.Fatalf("outbound accepted a noncanonical endpoint: %v", err)
	}
	line, err := wrong.Encode()
	if err != nil {
		t.Fatal(err)
	}
	path := sender.registry.descriptorPath(target.SessionID())
	if err := os.WriteFile(path, line, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := sender.Inspect(ctx, target.SessionID()); !errors.Is(err, ErrInvalidField) {
		t.Fatalf("inspect accepted a noncanonical endpoint: %v", err)
	}
	if err := target.registry.Publish(desc); err != nil {
		t.Fatal(err)
	}

	// Keep the authenticated listener and a valid descriptor running, but
	// drop the OS claim. Neither discovery nor an already-cached descriptor
	// should allow traffic in this state, even though the PID is live.
	if err := target.lease.Close(); err != nil {
		t.Fatal(err)
	}
	if peers, err := sender.List(ctx); err != nil || len(peers) != 0 {
		t.Fatalf("discovery included an unlocked endpoint: %+v, %v", peers, err)
	}
	if _, err := sender.Inspect(ctx, target.SessionID()); !errors.Is(err, ErrNotFound) {
		t.Fatalf("inspect accepted an unlocked endpoint: %v", err)
	}
	if _, err := sender.Send(ctx, desc, "msg_unlocked", "test"); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("outbound accepted an unlocked endpoint: %v", err)
	}
	if rec.count() != 0 {
		t.Fatal("outbound delivered to an unlocked endpoint")
	}

	lease, err := peertransport.AcquireLease(sender.registry.leasePath(target.SessionID()))
	if err != nil {
		t.Fatal(err)
	}
	defer lease.Close()
	if err := target.listener.Close(); err != nil {
		t.Fatal(err)
	}
	// An active lease without an endpoint must also fail closed.
	if _, err := sender.Inspect(ctx, target.SessionID()); !errors.Is(err, ErrNotFound) {
		t.Fatalf("inspect accepted a lease without a listener: %v", err)
	}
	if _, err := sender.Send(ctx, desc, "msg_no_listener", "test"); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("outbound accepted a lease without a listener: %v", err)
	}
}

func TestDiscoveryRefusesHardLinkedOrMalformedDescriptor(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := startTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	path := sender.registry.descriptorPath(target.SessionID())
	link := filepath.Join(dir, "hard-link")
	if err := os.Link(path, link); err != nil {
		t.Fatal(err)
	}
	if peers, err := sender.List(context.Background()); err != nil || len(peers) != 0 {
		t.Fatalf("hard-linked descriptor became a peer: %+v, %v", peers, err)
	}
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("not JSON"), 0600); err != nil {
		t.Fatal(err)
	}
	if peers, err := sender.List(context.Background()); err != nil || len(peers) != 0 {
		t.Fatalf("malformed descriptor became a peer: %+v, %v", peers, err)
	}
}

func TestAliasCollisionReservesSuffixWithinUTF8ByteLimit(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	base := strings.Repeat("é", 30) + "界xy"
	withName := func(name string) func(*Config) { return func(cfg *Config) { cfg.Name = name } }
	first, _ := startTarget(t, dir, "cetas-1-0", withName(base))
	if got, want := first.Descriptor().Name, strings.Repeat("é", 30)+"界x"; got != want {
		t.Fatalf("first alias = %q, want %q", got, want)
	}
	for i := 2; i <= 9; i++ {
		suffix := fmt.Sprintf("-%d", i)
		target, _ := startTarget(t, dir, "cetas-"+suffix[1:]+"-0", withName(base))
		if got, want := target.Descriptor().Name, strings.Repeat("é", 30)+suffix; got != want {
			t.Fatalf("alias = %q, want %q", got, want)
		}
	}
	tenth, _ := startTarget(t, dir, "cetas-10-0", withName(base))
	if got, want := tenth.Descriptor().Name, strings.Repeat("é", 30)+"-10"; got != want || !utf8.ValidString(got) || len(got) > 64 {
		t.Fatalf("tenth alias = %q, want %q", got, want)
	}
}

func TestSendAskAndDelegate(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Policy.Delegate = true
		cfg.Delegate = func(ctx context.Context, msg Message, budget DelegateBudget) (string, error) {
			return "summary: " + msg.Text, nil
		}
		cfg.Policy.Inbound = InboundAccept
	})
	rec.release = func(msg Message) {
		if msg.Kind != KindAsk {
			return
		}
		_ = target.Reply(msg.CorrelationID, "answer: "+msg.Text, true, "ok")
	}
	sender := startSender(t, dir, "cetas-2-0")
	desc := target.Descriptor()

	ack, err := sender.Send(context.Background(), desc, "msg_1", "hello")
	if err != nil || ack.Status != AckAccepted {
		t.Fatalf("send: %+v, %v", ack, err)
	}
	if _, err := sender.Ask(context.Background(), desc, "corr_1", "question", 5*time.Second); err != nil {
		t.Fatalf("ask: %v", err)
	}
	reply, err := sender.Delegate(context.Background(), desc, "task_1", "write tests", 5*time.Second)
	if err != nil || !reply.OK || reply.Text != "summary: write tests" {
		t.Fatalf("delegate: %+v, %v", reply, err)
	}
	if rec.count() != 2 {
		t.Fatalf("delegate must not enter the main delivery path, got %d deliveries", rec.count())
	}
	if !strings.Contains(rec.envelope[0], "trust=\"false\"") ||
		!strings.Contains(rec.envelope[0], "kind=\"peer-message\"") {
		t.Fatalf("peer envelope is not lower-trust: %s", rec.envelope[0])
	}
}

func TestInboundPolicyRefusesHoldsAndRateLimits(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Policy.Inbound = InboundRefuse
	})
	sender := startSender(t, dir, "cetas-2-0")
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_1", "x"); err != nil || ack.Status != AckRefused {
		t.Fatalf("refuse: %+v, %v", ack, err)
	}
	if rec.count() != 0 {
		t.Fatal("refused message reached the session")
	}
	_ = target.Close()

	holdDir := filepath.Join(shortDir(t), "p")
	held, heldRec := startTarget(t, holdDir, "cetas-4-0", func(cfg *Config) { cfg.Policy.Inbound = InboundHold })
	holder := startSender(t, holdDir, "cetas-5-0")
	if ack, err := holder.Send(context.Background(), held.Descriptor(), "msg_2", "x"); err != nil || ack.Status != AckHeld {
		t.Fatalf("hold: %+v, %v", ack, err)
	}
	if heldRec.count() != 0 {
		t.Fatal("held message reached the session")
	}

	rateDir := filepath.Join(shortDir(t), "p")
	limited, _ := startTarget(t, rateDir, "cetas-6-0", func(cfg *Config) { cfg.Policy.SenderBurst = 2 })
	burst := startSender(t, rateDir, "cetas-7-0")
	for i, id := range []string{"msg_a", "msg_b"} {
		ack, err := burst.Send(context.Background(), limited.Descriptor(), id, "x")
		if err != nil || ack.Status != AckAccepted {
			t.Fatalf("burst %d: %+v, %v", i, ack, err)
		}
	}
	if ack, err := burst.Send(context.Background(), limited.Descriptor(), "msg_c", "x"); err != nil || ack.Status != AckBackpressure {
		t.Fatalf("expected backpressure: %+v, %v", ack, err)
	}
}

func TestSelfDeliveryDuplicateHopAndTimeout(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := startTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")

	self := sender.outbound(sender.Descriptor(), KindSend, "msg_self", "", "x", nil)
	if _, _, err := sender.exchange(context.Background(), sender.Descriptor(), self, time.Second); !errors.Is(err, ErrSelfDelivery) {
		t.Fatalf("self delivery: %v", err)
	}

	dup := sender.outbound(target.Descriptor(), KindSend, "msg_dup", "", "x", nil)
	if ack, _, err := sender.exchange(context.Background(), target.Descriptor(), dup, 2*time.Second); err != nil || ack.Status != AckAccepted {
		t.Fatalf("first duplicate send: %+v, %v", ack, err)
	}
	if ack, _, err := sender.exchange(context.Background(), target.Descriptor(), dup, 2*time.Second); err != nil || ack.Status != AckDuplicate {
		t.Fatalf("second duplicate send: %+v, %v", ack, err)
	}

	hop := sender.outbound(target.Descriptor(), KindSend, "msg_hop", "", "x", nil)
	hop.HopCount = HoldHops + 1
	if ack, _, err := sender.exchange(context.Background(), target.Descriptor(), hop, 2*time.Second); err != nil || ack.Status != AckHeld {
		t.Fatalf("hop hold: %+v, %v", ack, err)
	}

	if _, err := sender.Ask(context.Background(), target.Descriptor(), "corr_timeout", "no answer", 300*time.Millisecond); !errors.Is(err, ErrTimeout) {
		t.Fatalf("ask timeout: %v", err)
	}
}

func TestBoundedFramesAndRegistryOwnership(t *testing.T) {
	msg := Message{
		Type: "peer.message", Protocol: Protocol, MessageID: "msg_big", Kind: KindSend,
		FromSession: "cetas-2-0", FromSurface: SurfaceJS, FromCwd: "/workspace/sender",
		ReplyEndpoint: "uds:/tmp/peer.sock", HopCount: 1, Text: strings.Repeat("x", MaxFrameBytes+1),
	}
	if _, err := msg.Encode(); err == nil {
		t.Fatal("oversized message accepted")
	}

	dir := filepath.Join(shortDir(t), "p")
	target, _ := startTarget(t, dir, "cetas-1-0", nil)
	// A second owner of the same session must fail closed.
	if _, err := Start(Config{
		Dir: dir, SessionID: "cetas-1-0", Surface: SurfaceGo, Cwd: "/workspace/other",
		PermissionMode: "workspace_write",
	}); !errors.Is(err, peertransport.ErrLeaseHeld) {
		t.Fatalf("second owner: %v", err)
	}
	// Closing removes only the owning session's files.
	if err := target.Close(); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"cetas-1-0.json", "cetas-1-0.sock"} {
		if _, err := os.Lstat(filepath.Join(dir, path)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s survived Close: %v", path, err)
		}
	}
}

// One-way mail is acknowledged only after the host admits it: a refused
// delivery must never travel back as `accepted`, and the refusal must not be
// remembered as an accepted duplicate.
func TestSendIsAcknowledgedOnlyAfterHostAdmission(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	rec := &recorder{}
	var (
		mu       sync.Mutex
		refusing = true
	)
	target, _ := startTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Deliver = func(ctx context.Context, msg Message, envelope string) bool {
			mu.Lock()
			refuse := refusing
			mu.Unlock()
			if refuse {
				return false
			}
			return rec.deliver(ctx, msg, envelope)
		}
	})
	sender := startSender(t, dir, "cetas-2-0")

	ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_admit", "hello")
	if err != nil || ack.Status != AckBackpressure {
		t.Fatalf("refused delivery was acknowledged as %+v, %v", ack, err)
	}
	if rec.count() != 0 {
		t.Fatal("a message the host refused reached the session")
	}

	mu.Lock()
	refusing = false
	mu.Unlock()
	ack, err = sender.Send(context.Background(), target.Descriptor(), "msg_admit", "hello")
	if err != nil || ack.Status != AckAccepted {
		t.Fatalf("retry after admission: %+v, %v", ack, err)
	}
	if rec.count() != 1 {
		t.Fatalf("admitted send delivered %d times", rec.count())
	}

	// A host with no delivery path cannot accept one-way mail at all.
	emptyDir := filepath.Join(shortDir(t), "p")
	closed, _ := startTarget(t, emptyDir, "cetas-3-0", func(cfg *Config) { cfg.Deliver = nil })
	other := startSender(t, emptyDir, "cetas-4-0")
	if ack, err := other.Send(context.Background(), closed.Descriptor(), "msg_nil", "hello"); err != nil || ack.Status != AckBackpressure {
		t.Fatalf("a host without a delivery path acknowledged %+v, %v", ack, err)
	}
}

// Held mail is parked for an explicit local release, never delivered on its
// own, so a sender must learn that immediately instead of waiting out its
// deadline for a reply.
func TestHeldMailIsTerminalAndImmediate(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", func(cfg *Config) { cfg.Policy.Inbound = InboundHold })
	sender := startSender(t, dir, "cetas-2-0")

	started := time.Now()
	if _, err := sender.Ask(context.Background(), target.Descriptor(), "corr_held", "x", 5*time.Second); !errors.Is(err, ErrHeld) {
		t.Fatalf("held ask: %v", err)
	}
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Fatalf("held ask waited %s for a reply that cannot arrive", elapsed)
	}
	if rec.count() != 0 {
		t.Fatal("held ask reached the session")
	}

	// A frame over the hop budget is held too, and no correlated reply follows.
	timeout := int32(5000)
	hop := sender.outbound(target.Descriptor(), KindAsk, "msg_held_hop", "corr_held_hop", "x", &timeout)
	hop.HopCount = HoldHops + 1
	ack, reply, err := sender.exchange(context.Background(), target.Descriptor(), hop, 5*time.Second)
	if err != nil || ack.Status != AckHeld || reply.CorrelationID != "" {
		t.Fatalf("hop-held ask: %+v, %+v, %v", ack, reply, err)
	}
}

// One correlation id resolves exactly one pending request: a collision is
// refused instead of overwriting the slot of the question being answered.
func TestCorrelationCollisionIsRefusedAndKeepsTheOriginalReply(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	gate := make(chan struct{})
	delivered := make(chan Message, 1)
	target, _ := startTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Deliver = func(ctx context.Context, msg Message, envelope string) bool {
			if msg.Kind == KindAsk {
				delivered <- msg
				<-gate
			}
			return true
		}
	})
	sender := startSender(t, dir, "cetas-2-0")

	firstErr := make(chan error, 1)
	var first Reply
	go func() {
		reply, err := sender.Ask(context.Background(), target.Descriptor(), "corr_same", "first", 10*time.Second)
		first = reply
		firstErr <- err
	}()
	if msg := <-delivered; msg.CorrelationID != "corr_same" {
		t.Fatalf("first ask carried %q", msg.CorrelationID)
	}
	if _, err := sender.Ask(context.Background(), target.Descriptor(), "corr_same", "second", 5*time.Second); !errors.Is(err, ErrRefused) {
		t.Fatalf("colliding correlation was not refused: %v", err)
	}
	if err := target.Reply("corr_same", "answer:first", true, "ok"); err != nil {
		t.Fatalf("the original request lost its correlation: %v", err)
	}
	close(gate)
	if err := <-firstErr; err != nil {
		t.Fatalf("first ask: %v", err)
	}
	if first.Text != "answer:first" {
		t.Fatalf("reply routed to the wrong request: %+v", first)
	}
}

func TestSameSessionSharedOccupancyAndHandoff(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	recA := &recorder{}
	recB := &recorder{}
	occupantA, err := StartShared(Config{
		Dir:            dir,
		SessionID:      "cetas-shared-0",
		Surface:        SurfaceGo,
		Cwd:            "/workspace/shared",
		Model:          "test/model",
		PermissionMode: "workspace_write",
		Deliver:        recA.deliver,
	})
	if err != nil {
		t.Fatalf("occupant A StartShared: %v", err)
	}
	t.Cleanup(func() { _ = occupantA.Close() })

	// A second Cetas instance entering the exact same session must succeed
	// without master/slave failure, and can immediately discover and message
	// other sessions.
	occupantB, err := StartShared(Config{
		Dir:            dir,
		SessionID:      "cetas-shared-0",
		Surface:        SurfaceJS,
		Cwd:            "/workspace/shared",
		Model:          "test/model",
		PermissionMode: "workspace_write",
		Deliver:        recB.deliver,
	})
	if err != nil {
		t.Fatalf("occupant B StartShared: %v", err)
	}
	t.Cleanup(func() { _ = occupantB.Close() })

	observer := startSender(t, dir, "cetas-observer-0")
	ctx := context.Background()

	// Both occupantA and occupantB can list and send to observer.
	peersFromB, err := occupantB.List(ctx)
	if err != nil || len(peersFromB) != 1 || peersFromB[0].SessionID != "cetas-observer-0" {
		t.Fatalf("occupant B List: %+v, %v", peersFromB, err)
	}

	// Occupant A leaves the session: the session must remain live because
	// Occupant B is still inside and promotes to hold the lease and listener.
	if err := occupantA.Close(); err != nil {
		t.Fatalf("occupant A Close: %v", err)
	}

	var promoted Descriptor
	deadline := time.Now().Add(2 * time.Second)
	for {
		d, err := observer.Inspect(ctx, "cetas-shared-0")
		if err == nil && d.Surface == SurfaceJS {
			promoted = d
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("occupant B did not promote after occupant A left: last err=%v, desc=%+v", err, d)
		}
		time.Sleep(25 * time.Millisecond)
	}

	ack, err := observer.Send(ctx, promoted, "msg_after_handoff", "still alive")
	if err != nil || ack.Status != AckAccepted || recB.count() != 1 {
		t.Fatalf("send after handoff: ack=%+v, err=%v, recB=%d", ack, err, recB.count())
	}

	// Only after the last occupant (B) leaves is the session endpoint released.
	if err := occupantB.Close(); err != nil {
		t.Fatalf("occupant B Close: %v", err)
	}
	if _, err := observer.Inspect(ctx, "cetas-shared-0"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("session survived after all occupants left: %v", err)
	}
}

func TestSharedSessionBroadcastSyncsEventsBetweenOccupants(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	eventsA := make(chan string, 16)
	eventsB := make(chan string, 16)

	occupantA, err := StartShared(Config{
		Dir:            dir,
		SessionID:      "cetas-sync-0",
		Surface:        SurfaceGo,
		Cwd:            "/workspace/shared",
		Model:          "test/model",
		PermissionMode: "workspace_write",
		OnSessionEvent: func(raw []byte) { eventsA <- string(raw) },
	})
	if err != nil {
		t.Fatalf("occupant A StartShared: %v", err)
	}
	t.Cleanup(func() { _ = occupantA.Close() })

	occupantB, err := StartShared(Config{
		Dir:            dir,
		SessionID:      "cetas-sync-0",
		Surface:        SurfaceJS,
		Cwd:            "/workspace/shared",
		Model:          "test/model",
		PermissionMode: "workspace_write",
		OnSessionEvent: func(raw []byte) { eventsB <- string(raw) },
	})
	if err != nil {
		t.Fatalf("occupant B StartShared: %v", err)
	}
	t.Cleanup(func() { _ = occupantB.Close() })

	// Occupant B (in standby for the session lease) broadcasts a turn event -> Occupant A receives it.
	occupantB.BroadcastSessionEvent([]byte(`{"type":"turn.accepted","prompt":"hello from js","remote":true}`))
	select {
	case got := <-eventsA:
		if !strings.Contains(got, `"hello from js"`) {
			t.Fatalf("occupant A received unexpected event: %s", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("occupant A did not receive event broadcast from occupant B")
	}

	// Occupant A broadcasts a streaming delta -> Occupant B receives it on its per-occupant listener.
	occupantA.BroadcastSessionEvent([]byte(`{"type":"assistant.text_delta","delta":"hello from go","remote":true}`))
	select {
	case got := <-eventsB:
		if !strings.Contains(got, `"hello from go"`) {
			t.Fatalf("occupant B received unexpected event: %s", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("occupant B did not receive event broadcast from occupant A")
	}
}
