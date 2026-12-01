package harness

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/colmugx/cetas/cetas-go/internal/peer"
)

func TestPeerInboundPolicy(t *testing.T) {
	home := t.TempDir()
	if got, err := readPeerInbound(home, ""); got != peer.InboundAccept || err != nil {
		t.Fatalf("default policy = %q, %v", got, err)
	}
	dir := filepath.Join(home, ".cetas")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, "settings.json")
	if err := os.WriteFile(file, []byte("\ufeff{\"cross_session_inbound\":\"hold\"}"), 0600); err != nil {
		t.Fatal(err)
	}
	if got, err := readPeerInbound(home, ""); got != peer.InboundHold || err != nil {
		t.Fatalf("configured policy = %q, %v", got, err)
	}
	if got, err := readPeerInbound(home, " refuse "); got != peer.InboundRefuse || err != nil {
		t.Fatalf("override policy = %q, %v", got, err)
	}
	if _, err := readPeerInbound(home, "invalid"); err == nil || !strings.Contains(err.Error(), "CETAS_PEER_INBOUND") {
		t.Fatalf("invalid override error = %v", err)
	}
	if err := os.WriteFile(file, []byte(`{"cross_session_inbound":null}`), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := readPeerInbound(home, ""); err == nil || !strings.Contains(err.Error(), "settings.cross_session_inbound") {
		t.Fatalf("invalid setting error = %v", err)
	}
}
