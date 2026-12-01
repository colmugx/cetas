package harness

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/colmugx/cetas/cetas-go/internal/peer"
)

func readPeerInbound(home, override string) (peer.InboundMode, error) {
	if override = strings.TrimSpace(override); override != "" {
		return parsePeerInbound(override, "CETAS_PEER_INBOUND")
	}
	path := filepath.Join(home, ".cetas", "settings.json")
	body, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return peer.InboundAccept, nil
	}
	if err != nil {
		return "", err
	}
	var settings map[string]json.RawMessage
	if err := json.Unmarshal(bytes.TrimPrefix(body, []byte("\ufeff")), &settings); err != nil {
		return "", fmt.Errorf(".cetas/settings.json: %w", err)
	}
	if settings == nil {
		return "", fmt.Errorf(".cetas/settings.json must be an object")
	}
	raw, exists := settings["cross_session_inbound"]
	if !exists {
		return peer.InboundAccept, nil
	}
	var value string
	if err := json.Unmarshal(raw, &value); err != nil {
		return "", fmt.Errorf("settings.cross_session_inbound must be accept, hold, or refuse")
	}
	return parsePeerInbound(value, "settings.cross_session_inbound")
}

func parsePeerInbound(value, source string) (peer.InboundMode, error) {
	switch mode := peer.InboundMode(value); mode {
	case peer.InboundAccept, peer.InboundHold, peer.InboundRefuse:
		return mode, nil
	default:
		return "", fmt.Errorf("%s must be accept, hold, or refuse", source)
	}
}
