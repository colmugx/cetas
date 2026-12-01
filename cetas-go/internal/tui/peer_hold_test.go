package tui

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/colmugx/cetas/cetas-go/internal/wire"
)

// peerHoldHost records the commands `/peer` dispatches and answers them with a
// canned review queue.
type peerHoldHost struct {
	mu       sync.Mutex
	commands []string
	args     []any
	reply    string
}

func (h *peerHoldHost) Request(_ context.Context, command string, args any) (json.RawMessage, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.commands = append(h.commands, command)
	h.args = append(h.args, args)
	reply := h.reply
	if reply == "" {
		reply = `{"lines":["no held peer mail"]}`
	}
	return json.RawMessage(reply), nil
}

func (*peerHoldHost) Events() <-chan wire.Event   { return nil }
func (*peerHoldHost) Errors() <-chan error        { return nil }
func (*peerHoldHost) Close(context.Context) error { return nil }

func (h *peerHoldHost) last() (string, map[string]any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.commands) == 0 {
		return "", nil
	}
	args, _ := h.args[len(h.args)-1].(map[string]any)
	return h.commands[len(h.commands)-1], args
}

// peerHoldRequest runs the command `/peer` produced and returns its result.
func peerHoldRequest(t *testing.T, cmd tea.Cmd) commandResult {
	t.Helper()
	if cmd == nil {
		t.Fatal("no peer request was issued")
	}
	result, ok := cmd().(commandResult)
	if !ok {
		t.Fatalf("/peer dispatched %T, want one commandResult", cmd())
	}
	return result
}

// Reviewing is a read-only local action: `/peer` asks the host for the queue
// and never sends anything to another session.
func TestPeerCommandListsHeldMail(t *testing.T) {
	m := newModel()
	host := &peerHoldHost{reply: `{"lines":["held peer mail (1) — /peer release <id> · /peer discard <id>","msg_1 · send · helper (cetas-js cetas-2-0) · held for local release: inbound policy · hello"]}`}
	m.host = host
	m.session = "s-1"

	result := peerHoldRequest(t, m.command("/peer"))
	if result.name != "peer_held" {
		t.Fatalf("result name = %q, want peer_held", result.name)
	}
	if command, args := host.last(); command != "peer_held" || len(args) != 0 {
		t.Fatalf("/peer dispatched %q with %v", command, args)
	}

	next, _ := m.Update(result)
	rendered := strings.Join(next.(model).transcript, "\n")
	for _, want := range []string{"msg_1", "/peer release <id>", "inbound policy"} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("held mail review is missing %q: %s", want, rendered)
		}
	}
}

// Release and discard both travel as one host command that names the message;
// the model-facing tool bridge has no such operation.
func TestPeerCommandReleasesAndDiscardsByID(t *testing.T) {
	m := newModel()
	host := &peerHoldHost{reply: `{"lines":["released msg_1 from helper into this session"]}`}
	m.host = host

	result := peerHoldRequest(t, m.command("/peer release msg_1"))
	if result.name != "peer_hold_release" {
		t.Fatalf("result name = %q, want peer_hold_release", result.name)
	}
	command, args := host.last()
	if command != "peer_hold_release" || args["action"] != "release" || args["message_id"] != "msg_1" {
		t.Fatalf("release dispatched %q with %v", command, args)
	}

	discard := m.command("/peer discard msg_2")
	if discard == nil {
		t.Fatal("discard dispatched no request")
	}
	discard()
	command, args = host.last()
	if command != "peer_hold_release" || args["action"] != "discard" || args["message_id"] != "msg_2" {
		t.Fatalf("discard dispatched %q with %v", command, args)
	}
}

// An incomplete command is answered locally instead of reaching the host with
// a guessed message id.
func TestPeerCommandRequiresACompleteRelease(t *testing.T) {
	m := newModel()
	host := &peerHoldHost{}
	m.host = host

	for _, input := range []string{"/peer release", "/peer release msg_1 extra", "/peer purge msg_1"} {
		m.err = ""
		if cmd := m.command(input); cmd != nil {
			t.Fatalf("%q dispatched a request", input)
		}
		if !strings.Contains(m.err, "usage: /peer") {
			t.Fatalf("%q did not explain its usage: %q", input, m.err)
		}
	}
	if len(host.commands) != 0 {
		t.Fatalf("malformed /peer commands reached the host: %v", host.commands)
	}
}
