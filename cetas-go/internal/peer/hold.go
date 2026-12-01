package peer

import (
	"context"
	"fmt"
	"time"
)

// HeldMessage is one inbound frame that local policy parked instead of
// admitting. It is data for the local user to review: it has not reached the
// session, no model has seen it, and no peer frame can request its release.
type HeldMessage struct {
	Message    Message
	Reason     string
	ReceivedAt time.Time
}

// holdReason decides whether inbound mail is parked. The decision is entirely
// local — a frame's fields can say who sent it, never how the target treats
// it — and it runs after the duplicate and per-sender rate checks so a hostile
// sender cannot fill the review queue.
func (s *Service) holdReason(msg Message) (string, bool) {
	if s.policy.Inbound == InboundHold {
		return "held for local release: inbound policy", true
	}
	if msg.HopCount > HoldHops {
		return "held for local release: hop budget", true
	}
	return "", false
}

// Held returns the parked mail, oldest first. This is the only view of mail
// that inbound policy withheld, and it exists for the local human surface.
//
// Nothing in this package maps a peer frame to a release: the tool bridge a
// model talks to never calls Held, ReleaseHeld, or DiscardHeld, so delivering
// parked mail is always an explicit local decision.
func (s *Service) Held() []HeldMessage {
	s.mu.Lock()
	defer s.mu.Unlock()
	held := make([]HeldMessage, len(s.held))
	copy(held, s.held)
	return held
}

// ReleaseHeld delivers one parked message into the session through the host's
// delivery callback, exactly as if it had been admitted on arrival. The
// envelope is rebuilt from the parked frame, so a released message is still
// `trust="false"` data.
//
// A released request cannot carry its correlated reply any more: the sender
// was told `held` when the frame arrived and its connection is gone. The
// released text therefore enters the session as ordinary mail, and the model
// answers with `peer_send` if an answer is still useful.
func (s *Service) ReleaseHeld(messageID string) (HeldMessage, error) {
	s.mu.Lock()
	index := s.heldIndexLocked(messageID)
	if index < 0 {
		s.mu.Unlock()
		return HeldMessage{}, fmt.Errorf("%w: no held message %q", ErrNotFound, messageID)
	}
	item := s.held[index]
	s.held = append(s.held[:index], s.held[index+1:]...)
	// Count the release as one in-flight delivery, exactly like an admitted
	// frame, so releasing cannot outrun the inbox bound.
	counted := s.inboxDepth < s.policy.MaxInbox
	if counted {
		s.inboxDepth++
	}
	deliver := s.deliver
	closed := s.closed.Load()
	s.mu.Unlock()
	if closed || deliver == nil {
		return s.repark(item, counted, "the session is no longer accepting mail")
	}
	if !deliver(context.Background(), item.Message, Envelope(item.Message, item.Message.FromName)) {
		return s.repark(item, counted, "the session could not admit the released message")
	}
	if counted {
		s.releaseInbox()
	}
	return item, nil
}

// DiscardHeld forgets one parked message without delivering it. It is the
// explicit local "no" beside ReleaseHeld's "yes".
func (s *Service) DiscardHeld(messageID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	index := s.heldIndexLocked(messageID)
	if index < 0 {
		return fmt.Errorf("%w: no held message %q", ErrNotFound, messageID)
	}
	s.held = append(s.held[:index], s.held[index+1:]...)
	return nil
}

// repark keeps an undeliverable release queued instead of losing already
// acknowledged mail. Losing it here would tell the local user that a release
// succeeded while nothing reached the session.
func (s *Service) repark(item HeldMessage, counted bool, reason string) (HeldMessage, error) {
	s.mu.Lock()
	if counted && s.inboxDepth > 0 {
		s.inboxDepth--
	}
	if int32(len(s.held)) < s.policy.MaxHeld && !s.closed.Load() {
		s.insertHeldLocked(item)
	}
	s.mu.Unlock()
	return HeldMessage{}, fmt.Errorf("%w: %s", ErrBackpressure, reason)
}

// insertHeldLocked keeps the review queue in arrival order, so a message whose
// release failed returns to its own place instead of jumping the queue. The
// queue is bounded to a handful of entries, so the insert stays linear.
func (s *Service) insertHeldLocked(item HeldMessage) {
	at := len(s.held)
	for i := range s.held {
		if s.held[i].ReceivedAt.After(item.ReceivedAt) {
			at = i
			break
		}
	}
	s.held = append(s.held, HeldMessage{})
	copy(s.held[at+1:], s.held[at:])
	s.held[at] = item
}

func (s *Service) heldIndexLocked(messageID string) int {
	for index := range s.held {
		if s.held[index].Message.MessageID == messageID {
			return index
		}
	}
	return -1
}
