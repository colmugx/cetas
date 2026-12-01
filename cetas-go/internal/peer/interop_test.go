//go:build linux || darwin

package peer

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestGoToJSInterop drives a real Bun process running the JS PeerRuntime over
// the same peers directory. Both directions use the real Unix transport,
// registry, and frame codec; nothing is mocked.
func TestGoToJSInterop(t *testing.T) {
	bun, err := exec.LookPath("bun")
	if err != nil {
		t.Skip("bun is not installed; real Go<->JS M7 acceptance needs a Bun host")
	}
	helper := filepath.Join("..", "..", "..", "cetas-js", "src", "app", "peer", "interop-helper.ts")
	if _, err := os.Stat(helper); err != nil {
		t.Skipf("JS peer helper missing: %v", err)
	}
	dir := filepath.Join(shortInteropDir(t), "p")
	const goSession = "cetas-go-interop"
	const jsSession = "cetas-js-interop"

	var delivered sync.Map
	var goService *Service
	goService, _ = startInteropGo(t, dir, goSession, func(msg Message) {
		delivered.Store(msg.Text, true)
		if msg.Kind == KindAsk {
			_ = goService.Reply(msg.CorrelationID, "go-answer:"+msg.Text, true, "ok")
		}
	})

	cmd := exec.Command(bun, "run", helper)
	cmd.Env = append(os.Environ(),
		"PEER_DIR="+dir,
		"PEER_SESSION="+jsSession,
	)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = stdin.Close()
		_ = cmd.Process.Kill()
		_, _ = cmd.Process.Wait()
	})
	ready := filepath.Join(dir, jsSession+".ready")
	deadline := time.Now().Add(20 * time.Second)
	for {
		if _, err := os.Stat(ready); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("JS peer did not publish its descriptor")
		}
		time.Sleep(20 * time.Millisecond)
	}

	ctx := context.Background()
	peers, err := goService.List(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var js *Descriptor
	for i := range peers {
		if peers[i].SessionID == jsSession {
			js = &peers[i]
		}
	}
	if js == nil {
		t.Fatalf("Go discovery did not see the JS peer: %+v", peers)
	}
	if js.Surface != SurfaceJS || js.Cwd != "/workspace/js-helper" {
		t.Fatalf("unexpected JS descriptor: %+v", js)
	}
	advertisesDelegate := false
	for _, capability := range js.Capabilities {
		if capability == CapabilityDelegate {
			advertisesDelegate = true
		}
	}
	if !advertisesDelegate {
		t.Fatal("JS helper did not advertise delegate despite composing it")
	}

	if ack, err := goService.Send(ctx, *js, "msg_interop_send", "from-go"); err != nil || ack.Status != AckAccepted {
		t.Fatalf("Go -> JS send: %+v, %v", ack, err)
	}
	reply, err := goService.Ask(ctx, *js, "corr_interop_ask", "from-go-question", 10*time.Second)
	if err != nil || !reply.OK || !strings.HasPrefix(reply.Text, "js-answer:") {
		t.Fatalf("Go -> JS ask: %+v, %v", reply, err)
	}
	delegated, err := goService.Delegate(ctx, *js, "task_interop", "from-go-task", 10*time.Second)
	if err != nil || !delegated.OK || !strings.HasPrefix(delegated.Text, "js-summary:") {
		t.Fatalf("Go -> JS delegate: %+v, %v", delegated, err)
	}

	lines := bufio.NewScanner(stdout)
	lines.Buffer(make([]byte, 0, 64*1024), 1<<20)
	send := func(command string) string {
		t.Helper()
		if _, err := fmt.Fprintln(stdin, command); err != nil {
			t.Fatal(err)
		}
		result := make(chan string, 1)
		go func() {
			if lines.Scan() {
				result <- lines.Text()
			}
		}()
		select {
		case line := <-result:
			return line
		case <-time.After(15 * time.Second):
			t.Fatalf("JS helper did not answer %q", command)
			return ""
		}
	}
	if line := send("list"); !strings.Contains(line, goSession) {
		t.Fatalf("JS discovery did not see the Go peer: %s", line)
	}
	if line := send("send:" + goSession); !strings.Contains(line, "SEND:accepted") {
		t.Fatalf("JS -> Go send: %s", line)
	}
	if _, ok := delivered.Load("from-js"); !ok {
		t.Fatal("Go session never received the JS message")
	}
	if line := send("ask:" + goSession); !strings.Contains(line, "ASK:go-answer:from-js-question") {
		t.Fatalf("JS -> Go ask: %s", line)
	}
	if _, err := fmt.Fprintln(stdin, "quit"); err != nil {
		t.Fatal(err)
	}
	if err := cmd.Wait(); err != nil && !errors.Is(err, os.ErrProcessDone) {
		t.Fatalf("JS helper exit: %v", err)
	}
}

func startInteropGo(t *testing.T, dir, session string, onDeliver func(Message)) (*Service, *recorder) {
	t.Helper()
	rec := &recorder{}
	service, err := Start(Config{
		Dir:            dir,
		SessionID:      session,
		Surface:        SurfaceGo,
		Cwd:            "/workspace/go-interop",
		Model:          "test/go-model",
		PermissionMode: "workspace_write",
		Policy:         Policy{Inbound: InboundAccept, MaxInbox: 50, SenderBurst: 20, SenderWindow: time.Minute, Delegate: true},
		Deliver: func(ctx context.Context, msg Message, envelope string) bool {
			rec.deliver(ctx, msg, envelope)
			onDeliver(msg)
			return true
		},
		Delegate: func(ctx context.Context, msg Message, budget DelegateBudget) (string, error) {
			return "go-summary:" + msg.Text, nil
		},
	})
	if err != nil {
		t.Fatalf("start Go interop service: %v", err)
	}
	t.Cleanup(func() { _ = service.Close() })
	return service, rec
}

func shortInteropDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "ci")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}
