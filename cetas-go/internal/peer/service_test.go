package peer

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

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
		if p.Endpoint != "uds:"+filepath.Join(dir, "cetas-1-0.sock") {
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

func TestStaleForeignAndMalformedDescriptorsAreNotPeers(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	if err := NewRegistry(dir).Ensure(); err != nil {
		t.Fatal(err)
	}
	stale := Descriptor{
		Protocol: Protocol, SessionID: "cetas-9-0", Surface: SurfaceGo, PID: 1,
		Cwd: "/workspace/stale", PermissionMode: "workspace_write",
		Endpoint:    "uds:" + filepath.Join(dir, "cetas-9-0.sock"),
		StartedAtMS: time.Now().UnixMilli(), Capabilities: []Capability{CapabilitySend},
	}
	line, err := stale.Encode()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "cetas-9-0.json"), append(line, '\n'), 0600); err != nil {
		t.Fatal(err)
	}
	sender := startSender(t, dir, "cetas-2-0")
	peers, err := sender.List(context.Background())
	if err != nil || len(peers) != 0 {
		t.Fatalf("a descriptor without a live lease became a peer: %+v, %v", peers, err)
	}

	// A symlink is never followed, even when its target decodes.
	linkDir := filepath.Join(shortDir(t), "p")
	if err := NewRegistry(linkDir).Ensure(); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(shortDir(t), "outside.json")
	if err := os.WriteFile(outside, append(line, '\n'), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(linkDir, "cetas-9-0.json")); err != nil {
		t.Fatal(err)
	}
	linked := startSender(t, linkDir, "cetas-3-0")
	if peers, err := linked.List(context.Background()); err != nil || len(peers) != 0 {
		t.Fatalf("symlinked descriptor became a peer: %+v, %v", peers, err)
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
	}); !errors.Is(err, peertransport.ErrLeaseHeld) && err == nil {
		t.Fatal("second owner of one session started")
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
