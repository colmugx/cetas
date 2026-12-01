package tui

import (
	"encoding/json"
	"strings"

	tea "charm.land/bubbletea/v2"
	ui "github.com/colmugx/cetas/cetas-go/internal/tui/components"
)

// `/peer` is the terminal's local review surface for mail that inbound peer
// policy parked. The model composes `peer_*` tools, and none of them lists,
// releases, or discards held mail: this command is the only path from a human
// decision to delivery.
func (m *model) peerCommand(parts []string) tea.Cmd {
	if len(parts) == 1 {
		return request(m.host, "peer_held", map[string]any{})
	}
	action := strings.ToLower(parts[1])
	if (action != "release" && action != "discard") || len(parts) != 3 {
		m.err = "usage: /peer — review held mail; /peer release|discard <message-id>"
		return nil
	}
	return request(m.host, "peer_hold_release", map[string]any{
		"action": action, "message_id": parts[2],
	})
}

// applyPeerHoldReply renders the review queue and the outcome of one release.
func (m *model) applyPeerHoldReply(payload json.RawMessage) {
	var answer struct {
		Lines []string `json:"lines"`
	}
	if json.Unmarshal(payload, &answer) != nil || len(answer.Lines) == 0 {
		return
	}
	m.transcript = append(m.transcript, ui.SanitizeSGR(strings.Join(answer.Lines, "\n")))
	m.refreshTranscript()
}
