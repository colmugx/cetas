//go:build linux || darwin

package harness

// M7 cross-host acceptance: a real Go terminal host and a real JS terminal
// host, in two OS processes, on one shared `~/.cetas/peers` registry and real
// Unix-domain sockets.
//
// The Go side is this package's production `Start` path (composed
// ConsoleRuntime, real peer service, real wakeup scheduler). The JS side is a
// Bun process running the production `CetasApplication` +
// `MoonbitCetasAgentBridge` pair through the fixture driver in
// `cetas-js/src/app/peer/host-acceptance-driver.ts`. Neither peer nor host is
// mocked: the only fake is the model HTTP endpoint, which scripts tool calls
// deterministically and records every request the two hosts make.
//
// Each scenario runs in its own child process pair. The harness runtime is a
// process singleton, and a fresh pair per interaction keeps one failed
// direction from hiding the others while still letting `sustained` exercise
// the real sequence of turns and peer mail a live session sees.
//
// Covered:
//   - both hosts publish and discover each other through the real registry;
//   - Go -> JS and JS -> Go `peer_ask` wake the target and return its
//     correlated reply;
//   - Go -> JS `peer_send` wakes the target without waiting for a reply;
//   - delegated tasks run a bounded read-only child in the target host and
//     return its summary without touching the target's main turn stream;
//   - every inbound body reaches the target model inside a
//     `kind="peer-message"` `trust="false"` envelope;
//   - `sustained` interleaves those operations across one host pair, which is
//     the real session flow (a turn, then later peer mail, then another turn).
//
// Unix only: the test binary and the JS host both use the real UDS transport.

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/colmugx/cetas/cetas-go/internal/peer"
)

const (
	crossHostJSSession = "cetas-js-cross-host-0"
	crossHostChildTask = "m7-delegate-child-task: inspect the fixture read-only"
)

// crossHostRequest is one recorded model request, reduced to the fields the
// assertions need. `raw` keeps the full body for envelope checks.
type crossHostRequest struct {
	raw      string
	lastUser string
	// intent is the newest user message that actually asks this host to do
	// something: a peer envelope, a host turn marker, or a delegated task.
	// The JS agent appends its PTC context as a later user message, so the
	// literal last user message is not always the prompt.
	intent   string
	tools    []string
	toolText []string
}

var crossHostMarkers = []string{
	"m7-go-list", "m7-js-list",
	"m7-go-ask", "m7-js-ask",
	"m7-go-send", "m7-js-send",
	"m7-go-idle", "m7-js-idle",
	"m7-go-delegate", "m7-js-delegate",
}

// crossHostModel is deterministic: it answers prompts and peer envelopes by
// marker, never by timing. Every request is recorded so the test can name
// exactly what crossed the process boundary.
type crossHostModel struct {
	mu       sync.Mutex
	requests []crossHostRequest
	emitted  map[string]bool
	replied  map[string]bool
}

func newCrossHostModel() *crossHostModel {
	return &crossHostModel{emitted: map[string]bool{}, replied: map[string]bool{}}
}

func (m *crossHostModel) serveHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case strings.HasSuffix(r.URL.Path, "/models"):
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"object":"list","data":[{"id":"scripted-model","object":"model","owned_by":"cross-host-fixture"}]}`)
		return
	case strings.HasSuffix(r.URL.Path, "/user/balance"):
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"is_available":true,"balance_infos":[]}`)
		return
	case !strings.HasSuffix(r.URL.Path, "/chat/completions"):
		http.NotFound(w, r)
		return
	}
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	response := m.respond(string(raw))
	w.Header().Set("Content-Type", "text/event-stream")
	_, _ = io.WriteString(w, response)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
}

func (m *crossHostModel) respond(raw string) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	request := crossHostParseRequest(raw)
	m.requests = append(m.requests, request)
	text := request.intent

	// An inbound peer envelope always wins: it is the target's wake turn.
	if strings.Contains(text, "<cetas-context") && strings.Contains(text, `kind="peer-message"`) {
		fromSurface := crossHostAttr(text, "from_surface")
		kind := crossHostKind(text)
		switch kind {
		case "ask":
			correlation := crossHostAttr(text, "correlation_id")
			if !m.replied[correlation] {
				m.replied[correlation] = true
				receiver := "js"
				if fromSurface == string(peer.SurfaceJS) {
					receiver = "go"
				}
				return crossHostToolSSE(m.nextCall("reply"), "peer_reply", map[string]any{
					"correlation_id": correlation,
					"text":           receiver + "-answer: " + correlation,
				})
			}
			return crossHostTextSSE("peer reply already delivered")
		case "send":
			return crossHostTextSSE(crossHostReceiver(fromSurface) + "-ack: " + crossHostAttr(text, "from_session"))
		case "delegate":
			if strings.Contains(text, "m7-delegate-child-task") {
				return crossHostTextSSE("delegated-child-summary: read-only inspection complete")
			}
		}
		return crossHostTextSSE("peer message noted")
	}

	// Host-initiated turns. The same prompt stays the intent message after its
	// tool result, so the first sighting emits the tool call and the next one
	// answers with the tool output.
	for _, marker := range crossHostMarkers {
		if !strings.Contains(text, marker) {
			continue
		}
		target := crossHostTarget(text)
		if m.emitted[text] {
			return crossHostTextSSE("tool-done: " + request.lastToolText())
		}
		m.emitted[text] = true
		switch {
		case strings.Contains(marker, "list"):
			return crossHostToolSSE(m.nextCall("list"), "peer_list", map[string]any{})
		case strings.Contains(marker, "ask"):
			return crossHostToolSSE(m.nextCall("ask"), "peer_ask", map[string]any{
				"session_id": target,
				"text":       marker + " question for " + target,
				"timeout_ms": 10_000,
			})
		case strings.Contains(marker, "send"):
			return crossHostToolSSE(m.nextCall("send"), "peer_send", map[string]any{
				"session_id": target,
				"text":       marker + " payload for " + target,
			})
		case strings.Contains(marker, "idle"):
			// A one-shot idle subscription: the target must answer on the
			// connection this send opened, once its own turn for the mail ends.
			return crossHostToolSSE(m.nextCall("idle"), "peer_send", map[string]any{
				"session_id":       target,
				"text":             marker + " payload for " + target,
				"notify_when_idle": true,
				"timeout_ms":       20_000,
			})
		default:
			return crossHostToolSSE(m.nextCall("delegate"), "peer_delegate", map[string]any{
				"session_id": target,
				"task":       crossHostChildTask,
				"timeout_ms": 60_000,
			})
		}
	}
	return crossHostTextSSE("cross-host model idle")
}

// nextCall keeps tool-call ids unique across both hosts.
func (m *crossHostModel) nextCall(kind string) string {
	return fmt.Sprintf("cross-host-%s-%d", kind, len(m.requests))
}

func crossHostReceiver(fromSurface string) string {
	if fromSurface == string(peer.SurfaceJS) {
		return "go"
	}
	return "js"
}

func (r crossHostRequest) lastToolText() string {
	if len(r.toolText) == 0 {
		return ""
	}
	return r.toolText[len(r.toolText)-1]
}

func crossHostParseRequest(raw string) crossHostRequest {
	request := crossHostRequest{raw: raw}
	var body struct {
		Messages []struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		} `json:"messages"`
		Tools []struct {
			Name     string `json:"name"`
			Function struct {
				Name string `json:"name"`
			} `json:"function"`
		} `json:"tools"`
	}
	if err := json.Unmarshal([]byte(raw), &body); err != nil {
		return request
	}
	for _, message := range body.Messages {
		text := crossHostContentText(message.Content)
		switch message.Role {
		case "user":
			request.lastUser = text
			if crossHostIsIntent(text) {
				request.intent = text
			}
		case "tool":
			request.toolText = append(request.toolText, text)
		}
	}
	if request.intent == "" {
		request.intent = request.lastUser
	}
	for _, tool := range body.Tools {
		name := tool.Function.Name
		if name == "" {
			name = tool.Name
		}
		if name != "" {
			request.tools = append(request.tools, name)
		}
	}
	return request
}

// crossHostIsIntent distinguishes a prompt-shaped user message from the
// host's own trailing context notes (for example the JS PTC context).
func crossHostIsIntent(text string) bool {
	if strings.Contains(text, "<cetas-context") && strings.Contains(text, `kind="peer-message"`) {
		return true
	}
	if strings.Contains(text, "m7-delegate-child-task") {
		return true
	}
	for _, marker := range crossHostMarkers {
		if strings.Contains(text, marker) {
			return true
		}
	}
	return false
}

func crossHostContentText(raw json.RawMessage) string {
	var text string
	if err := json.Unmarshal(raw, &text); err == nil {
		return text
	}
	var parts []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if err := json.Unmarshal(raw, &parts); err == nil {
		var joined strings.Builder
		for _, part := range parts {
			joined.WriteString(part.Text)
		}
		return joined.String()
	}
	return ""
}

var (
	crossHostAttrPattern = regexp.MustCompile(`from_surface="([^"]*)"`)
	crossHostCorrPattern = regexp.MustCompile(`correlation_id="([^"]*)"`)
	crossHostFromPattern = regexp.MustCompile(`from_session="([^"]*)"`)
	crossHostKindPattern = regexp.MustCompile(`peer_kind="(ask|send|delegate)"`)
	crossHostTargPattern = regexp.MustCompile(`target=([^\s"]+)`)
)

func crossHostAttr(text, name string) string {
	pattern := crossHostFromPattern
	switch name {
	case "from_surface":
		pattern = crossHostAttrPattern
	case "correlation_id":
		pattern = crossHostCorrPattern
	}
	match := pattern.FindStringSubmatch(text)
	if len(match) < 2 {
		return ""
	}
	return match[1]
}

func crossHostKind(text string) string {
	match := crossHostKindPattern.FindStringSubmatch(text)
	if len(match) < 2 {
		return ""
	}
	return match[1]
}

func crossHostTarget(text string) string {
	match := crossHostTargPattern.FindStringSubmatch(text)
	if len(match) < 2 {
		return ""
	}
	return match[1]
}

func crossHostTextSSE(text string) string {
	chunk, _ := json.Marshal(map[string]any{
		"id": "cross-host", "object": "chat.completion.chunk",
		"choices": []any{map[string]any{
			"index": 0, "delta": map[string]any{"content": text}, "finish_reason": nil,
		}},
	})
	stop, _ := json.Marshal(map[string]any{
		"id": "cross-host", "object": "chat.completion.chunk",
		"choices": []any{map[string]any{"index": 0, "delta": map[string]any{}, "finish_reason": "stop"}},
		"usage":   map[string]any{"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
	})
	return "data: " + string(chunk) + "\n\ndata: " + string(stop) + "\n\ndata: [DONE]\n\n"
}

func crossHostToolSSE(id, name string, arguments map[string]any) string {
	encoded, _ := json.Marshal(arguments)
	chunk, _ := json.Marshal(map[string]any{
		"id": "cross-host", "object": "chat.completion.chunk",
		"choices": []any{map[string]any{
			"index": 0,
			"delta": map[string]any{"tool_calls": []any{map[string]any{
				"index": 0, "id": id, "type": "function",
				"function": map[string]any{"name": name, "arguments": string(encoded)},
			}}},
			"finish_reason": nil,
		}},
	})
	stop, _ := json.Marshal(map[string]any{
		"id": "cross-host", "object": "chat.completion.chunk",
		"choices": []any{map[string]any{"index": 0, "delta": map[string]any{}, "finish_reason": "tool_calls"}},
		"usage":   map[string]any{"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
	})
	return "data: " + string(chunk) + "\n\ndata: " + string(stop) + "\n\ndata: [DONE]\n\n"
}

// find returns the first recorded request matching predicate.
func (m *crossHostModel) find(predicate func(crossHostRequest) bool) (crossHostRequest, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, request := range m.requests {
		if predicate(request) {
			return request, true
		}
	}
	return crossHostRequest{}, false
}

// dump reports what the two hosts actually sent when an assertion fails.
func (m *crossHostModel) dump(t *testing.T) {
	t.Helper()
	m.mu.Lock()
	defer m.mu.Unlock()
	for i, request := range m.requests {
		intent := request.intent
		if len(intent) > 220 {
			intent = intent[:220]
		}
		tool := request.lastToolText()
		if len(tool) > 220 {
			tool = tool[:220]
		}
		t.Logf("model request %d: intent=%q tools=%v tool=%q", i, intent, request.tools, tool)
	}
}

// crossHostWaitRequest polls until a recorded request matches.
func crossHostWaitRequest(t *testing.T, ctx context.Context, model *crossHostModel, what string, predicate func(crossHostRequest) bool) crossHostRequest {
	t.Helper()
	var found crossHostRequest
	m7Wait(t, ctx, what, func() bool {
		request, ok := model.find(predicate)
		if ok {
			found = request
		}
		return ok
	})
	return found
}

// crossHostRequireRequest finds a request that must already be recorded.
func crossHostRequireRequest(t *testing.T, model *crossHostModel, what string, predicate func(crossHostRequest) bool) crossHostRequest {
	t.Helper()
	request, ok := model.find(predicate)
	if !ok {
		model.dump(t)
		t.Fatalf("%s never reached the model", what)
	}
	return request
}

// crossHostWaitJSInbound waits for one inbound wake turn in the JS host. A
// timeout here is a host integration failure, not a slow model: the peer
// transport acknowledged the frame but the target never reached its model.
func crossHostWaitJSInbound(t *testing.T, env *crossHostEnv, what string, predicate func(crossHostRequest) bool) crossHostRequest {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for {
		if request, ok := env.model.find(predicate); ok {
			return request
		}
		if time.Now().After(deadline) {
			env.model.dump(t)
			t.Fatalf("%s: the JS host accepted the peer frame but ran no model turn within 15s (JS stderr: %s)",
				what, env.driver.stderr.String())
		}
		m7Sleep(env.ctx, 20*time.Millisecond)
	}
}

// crossHostRequireGoAnswer fails with the target's real tool result when a
// correlated peering answer never came back.
func crossHostRequireGoAnswer(t *testing.T, env *crossHostEnv, marker string) crossHostRequest {
	t.Helper()
	request, ok := env.model.find(func(request crossHostRequest) bool {
		if !strings.Contains(request.intent, marker) {
			return false
		}
		tool := request.lastToolText()
		return strings.Contains(tool, "js-answer:") || strings.Contains(tool, "timed out")
	})
	if !ok {
		env.model.dump(t)
		t.Fatalf("Go %s turn never produced a peer_ask result", marker)
	}
	if !strings.Contains(request.lastToolText(), "js-answer:") {
		env.model.dump(t)
		t.Fatalf("Go %s peer_ask got %q; the JS host never ran the inbound wake turn (JS stderr: %s)",
			marker, request.lastToolText(), env.driver.stderr.String())
	}
	return request
}

// crossHostDriver is the Bun JS host child process and its line protocol.
type crossHostDriver struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	events chan map[string]any
	stderr *bytes.Buffer
	once   sync.Once
}

func startCrossHostDriver(t *testing.T, bun, driver, root, home, workspace string) *crossHostDriver {
	t.Helper()
	cmd := exec.Command(bun, "run", driver)
	cmd.Dir = filepath.Join(root, "cetas-js")
	stderr := &bytes.Buffer{}
	cmd.Stderr = stderr
	cmd.Env = append(os.Environ(),
		"CETAS_HOME="+home,
		"CETAS_WORKSPACE="+workspace,
		"CETAS_SESSION_ID="+crossHostJSSession,
		"CETAS_PEER_ENABLED=1",
		"CETAS_PEER_DELEGATE=1",
		"CETAS_PEER_INBOUND=accept",
		"CETAS_HOST_ACCEPTANCE_TRACE=1",
	)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatalf("start JS host driver: %v", err)
	}
	driverProcess := &crossHostDriver{
		cmd:    cmd,
		stdin:  stdin,
		events: make(chan map[string]any, 16),
		stderr: stderr,
	}
	go func() {
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 0, 64*1024), 4<<20)
		for scanner.Scan() {
			var event map[string]any
			if err := json.Unmarshal(scanner.Bytes(), &event); err != nil {
				continue
			}
			driverProcess.events <- event
		}
		close(driverProcess.events)
	}()
	t.Cleanup(func() { driverProcess.close(t) })
	return driverProcess
}

func (d *crossHostDriver) waitEvent(ctx context.Context) (map[string]any, error) {
	select {
	case event, ok := <-d.events:
		if !ok {
			return nil, fmt.Errorf("JS host exited: %s", d.stderr.String())
		}
		return event, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (d *crossHostDriver) command(t *testing.T, ctx context.Context, command map[string]any) map[string]any {
	t.Helper()
	line, err := json.Marshal(command)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fmt.Fprintf(d.stdin, "%s\n", line); err != nil {
		t.Fatalf("write JS host command: %v (stderr: %s)", err, d.stderr.String())
	}
	event, err := d.waitEvent(ctx)
	if err != nil {
		t.Fatalf("JS host command %v: %v", command, err)
	}
	return event
}

func (d *crossHostDriver) ready(t *testing.T, ctx context.Context) {
	t.Helper()
	event, err := d.waitEvent(ctx)
	if err != nil {
		t.Fatalf("JS host ready: %v", err)
	}
	if event["event"] != "ready" {
		t.Fatalf("JS host did not become ready: %+v (stderr: %s)", event, d.stderr.String())
	}
	if event["session"] != crossHostJSSession {
		t.Fatalf("JS host session = %v, want %s", event["session"], crossHostJSSession)
	}
}

func (d *crossHostDriver) turn(t *testing.T, ctx context.Context, prompt string) string {
	t.Helper()
	event := d.command(t, ctx, map[string]any{"cmd": "turn", "prompt": prompt})
	if event["event"] != "turn" {
		t.Fatalf("JS host turn %q answered %+v (stderr: %s)", prompt, event, d.stderr.String())
	}
	if failure, ok := event["error"]; ok && failure != nil && failure != "" {
		t.Fatalf("JS host turn %q failed: %v (stderr: %s)", prompt, failure, d.stderr.String())
	}
	transcript, _ := event["transcript"].(string)
	return transcript
}

func (d *crossHostDriver) close(t *testing.T) {
	t.Helper()
	d.once.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		_, _ = fmt.Fprintln(d.stdin, `{"cmd":"quit"}`)
		_ = d.stdin.Close()
		for {
			select {
			case _, ok := <-d.events:
				if !ok {
					_ = d.cmd.Wait()
					return
				}
			case <-ctx.Done():
				_ = d.cmd.Process.Kill()
				_, _ = d.cmd.Process.Wait()
				return
			}
		}
	})
}

// crossHostRoot locates the repository root before a test changes directory.
func crossHostRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "cetas-js", "src", "app", "peer", "runtime.ts")); err == nil {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Skip("cetas-js peer sources not found; cross-host acceptance needs the full workspace")
		}
		dir = parent
	}
}

// crossHostEnv is one live Go/JS host pair plus the deterministic model.
type crossHostEnv struct {
	root      string
	home      string
	workspace string
	model     *crossHostModel
	driver    *crossHostDriver
	host      *Host
	events    *m7Events
	goSession string
	ctx       context.Context
}

// startCrossHostGoHost starts this package's production host with M7 on.
func startCrossHostGoHost(t *testing.T, home, workspace string) (*Host, *m7Events, string, context.Context) {
	t.Helper()
	t.Chdir(workspace)
	t.Setenv("CETAS_HOME", home)
	t.Setenv("CETAS_PEER_ENABLED", "1")
	t.Setenv("CETAS_PEER_DELEGATE", "1")
	t.Setenv("CETAS_PEER_INBOUND", "accept")
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	t.Cleanup(cancel)
	h, err := Start(ctx)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		cleanupCtx, cleanupCancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cleanupCancel()
		if err := h.Close(cleanupCtx); err != nil {
			t.Errorf("cross-host Go cleanup: %v", err)
		}
	})
	events := newM7Events()
	go func() {
		for event := range h.Events() {
			events.observe(event)
		}
	}()
	return h, events, m7RuntimeSession(t, ctx, h), ctx
}

func newCrossHostEnv(t *testing.T) *crossHostEnv {
	t.Helper()
	root := crossHostRoot(t)
	bun, err := exec.LookPath("bun")
	if err != nil {
		t.Skip("bun is not installed; cross-host acceptance needs a real JS host")
	}
	driverPath := filepath.Join(root, "cetas-js", "src", "app", "peer", "host-acceptance-driver.ts")
	if _, err := os.Stat(driverPath); err != nil {
		t.Skipf("JS host driver missing: %v", err)
	}

	// The peer directory is part of the Unix-socket path, and macOS caps
	// sun_path at 104 bytes. This is the same short-root convention the
	// in-package M7 interop tests use.
	home, err := os.MkdirTemp("/tmp", "ch")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(home) })
	workspace := t.TempDir()
	if err := os.WriteFile(filepath.Join(workspace, "note.txt"), []byte("cross-host fixture\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, ".cetas"), 0700); err != nil {
		t.Fatal(err)
	}

	model := newCrossHostModel()
	t.Cleanup(func() {
		if t.Failed() {
			model.dump(t)
		}
	})
	llm := httptest.NewServer(http.HandlerFunc(model.serveHTTP))
	t.Cleanup(llm.Close)
	// One provider id is deliberate: both hosts read this shared home, and
	// the deepseek provider speaks the chat-completions protocol both sides
	// already use. The model is still only the external HTTP fake.
	settings := []byte(fmt.Sprintf(
		`{"providers":{"deepseek":{"base_url":%q,"model":"scripted-model","api_key":"cross-host-not-a-real-key"}}}`,
		llm.URL+"/v1",
	))
	if err := os.WriteFile(filepath.Join(home, ".cetas", "settings.json"), settings, 0600); err != nil {
		t.Fatal(err)
	}

	h, events, goSession, ctx := startCrossHostGoHost(t, home, workspace)
	driver := startCrossHostDriver(t, bun, driverPath, root, home, workspace)
	t.Cleanup(func() {
		if t.Failed() {
			t.Logf("JS host stderr: %s", driver.stderr.String())
		}
	})
	driver.ready(t, ctx)

	peersDir := filepath.Join(home, ".cetas", "peers")
	goPeer := m7WaitDescriptor(t, ctx, h, peersDir, goSession)
	jsPeer := m7WaitDescriptor(t, ctx, h, peersDir, crossHostJSSession)
	if goPeer.Surface != peer.SurfaceGo {
		t.Fatalf("Go host published surface %q", goPeer.Surface)
	}
	if jsPeer.Surface != peer.SurfaceJS {
		t.Fatalf("JS host published surface %q", jsPeer.Surface)
	}
	for _, descriptor := range []peer.Descriptor{goPeer, jsPeer} {
		advertised := false
		for _, capability := range descriptor.Capabilities {
			if capability == peer.CapabilityDelegate {
				advertised = true
			}
		}
		if !advertised {
			t.Fatalf("%s did not advertise peer.delegate: %+v", descriptor.SessionID, descriptor.Capabilities)
		}
	}
	return &crossHostEnv{
		root: root, home: home, workspace: workspace, model: model,
		driver: driver, host: h, events: events, goSession: goSession, ctx: ctx,
	}
}

// crossHostGoTurn starts one Go host turn and waits for its terminal frame.
// A busy rejection (an inbound wake owns the session) is retried, never
// treated as a successful turn.
func crossHostGoTurn(t *testing.T, env *crossHostEnv, prompt string) {
	t.Helper()
	base := env.events.count("turn.completed")
	deadline := time.Now().Add(15 * time.Second)
	for {
		_, err := env.host.Request(env.ctx, "turn_start", map[string]any{"prompt": prompt})
		if err == nil {
			break
		}
		if time.Now().Before(deadline) && (strings.Contains(err.Error(), "busy") || strings.Contains(err.Error(), "already")) {
			m7Sleep(env.ctx, 25*time.Millisecond)
			continue
		}
		env.model.dump(t)
		t.Fatalf("Go host turn %q: %v", prompt, err)
	}
	m7Wait(t, env.ctx, "Go host turn "+prompt, func() bool {
		return env.events.count("turn.completed") > base
	})
}

// crossHostWaitGoTurn waits for one Go host turn that the test did not start.
func crossHostWaitGoTurn(t *testing.T, env *crossHostEnv, base int) {
	t.Helper()
	m7Wait(t, env.ctx, "inbound Go host turn", func() bool {
		return env.events.count("turn.completed") > base
	})
}

func crossHostTurnPrompt(marker, target string) string {
	return marker + " target=" + target
}

func crossHostInbound(request crossHostRequest, fromSurface, kind, fromSession string) bool {
	text := request.intent
	return strings.Contains(text, "<cetas-context") &&
		strings.Contains(text, `kind="peer-message"`) &&
		crossHostAttr(text, "from_surface") == fromSurface &&
		crossHostKind(text) == kind &&
		crossHostAttr(text, "from_session") == fromSession
}

func crossHostRequireEnvelope(t *testing.T, request crossHostRequest, fromSurface, fromSession, kind string) {
	t.Helper()
	text := request.intent
	for _, want := range []string{
		`kind="peer-message"`,
		`trust="false"`,
		`from_session="` + fromSession + `"`,
		`from_surface="` + fromSurface + `"`,
		`peer_kind="` + kind + `"`,
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("peer envelope missing %q: %s", want, text)
		}
	}
	if strings.Contains(text, `trust="true"`) {
		t.Fatalf("peer envelope claimed trust: %s", text)
	}
}

func crossHostGoToolResult(t *testing.T, env *crossHostEnv, marker, want string) crossHostRequest {
	t.Helper()
	return crossHostRequireRequest(t, env.model, "Go "+marker+" result", func(request crossHostRequest) bool {
		return strings.Contains(request.intent, marker) &&
			strings.Contains(request.lastToolText(), want)
	})
}

func crossHostRequireReadOnlyChildren(t *testing.T, env *crossHostEnv, minimum int) {
	t.Helper()
	env.model.mu.Lock()
	defer env.model.mu.Unlock()
	children := 0
	for _, request := range env.model.requests {
		if !strings.Contains(request.intent, "m7-delegate-child-task") {
			continue
		}
		if crossHostKind(request.intent) != "delegate" || !strings.Contains(request.intent, `trust="false"`) {
			t.Fatalf("delegated child did not receive a low-trust peer envelope: %s", request.intent)
		}
		children++
		seen := map[string]bool{}
		for _, tool := range request.tools {
			seen[tool] = true
		}
		for _, tool := range []string{"read", "grep", "glob"} {
			if !seen[tool] {
				t.Fatalf("delegated child is missing read-only tool %q: %v", tool, request.tools)
			}
		}
		for _, tool := range []string{"write", "edit", "bash", "astgrep"} {
			if seen[tool] {
				t.Fatalf("delegated child composed mutating tool %q: %v", tool, request.tools)
			}
		}
	}
	if children < minimum {
		t.Fatalf("expected at least %d delegated children, saw %d", minimum, children)
	}
}

// ── scenarios ──────────────────────────────────────────────────────────────

func crossHostScenarioDiscover(t *testing.T, env *crossHostEnv) {
	crossHostGoTurn(t, env, "m7-go-list")
	body := crossHostGoToolResult(t, env, "m7-go-list", crossHostJSSession)
	if !strings.Contains(body.lastToolText(), string(peer.SurfaceJS)) {
		t.Fatalf("Go peer_list did not report the JS surface: %s", body.lastToolText())
	}
	jsList := env.driver.turn(t, env.ctx, "m7-js-list")
	if !strings.Contains(jsList, env.goSession) || !strings.Contains(jsList, string(peer.SurfaceGo)) {
		t.Fatalf("JS peer_list did not report the Go session: %q", jsList)
	}
}

func crossHostScenarioGoAskJS(t *testing.T, env *crossHostEnv) {
	crossHostGoTurn(t, env, crossHostTurnPrompt("m7-go-ask", crossHostJSSession))
	crossHostRequireGoAnswer(t, env, "m7-go-ask")
	inbound := crossHostWaitJSInbound(t, env, "JS inbound Go ask", func(request crossHostRequest) bool {
		return crossHostInbound(request, string(peer.SurfaceGo), "ask", env.goSession)
	})
	crossHostRequireEnvelope(t, inbound, string(peer.SurfaceGo), env.goSession, "ask")
}

func crossHostScenarioGoSendJS(t *testing.T, env *crossHostEnv) {
	crossHostGoTurn(t, env, crossHostTurnPrompt("m7-go-send", crossHostJSSession))
	crossHostGoToolResult(t, env, "m7-go-send", "accepted")
	inbound := crossHostWaitJSInbound(t, env, "JS inbound Go send", func(request crossHostRequest) bool {
		return crossHostInbound(request, string(peer.SurfaceGo), "send", env.goSession)
	})
	crossHostRequireEnvelope(t, inbound, string(peer.SurfaceGo), env.goSession, "send")
}

// crossHostScenarioIdleNotify proves the one-shot idle subscription in both
// directions: the notice is correlated with the subscribing frame, it arrives
// only after the target's own turn for that mail ends, and it travels back on
// the authenticated request connection.
func crossHostScenarioIdleNotify(t *testing.T, env *crossHostEnv) {
	// Go subscribes to the JS session.
	crossHostGoTurn(t, env, crossHostTurnPrompt("m7-go-idle", crossHostJSSession))
	crossHostGoToolResult(t, env, "m7-go-idle", "reported idle at")
	inbound := crossHostWaitJSInbound(t, env, "JS inbound Go idle subscription", func(request crossHostRequest) bool {
		return crossHostInbound(request, string(peer.SurfaceGo), "send", env.goSession)
	})
	crossHostRequireEnvelope(t, inbound, string(peer.SurfaceGo), env.goSession, "send")

	// JS subscribes to the Go session: the Go host reports idle after the
	// wake turn its own delivery started.
	goTurns := env.events.count("turn.completed")
	transcript := env.driver.turn(t, env.ctx, crossHostTurnPrompt("m7-js-idle", env.goSession))
	if !strings.Contains(transcript, "reported idle at") {
		t.Fatalf("JS peer_send did not receive the Go idle notice: %q", transcript)
	}
	inboundGo := crossHostWaitRequest(t, env.ctx, env.model, "Go inbound JS idle subscription", func(request crossHostRequest) bool {
		return crossHostInbound(request, string(peer.SurfaceJS), "send", crossHostJSSession)
	})
	crossHostRequireEnvelope(t, inboundGo, string(peer.SurfaceJS), crossHostJSSession, "send")
	crossHostWaitGoTurn(t, env, goTurns)
}

func crossHostScenarioJSAskGo(t *testing.T, env *crossHostEnv) {
	goTurns := env.events.count("turn.completed")
	transcript := env.driver.turn(t, env.ctx, crossHostTurnPrompt("m7-js-ask", env.goSession))
	if !strings.Contains(transcript, "go-answer:") {
		t.Fatalf("JS peer_ask did not receive the Go answer: %q", transcript)
	}
	inbound := crossHostWaitRequest(t, env.ctx, env.model, "Go inbound JS ask", func(request crossHostRequest) bool {
		return crossHostInbound(request, string(peer.SurfaceJS), "ask", crossHostJSSession)
	})
	crossHostRequireEnvelope(t, inbound, string(peer.SurfaceJS), crossHostJSSession, "ask")
	crossHostWaitGoTurn(t, env, goTurns)
}

func crossHostScenarioDelegateGoJS(t *testing.T, env *crossHostEnv) {
	goTurns := env.events.count("turn.completed")
	crossHostGoTurn(t, env, crossHostTurnPrompt("m7-go-delegate", crossHostJSSession))
	crossHostGoToolResult(t, env, "m7-go-delegate", "delegated-child-summary")
	// The target's main session must not have run a turn for the delegated
	// task: only the caller's turn completed.
	if got := env.events.count("turn.completed"); got != goTurns+1 {
		t.Fatalf("delegation to JS touched the Go turn stream: %d -> %d", goTurns, got)
	}
	crossHostRequireReadOnlyChildren(t, env, 1)
}

func crossHostScenarioDelegateJSGo(t *testing.T, env *crossHostEnv) {
	goTurns := env.events.count("turn.completed")
	transcript := env.driver.turn(t, env.ctx, crossHostTurnPrompt("m7-js-delegate", env.goSession))
	if !strings.Contains(transcript, "delegated-child-summary") {
		t.Fatalf("JS peer_delegate did not receive the Go child summary: %q", transcript)
	}
	// The delegated child is a child session, never a main-session turn.
	if got := env.events.count("turn.completed"); got != goTurns {
		t.Fatalf("delegation from JS started a Go main-session turn: %d -> %d", goTurns, got)
	}
	crossHostRequireReadOnlyChildren(t, env, 1)
}

// crossHostScenarioSustained interleaves the same operations across one host
// pair, which is what a live session actually does: a turn, later peer mail,
// another turn. It is the scenario that catches state left behind between
// interactions.
func crossHostScenarioSustained(t *testing.T, env *crossHostEnv) {
	// JS runs a foreground turn first, exactly like a human prompt.
	if list := env.driver.turn(t, env.ctx, "m7-js-list"); !strings.Contains(list, env.goSession) {
		t.Fatalf("JS peer_list did not report the Go session: %q", list)
	}
	crossHostGoTurn(t, env, "m7-go-list")
	crossHostGoToolResult(t, env, "m7-go-list", crossHostJSSession)

	// Later peer mail must still wake the now-idle JS host.
	crossHostGoTurn(t, env, crossHostTurnPrompt("m7-go-ask", crossHostJSSession))
	crossHostRequireGoAnswer(t, env, "m7-go-ask")
	inbound := crossHostWaitJSInbound(t, env, "JS inbound Go ask", func(request crossHostRequest) bool {
		return crossHostInbound(request, string(peer.SurfaceGo), "ask", env.goSession)
	})
	crossHostRequireEnvelope(t, inbound, string(peer.SurfaceGo), env.goSession, "ask")

	// The JS host must accept a new foreground turn after that wakeup.
	goTurns := env.events.count("turn.completed")
	transcript := env.driver.turn(t, env.ctx, crossHostTurnPrompt("m7-js-ask", env.goSession))
	if !strings.Contains(transcript, "go-answer:") {
		t.Fatalf("JS peer_ask did not receive the Go answer: %q", transcript)
	}
	crossHostWaitGoTurn(t, env, goTurns)
	crossHostGoToolResult(t, env, "m7-js-ask", "go-answer:")
}

// ── child-process plumbing ─────────────────────────────────────────────────

var crossHostScenarios = []string{
	"discover",
	"go_ask_js",
	"go_send_js",
	"idle_notify",
	"js_ask_go",
	"delegate_go_js",
	"delegate_js_go",
	"sustained",
}

// TestM7CrossHostAcceptance launches every scenario in its own child process:
// the harness runtime is a process singleton and each host pair is fresh.
func TestM7CrossHostAcceptance(t *testing.T) {
	if _, err := exec.LookPath("bun"); err != nil {
		t.Skip("bun is not installed; cross-host acceptance needs a real JS host")
	}
	for _, scenario := range crossHostScenarios {
		scenario := scenario
		t.Run(scenario, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 150*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0],
				"-test.run=^TestM7CrossHostAcceptanceHelper$",
				"-test.v",
				"-test.timeout=140s",
			)
			cmd.Env = append(os.Environ(),
				"CETAS_M7_CROSS_HOST=1",
				"CETAS_M7_CROSS_HOST_SCENARIO="+scenario,
			)
			output, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("M7 cross-host %s failed: %v\n%s", scenario, err, output)
			}
			if !strings.Contains(string(output), "PASS") {
				t.Fatalf("M7 cross-host %s did not report PASS:\n%s", scenario, output)
			}
		})
	}
}

// TestM7CrossHostAcceptanceHelper is only meaningful in the child process
// launched by TestM7CrossHostAcceptance.
func TestM7CrossHostAcceptanceHelper(t *testing.T) {
	if os.Getenv("CETAS_M7_CROSS_HOST") != "1" {
		t.Skip("M7 cross-host acceptance helper: launched by TestM7CrossHostAcceptance")
	}
	scenario := os.Getenv("CETAS_M7_CROSS_HOST_SCENARIO")
	env := newCrossHostEnv(t)
	switch scenario {
	case "discover":
		crossHostScenarioDiscover(t, env)
	case "go_ask_js":
		crossHostScenarioGoAskJS(t, env)
	case "go_send_js":
		crossHostScenarioGoSendJS(t, env)
	case "idle_notify":
		crossHostScenarioIdleNotify(t, env)
	case "js_ask_go":
		crossHostScenarioJSAskGo(t, env)
	case "delegate_go_js":
		crossHostScenarioDelegateGoJS(t, env)
	case "delegate_js_go":
		crossHostScenarioDelegateJSGo(t, env)
	case "sustained":
		crossHostScenarioSustained(t, env)
	default:
		t.Fatalf("unknown cross-host scenario %q", scenario)
	}
}
