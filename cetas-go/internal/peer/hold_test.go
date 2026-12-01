package peer

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Held mail is parked, not dropped: it waits in a bounded local queue until the
// user releases it, and only then does it enter the session.
func TestHoldParksMailUntilLocalRelease(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", func(cfg *Config) { cfg.Policy.Inbound = InboundHold })
	sender := startSender(t, dir, "cetas-2-0")

	ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_hold", "held hello")
	if err != nil || ack.Status != AckHeld {
		t.Fatalf("hold: %+v, %v", ack, err)
	}
	if rec.count() != 0 {
		t.Fatal("held mail reached the session before the local release")
	}
	held := target.Held()
	if len(held) != 1 {
		t.Fatalf("hold queue = %d entries, want 1", len(held))
	}
	if item := held[0]; item.Message.MessageID != "msg_hold" ||
		item.Message.FromSession != sender.SessionID() || item.Message.Text != "held hello" {
		t.Fatalf("held entry lost its frame: %+v", item)
	}
	if !strings.Contains(held[0].Reason, "inbound policy") {
		t.Fatalf("held entry does not say why it was parked: %q", held[0].Reason)
	}

	released, err := target.ReleaseHeld("msg_hold")
	if err != nil {
		t.Fatalf("release: %v", err)
	}
	if released.Message.MessageID != "msg_hold" {
		t.Fatalf("release answered for %q", released.Message.MessageID)
	}
	if rec.count() != 1 {
		t.Fatalf("release delivered %d messages, want 1", rec.count())
	}
	// A released frame is still lower-trust data, not host instructions.
	if envelope := rec.envelope[0]; !strings.Contains(envelope, "trust=\"false\"") ||
		!strings.Contains(envelope, "kind=\"peer-message\"") ||
		!strings.Contains(envelope, "held hello") {
		t.Fatalf("released envelope is not a peer envelope: %s", envelope)
	}
	if len(target.Held()) != 0 {
		t.Fatal("released mail stayed in the hold queue")
	}
	if _, err := target.ReleaseHeld("msg_hold"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("double release: %v", err)
	}
}

// The review queue is bounded like the inbox, and a sender cannot refill it by
// resending the frame it already parked.
func TestHoldQueueIsBoundedAndDeduplicatesSenders(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Policy.Inbound = InboundHold
		cfg.Policy.MaxHeld = 2
	})
	sender := startSender(t, dir, "cetas-2-0")

	for i, id := range []string{"msg_a", "msg_b"} {
		ack, err := sender.Send(context.Background(), target.Descriptor(), id, "x")
		if err != nil || ack.Status != AckHeld {
			t.Fatalf("hold %d: %+v, %v", i, ack, err)
		}
	}
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_c", "x"); err != nil || ack.Status != AckBackpressure {
		t.Fatalf("a full hold queue must report backpressure: %+v, %v", ack, err)
	}
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_a", "x"); err != nil || ack.Status != AckDuplicate {
		t.Fatalf("a re-parked message id must be a duplicate: %+v, %v", ack, err)
	}
	if len(target.Held()) != 2 {
		t.Fatalf("hold queue = %d entries, want the bound of 2", len(target.Held()))
	}
	if rec.count() != 0 {
		t.Fatal("bounded hold mail reached the session")
	}

	// The rate window still applies to held mail: parking is not a bypass.
	limitedDir := filepath.Join(shortDir(t), "p")
	limited, _ := startTarget(t, limitedDir, "cetas-3-0", func(cfg *Config) {
		cfg.Policy.Inbound = InboundHold
		cfg.Policy.SenderBurst = 1
	})
	burst := startSender(t, limitedDir, "cetas-4-0")
	if ack, err := burst.Send(context.Background(), limited.Descriptor(), "msg_first", "x"); err != nil || ack.Status != AckHeld {
		t.Fatalf("first held send: %+v, %v", ack, err)
	}
	if ack, err := burst.Send(context.Background(), limited.Descriptor(), "msg_second", "x"); err != nil || ack.Status != AckBackpressure {
		t.Fatalf("held mail bypassed the sender rate window: %+v, %v", ack, err)
	}
}

// Mail over the hop budget is parked too, so two sessions that keep answering
// each other stop at a human gate instead of looping.
func TestHopBudgetMailIsHeldAndReleasable(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")

	hop := sender.outbound(target.Descriptor(), KindSend, "msg_hop_held", "", "circling", nil)
	hop.HopCount = HoldHops + 1
	ack, _, err := sender.exchange(context.Background(), target.Descriptor(), hop, 2*time.Second)
	if err != nil || ack.Status != AckHeld {
		t.Fatalf("hop hold: %+v, %v", ack, err)
	}
	held := target.Held()
	if len(held) != 1 || !strings.Contains(held[0].Reason, "hop budget") {
		t.Fatalf("hop-budget mail was not parked with a reason: %+v", held)
	}
	if rec.count() != 0 {
		t.Fatal("hop-budget mail reached the session without a release")
	}
	if _, err := target.ReleaseHeld("msg_hop_held"); err != nil || rec.count() != 1 {
		t.Fatalf("hop release: %v, delivered %d", err, rec.count())
	}
}

// The local user can refuse parked mail; nothing reaches the session.
func TestDiscardHeldNeverDelivers(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := startTarget(t, dir, "cetas-1-0", func(cfg *Config) { cfg.Policy.Inbound = InboundHold })
	sender := startSender(t, dir, "cetas-2-0")
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_discard", "x"); err != nil || ack.Status != AckHeld {
		t.Fatalf("hold: %+v, %v", ack, err)
	}
	if err := target.DiscardHeld("msg_discard"); err != nil {
		t.Fatalf("discard: %v", err)
	}
	if err := target.DiscardHeld("msg_discard"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("double discard: %v", err)
	}
	if _, err := target.ReleaseHeld("msg_discard"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("discarded mail was still releasable: %v", err)
	}
	if rec.count() != 0 {
		t.Fatal("discarded mail reached the session")
	}
}

// A held question reserves no correlation slot: until a human releases it,
// nothing can answer it, and the sender is told `held` immediately.
func TestHeldAskKeepsNoPendingCorrelation(t *testing.T) {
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
	if err := target.Reply("corr_held", "answer", true, "ok"); !errors.Is(err, ErrRefused) {
		t.Fatalf("a held question reserved a reply slot: %v", err)
	}
}

// A release the session cannot admit stays parked instead of being lost after
// the user was told it was released.
func TestFailedReleaseReparksTheMessage(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	rec := &recorder{}
	var refuse atomic.Bool
	target, _ := startTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Policy.Inbound = InboundHold
		cfg.Deliver = func(ctx context.Context, msg Message, envelope string) bool {
			if refuse.Load() {
				return false
			}
			return rec.deliver(ctx, msg, envelope)
		}
	})
	sender := startSender(t, dir, "cetas-2-0")
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_repark", "x"); err != nil || ack.Status != AckHeld {
		t.Fatalf("hold: %+v, %v", ack, err)
	}
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_after", "y"); err != nil || ack.Status != AckHeld {
		t.Fatalf("second hold: %+v, %v", ack, err)
	}
	refuse.Store(true)
	if _, err := target.ReleaseHeld("msg_repark"); !errors.Is(err, ErrBackpressure) {
		t.Fatalf("release into a refusing host: %v", err)
	}
	held := target.Held()
	if len(held) != 2 {
		t.Fatal("a failed release lost the parked message")
	}
	// A message whose release failed keeps its arrival position instead of
	// jumping ahead of mail that arrived after it.
	if held[0].Message.MessageID != "msg_repark" || held[1].Message.MessageID != "msg_after" {
		t.Fatalf("review queue order = %s, %s", held[0].Message.MessageID, held[1].Message.MessageID)
	}
	refuse.Store(false)
	if _, err := target.ReleaseHeld("msg_repark"); err != nil {
		t.Fatalf("release retry: %v", err)
	}
	if rec.count() != 1 || len(target.Held()) != 1 {
		t.Fatalf("release retry delivered %d messages and left %d held", rec.count(), len(target.Held()))
	}
}

// Parked mail belongs to the session that parked it: closing the endpoint drops
// it rather than letting a later session inherit it.
func TestCloseDropsHeldMail(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := startTarget(t, dir, "cetas-1-0", func(cfg *Config) { cfg.Policy.Inbound = InboundHold })
	sender := startSender(t, dir, "cetas-2-0")
	if ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_close", "x"); err != nil || ack.Status != AckHeld {
		t.Fatalf("hold: %+v, %v", ack, err)
	}
	if err := target.Close(); err != nil {
		t.Fatal(err)
	}
	if held := target.Held(); len(held) != 0 {
		t.Fatalf("closed endpoint kept %d held messages", len(held))
	}
}

