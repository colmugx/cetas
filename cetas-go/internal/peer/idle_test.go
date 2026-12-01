package peer

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

// idleSubTarget starts a target with a short settle window so these tests
// exercise the idle boundary rather than the production grace period.
func idleSubTarget(t *testing.T, dir, session string, mutate func(*Config)) (*Service, *recorder) {
	t.Helper()
	return startTarget(t, dir, session, func(cfg *Config) {
		if cfg.Policy.IdleSettle == 0 {
			cfg.Policy.IdleSettle = 20 * time.Millisecond
		}
		if mutate != nil {
			mutate(cfg)
		}
	})
}

// A subscription admitted into an idle session resolves with exactly one
// notice that echoes its own ids, on the connection it opened.
func TestSubscriptionNotifiesOnceWhenIdle(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")

	outcome, err := sender.Subscribe(context.Background(), target.Descriptor(),
		"msg_idle_1", "corr_idle_1", "ping me when idle", 3*time.Second)
	if err != nil {
		t.Fatalf("subscribe: %v", err)
	}
	if outcome.Ack.Status != AckAccepted {
		t.Fatalf("ack = %+v, want accepted", outcome.Ack)
	}
	if !outcome.Notified {
		t.Fatal("an idle target did not resolve the subscription")
	}
	if outcome.Notice.MessageID != "msg_idle_1" || outcome.Notice.CorrelationID != "corr_idle_1" {
		t.Fatalf("notice does not echo the subscription: %+v", outcome.Notice)
	}
	if outcome.Notice.FromSession != target.SessionID() {
		t.Fatalf("notice came from %q, want %q", outcome.Notice.FromSession, target.SessionID())
	}
	if outcome.Notice.IdleAtMS <= 0 {
		t.Fatalf("notice carries no observation time: %+v", outcome.Notice)
	}
	if rec.count() != 1 {
		t.Fatalf("subscription delivered %d messages", rec.count())
	}
	// One-shot: the budget returns to zero once the notice is written, so a
	// later subscription is not starved by an earlier one.
	target.mu.Lock()
	live := target.idleNotices
	target.mu.Unlock()
	if live != 0 {
		t.Fatalf("subscription budget leaked: %d live", live)
	}
}

// A subscription that arrives while a turn runs waits for the idle boundary
// instead of reporting the busy session.
func TestSubscriptionWaitsForIdleBoundary(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	if err := target.SetBusy(true); err != nil {
		t.Fatal(err)
	}
	type result struct {
		outcome IdleSubscription
		err     error
	}
	done := make(chan result, 1)
	go func() {
		outcome, err := sender.Subscribe(context.Background(), target.Descriptor(),
			"msg_idle_busy", "corr_idle_busy", "busy mail", 5*time.Second)
		done <- result{outcome, err}
	}()
	// While the session is busy no notice may be written.
	select {
	case got := <-done:
		t.Fatalf("subscription resolved while busy: %+v, %v", got.outcome, got.err)
	case <-time.After(200 * time.Millisecond):
	}
	if err := target.SetBusy(false); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-done:
		if got.err != nil || !got.outcome.Notified {
			t.Fatalf("subscription did not resolve at the idle boundary: %+v, %v", got.outcome, got.err)
		}
		if !got.outcome.Notice.answers(Message{MessageID: "msg_idle_busy", CorrelationID: "corr_idle_busy"}, target.SessionID()) {
			t.Fatalf("notice does not answer the subscription: %+v", got.outcome.Notice)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("subscription never resolved after the session went idle")
	}
}

// The deadline bounds the wait: a session that stays busy produces no notice
// and no error, because a target owes one notice only inside that deadline.
func TestSubscriptionDeadlineBoundsTheWait(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	if err := target.SetBusy(true); err != nil {
		t.Fatal(err)
	}
	started := time.Now()
	outcome, err := sender.Subscribe(context.Background(), target.Descriptor(),
		"msg_idle_bounded", "corr_idle_bounded", "never idle", 400*time.Millisecond)
	if err != nil {
		t.Fatalf("subscribe: %v", err)
	}
	if outcome.Ack.Status != AckAccepted {
		t.Fatalf("ack = %+v, want accepted", outcome.Ack)
	}
	if outcome.Notified {
		t.Fatal("a busy session produced a notice before the deadline")
	}
	if elapsed := time.Since(started); elapsed < 300*time.Millisecond || elapsed > 4*time.Second {
		t.Fatalf("subscription returned after %s, outside its deadline", elapsed)
	}
	// The waiter ends with the deadline, so the budget is released again.
	target.mu.Lock()
	live := target.idleNotices
	target.mu.Unlock()
	if live != 0 {
		t.Fatalf("expired subscription leaked its budget: %d live", live)
	}
}

// The notice is written on the request connection. If the target were to dial
// the endpoint a frame names, a dangling reply address would matter; a
// subscription still resolves with a dead one, which proves nothing is dialed.
func TestSubscriptionNeverDialsTheReplyEndpoint(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	dead := "uds:" + filepath.Join(dir, "nobody-listening.sock")
	msg := sender.outbound(target.Descriptor(), KindSend, "msg_idle_dead", "corr_idle_dead", "x", ptrInt32(3000))
	msg.NotifyWhenIdle = true
	msg.ReplyEndpoint = dead
	ack, _, notice, err := sender.exchangeFrame(context.Background(), target.Descriptor(), msg, 3*time.Second)
	if err != nil {
		t.Fatalf("exchange: %v", err)
	}
	if ack.Status != AckAccepted || notice == nil {
		t.Fatalf("subscription with a dead reply endpoint: %+v, %+v", ack, notice)
	}
	if !notice.answers(msg, target.SessionID()) {
		t.Fatalf("notice does not answer the subscription: %+v", notice)
	}
}

// A target that does not advertise the capability is never asked for a notice.
func TestSubscriptionRequiresAdvertisedCapability(t *testing.T) {
	sender := startSender(t, filepath.Join(shortDir(t), "p"), "cetas-2-0")
	unadvertised := Descriptor{
		Protocol:       Protocol,
		SessionID:      "cetas-9-0",
		Name:           "old-host",
		Surface:        SurfaceGo,
		PID:            1,
		Cwd:            "/workspace/target",
		PermissionMode: "workspace_write",
		Endpoint:       sender.registry.endpointFor("cetas-9-0"),
		StartedAtMS:    1,
		Capabilities:   []Capability{CapabilitySend, CapabilityAsk},
	}
	_, err := sender.Subscribe(context.Background(), unadvertised,
		"msg_no_cap", "corr_no_cap", "x", time.Second)
	if !errors.Is(err, ErrRefused) {
		t.Fatalf("subscription to a host without the capability: %v", err)
	}
}

// The subscription budget is bounded: a peer cannot park an unbounded set of
// waiters on one target.
func TestSubscriptionBudgetIsBounded(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := idleSubTarget(t, dir, "cetas-1-0", func(cfg *Config) {
		cfg.Policy.MaxIdleNotices = 1
	})
	sender := startSender(t, dir, "cetas-2-0")
	if err := target.SetBusy(true); err != nil {
		t.Fatal(err)
	}
	go func() {
		// Hold the single slot until the deadline.
		_, _ = sender.Subscribe(context.Background(), target.Descriptor(),
			"msg_budget_1", "corr_budget_1", "first", 2*time.Second)
	}()
	waitFor(t, func() bool {
		target.mu.Lock()
		defer target.mu.Unlock()
		return target.idleNotices == 1
	})
	outcome, err := sender.Subscribe(context.Background(), target.Descriptor(),
		"msg_budget_2", "corr_budget_2", "second", 2*time.Second)
	if err != nil {
		t.Fatalf("subscribe: %v", err)
	}
	if outcome.Ack.Status != AckBackpressure {
		t.Fatalf("second subscription = %+v, want backpressure", outcome.Ack)
	}
}

// A plain one-way send is unchanged: no notice, no subscription budget, and
// the connection closes with the ack.
func TestPlainSendCarriesNoSubscription(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, rec := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	ack, err := sender.Send(context.Background(), target.Descriptor(), "msg_plain", "hi")
	if err != nil || ack.Status != AckAccepted {
		t.Fatalf("plain send: %+v, %v", ack, err)
	}
	if rec.count() != 1 {
		t.Fatalf("plain send delivered %d messages", rec.count())
	}
	target.mu.Lock()
	live := target.idleNotices
	target.mu.Unlock()
	if live != 0 {
		t.Fatalf("a plain send opened %d subscriptions", live)
	}
	for _, capability := range target.Descriptor().Capabilities {
		if capability == CapabilityNotifyOnIdle {
			return
		}
	}
	t.Fatalf("descriptor does not advertise %s: %+v", CapabilityNotifyOnIdle, target.Descriptor().Capabilities)
}

// Closing the endpoint ends waiting subscriptions instead of holding them for
// the rest of their deadline.
func TestCloseEndsWaitingSubscriptions(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	if err := target.SetBusy(true); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = sender.Subscribe(context.Background(), target.Descriptor(),
			"msg_close_idle", "corr_close_idle", "x", 5*time.Second)
	}()
	waitFor(t, func() bool {
		target.mu.Lock()
		defer target.mu.Unlock()
		return target.idleNotices == 1
	})
	if err := target.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("closing the endpoint left a subscription waiting")
	}
}

// A subscriber that disconnects before the idle boundary releases its waiter
// instead of holding the budget until the deadline.
func TestSubscriberDisconnectEndsTheWait(t *testing.T) {
	dir := filepath.Join(shortDir(t), "p")
	target, _ := idleSubTarget(t, dir, "cetas-1-0", nil)
	sender := startSender(t, dir, "cetas-2-0")
	if err := target.SetBusy(true); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = sender.Subscribe(ctx, target.Descriptor(),
			"msg_gone", "corr_gone", "x", 5*time.Second)
	}()
	waitFor(t, func() bool {
		target.mu.Lock()
		defer target.mu.Unlock()
		return target.idleNotices == 1
	})
	cancel()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("a cancelled subscriber kept waiting")
	}
	waitFor(t, func() bool {
		target.mu.Lock()
		defer target.mu.Unlock()
		return target.idleNotices == 0
	})
}

// waitFor polls a condition with a bounded window, so the assertions above
// never depend on a fixed sleep.
func waitFor(t *testing.T, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if condition() {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("condition was not met before the deadline")
}

func ptrInt32(value int32) *int32 { return &value }
