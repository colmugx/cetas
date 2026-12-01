//go:build linux || darwin

package harness

// M7 acceptance through the real Go terminal.
//
// The MoonBit runtime is a process singleton, so each scenario runs in its own
// re-exec of the test binary. Inside that process this drives nothing but the
// production path: `Start` composes the real ConsoleRuntime, the real peer
// registry/socket, and a real second peer session sends frames over Unix
// sockets. The model is an in-process HTTP fake, exactly like
// `TestNativeHarnessHost`; no peer, console, or harness component is mocked.
//
// Covered:
//   - opt-in: without CETAS_PEER_ENABLED=1 there are no peer tools and no
//     `~/.cetas/peers` entry;
//   - idle delivery wakes one turn, busy delivery queues until the running turn
//     ends and never interrupts it;
//   - delegated tasks run one bounded read-only child and leave the main
//     session transcript alone;
//   - the automatic wakeup budget stops after eight turns and a human turn
//     resets it so parked mail is finally delivered.

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/colmugx/cetas/cetas-go/internal/peer"
)

const (
	m7DelegateTask = "m7-delegate-fixture: summarize the workspace read-only"
	m7DelegateOut  = "delegated summary: read-only fixture, no writes"
)

// m7Model is the in-process model endpoint. It records every request body so
// the assertions can name exactly what the Agent sent, and it can hold one
// response open to keep a human turn busy while a peer message arrives.
type m7Model struct {
	mu          sync.Mutex
	bodies      []string
	holdStarted chan struct{}
	releaseHold chan struct{}
	releaseOnce sync.Once
	// Mid-turn injection fixture: one held first step that answers with a tool
	// call, so the turn has a second step the injected mail can ride.
	injectStarted chan struct{}
	releaseInject chan struct{}
	injectOnce    sync.Once
	injectSteps   int
}

func newM7Model() *m7Model {
	return &m7Model{
		holdStarted:   make(chan struct{}, 1),
		releaseHold:   make(chan struct{}),
		injectStarted: make(chan struct{}, 1),
		releaseInject: make(chan struct{}),
	}
}

// releaseInjection unblocks the mid-turn fixture's first step.
func (m *m7Model) releaseInjection() {
	m.injectOnce.Do(func() { close(m.releaseInject) })
}

// release unblocks a held model request. It is idempotent because both the
// test body and cleanup may call it.
func (m *m7Model) release() {
	m.releaseOnce.Do(func() { close(m.releaseHold) })
}

func (m *m7Model) record(body string) {
	m.mu.Lock()
	m.bodies = append(m.bodies, body)
	m.mu.Unlock()
}

func (m *m7Model) count(marker string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	n := 0
	for _, body := range m.bodies {
		if strings.Contains(m7Prompt(body), marker) {
			n++
		}
	}
	return n
}

func (m *m7Model) find(marker string) (string, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, body := range m.bodies {
		if strings.Contains(m7Prompt(body), marker) {
			return body, true
		}
	}
	return "", false
}

func (m *m7Model) findUser(marker string) (string, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, body := range m.bodies {
		for _, text := range m7UserMessages(body) {
			if strings.Contains(text, marker) {
				return body, true
			}
		}
	}
	return "", false
}

// m7Prompt returns the last user message of one chat-completions body. Early
// turns remain in the conversation history, so a raw substring search would
// count every later request as another delivery of the same peer message.
func m7Prompt(body string) string {
	messages := m7UserMessages(body)
	if len(messages) == 0 {
		return ""
	}
	return messages[len(messages)-1]
}

func m7UserMessages(body string) []string {
	var request struct {
		Messages []struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		} `json:"messages"`
	}
	if err := json.Unmarshal([]byte(body), &request); err != nil {
		return nil
	}
	texts := make([]string, 0, 2)
	for _, message := range request.Messages {
		if message.Role != "user" {
			continue
		}
		var text string
		if err := json.Unmarshal(message.Content, &text); err == nil {
			texts = append(texts, text)
			continue
		}
		var parts []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if err := json.Unmarshal(message.Content, &parts); err == nil {
			var joined strings.Builder
			for _, part := range parts {
				joined.WriteString(part.Text)
			}
			texts = append(texts, joined.String())
		}
	}
	return texts
}

func (m *m7Model) serveHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/v1/chat/completions" {
		http.NotFound(w, r)
		return
	}
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	body := string(raw)
	m.record(body)
	// The busy fixture is deliberately answered only after the test has seen
	// the running turn and a queued peer message behind it.
	if strings.Contains(body, "m7-busy-hold") {
		select {
		case m.holdStarted <- struct{}{}:
		default:
		}
		select {
		case <-m.releaseHold:
		case <-r.Context().Done():
			return
		}
		m.writeText(w, "busy hold released")
		return
	}
	// Mid-turn injection fixture: the first step answers with a tool call, so
	// the turn keeps going and a peer envelope injected while it ran has a
	// step boundary to land on.
	if strings.Contains(body, "m7-inject-hold") {
		m.mu.Lock()
		m.injectSteps++
		step := m.injectSteps
		m.mu.Unlock()
		if step == 1 {
			select {
			case m.injectStarted <- struct{}{}:
			default:
			}
			select {
			case <-m.releaseInject:
			case <-r.Context().Done():
				return
			}
			m.writeToolCall(w, "m7-inject-call", "peer_list", map[string]any{})
			return
		}
		m.writeText(w, "mid-turn step continued")
		return
	}
	text := "Hello from Cetas"
	switch {
	case strings.Contains(body, m7DelegateTask):
		text = m7DelegateOut
	case strings.Contains(body, "peer-message"):
		text = "peer message acknowledged"
	}
	m.writeText(w, text)
}

// writeToolCall streams one function tool call, ending the step on
// `tool_calls` so the turn continues with the tool result.
func (m *m7Model) writeToolCall(w http.ResponseWriter, id, name string, arguments map[string]any) {
	encoded, _ := json.Marshal(arguments)
	chunks := []string{
		`{"id":"mock","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":` +
			jsonString(id) + `,"type":"function","function":{"name":` + jsonString(name) +
			`,"arguments":` + jsonString(string(encoded)) + `}}]},"finish_reason":null}]}`,
		`{"id":"mock","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}`,
		`[DONE]`,
	}
	w.Header().Set("Content-Type", "text/event-stream")
	for _, chunk := range chunks {
		_, _ = io.WriteString(w, "data: "+chunk+"\n\n")
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
	}
}

func (m *m7Model) writeText(w http.ResponseWriter, text string) {
	chunks := []string{
		`{"id":"mock","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":` + jsonString(text) + `},"finish_reason":null}]}`,
		`{"id":"mock","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}`,
		`[DONE]`,
	}
	w.Header().Set("Content-Type", "text/event-stream")
	for _, chunk := range chunks {
		_, _ = io.WriteString(w, "data: "+chunk+"\n\n")
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
	}
}

func jsonString(text string) string {
	raw, _ := json.Marshal(text)
	return string(raw)
}

// m7Events counts EventHub frame types without ever blocking the pump.
type m7Events struct {
	mu     sync.Mutex
	counts map[string]int
}

func newM7Events() *m7Events {
	return &m7Events{counts: map[string]int{}}
}

func (e *m7Events) observe(event Event) {
	e.mu.Lock()
	e.counts[event.Type]++
	e.mu.Unlock()
}

func (e *m7Events) count(kind string) int {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.counts[kind]
}

func m7Wait(t *testing.T, ctx context.Context, what string, predicate func() bool) {
	t.Helper()
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for {
		if predicate() {
			return
		}
		select {
		case <-ctx.Done():
			t.Fatalf("timed out waiting for %s: %v", what, ctx.Err())
		case <-ticker.C:
		}
	}
}

func startM7Host(t *testing.T, enabled, delegate bool, inbound string) (*Host, *m7Model, *m7Events, string, string, context.Context) {
	t.Helper()
	home, err := os.MkdirTemp("", "cm7")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(home) })
	cwd := t.TempDir()
	t.Chdir(cwd)
	if err := os.MkdirAll(filepath.Join(home, ".cetas"), 0700); err != nil {
		t.Fatal(err)
	}
	model := newM7Model()
	llm := httptest.NewServer(http.HandlerFunc(model.serveHTTP))
	t.Cleanup(llm.Close)
	settings := []byte(fmt.Sprintf(
		`{"providers":{"cetas-go-ci":{"base_url":%q,"model":"cetas-go-m7-test","api_key":"not-a-real-key"}}}`,
		llm.URL+"/v1",
	))
	if err := os.WriteFile(filepath.Join(home, ".cetas", "settings.json"), settings, 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CETAS_HOME", home)
	if enabled {
		t.Setenv("CETAS_PEER_ENABLED", "1")
	} else {
		t.Setenv("CETAS_PEER_ENABLED", "0")
	}
	if delegate {
		t.Setenv("CETAS_PEER_DELEGATE", "1")
	} else {
		t.Setenv("CETAS_PEER_DELEGATE", "0")
	}
	t.Setenv("CETAS_PEER_INBOUND", inbound)
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	t.Cleanup(cancel)
	h, err := Start(ctx)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		cleanupCtx, cleanupCancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cleanupCancel()
		if err := h.Close(cleanupCtx); err != nil {
			t.Errorf("M7 harness cleanup: %v", err)
		}
	})
	// Release a held model response before Close drains the turn it belongs
	// to; otherwise a failed assertion could deadlock cleanup.
	t.Cleanup(model.release)
	events := newM7Events()
	go func() {
		for event := range h.Events() {
			events.observe(event)
		}
	}()
	return h, model, events, home, cwd, ctx
}

func m7RuntimeSession(t *testing.T, ctx context.Context, h *Host) string {
	t.Helper()
	payload, err := h.Request(ctx, "runtime_state", map[string]any{})
	if err != nil {
		t.Fatalf("runtime_state: %v", err)
	}
	var state struct {
		SessionID string `json:"session_id"`
	}
	if err := json.Unmarshal(payload, &state); err != nil || state.SessionID == "" {
		t.Fatalf("runtime_state has no session: %s: %v", payload, err)
	}
	return state.SessionID
}

func m7PeerState(h *Host) string {
	h.peer.mu.Lock()
	state := fmt.Sprintf("session=%q service=%v home=%q queue=%d autoTurns=%d waking=%v busy=%v",
		h.peer.sessionID, h.peer.service != nil, h.peer.home, len(h.peer.queue),
		h.peer.autoTurns, h.peer.waking, h.peer.busy)
	h.peer.mu.Unlock()
	select {
	case err := <-h.Errors():
		state += fmt.Sprintf(" harnessError=%v", err)
	default:
	}
	return state
}

func m7WaitDescriptor(t *testing.T, ctx context.Context, h *Host, dir, session string) peer.Descriptor {
	t.Helper()
	var lastErr error
	deadline := time.Now().Add(10 * time.Second)
	for {
		descriptor, err := peer.NewRegistry(dir).Inspect(ctx, session, "")
		if err == nil {
			return descriptor
		}
		lastErr = err
		if time.Now().After(deadline) {
			entries, _ := os.ReadDir(dir)
			t.Fatalf("peer descriptor %s never appeared in %s: last=%v entries=%v state={%s}",
				session, dir, lastErr, m7EntryNames(entries), m7PeerState(h))
		}
		m7Sleep(ctx, 20*time.Millisecond)
	}
}

func m7EntryNames(entries []os.DirEntry) []string {
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	return names
}

func m7Sleep(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}

func m7StartSender(t *testing.T, dir, cwd string) *peer.Service {
	t.Helper()
	sender, err := peer.Start(peer.Config{
		Dir:            dir,
		SessionID:      "cetas-m7-sender-0",
		Surface:        peer.SurfaceJS,
		Cwd:            cwd,
		Model:          "test/model",
		PermissionMode: "workspace_write",
		Deliver:        func(context.Context, peer.Message, string) bool { return true },
	})
	if err != nil {
		t.Fatalf("start sender peer: %v", err)
	}
	t.Cleanup(func() { _ = sender.Close() })
	return sender
}

func m7Send(t *testing.T, ctx context.Context, sender *peer.Service, target peer.Descriptor, id, text string) {
	t.Helper()
	ack, err := sender.Send(ctx, target, id, text)
	if err != nil {
		t.Fatalf("peer_send %s: %v", id, err)
	}
	if ack.Status != peer.AckAccepted {
		t.Fatalf("peer_send %s was not accepted: %+v", id, ack)
	}
}

func m7RequireEnvelope(t *testing.T, body, fromSession string) {
	t.Helper()
	for _, want := range []string{"peer-message", `trust=\"false\"`, fromSession} {
		if !strings.Contains(body, want) {
			t.Fatalf("peer envelope missing %q: %s", want, body)
		}
	}
}

func m7ToolNames(t *testing.T, body string) []string {
	t.Helper()
	var request struct {
		Tools []struct {
			Name     string `json:"name"`
			Function struct {
				Name string `json:"name"`
			} `json:"function"`
		} `json:"tools"`
	}
	if err := json.Unmarshal([]byte(body), &request); err != nil {
		t.Fatalf("delegate request is not JSON: %v", err)
	}
	names := make([]string, 0, len(request.Tools))
	for _, tool := range request.Tools {
		name := tool.Function.Name
		if name == "" {
			name = tool.Name
		}
		if name != "" {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	return names
}

// TestM7GoHostAcceptance launches each real-host scenario in its own process.
func TestM7GoHostAcceptance(t *testing.T) {
	for _, scenario := range []string{"off", "full", "hold", "inject"} {
		scenario := scenario
		t.Run(scenario, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 150*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0],
				"-test.run=^TestM7HostAcceptanceHelper$",
				"-test.v",
				"-test.timeout=150s",
			)
			cmd.Env = append(os.Environ(), "CETAS_M7_SCENARIO="+scenario)
			output, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("M7 %s acceptance failed: %v\n%s", scenario, err, output)
			}
		})
	}
}

// TestM7HostAcceptanceHelper is only meaningful in the child process launched
// by TestM7GoHostAcceptance.
func TestM7HostAcceptanceHelper(t *testing.T) {
	scenario := os.Getenv("CETAS_M7_SCENARIO")
	if scenario == "" {
		t.Skip("M7 acceptance helper: launched by TestM7GoHostAcceptance")
	}
	switch scenario {
	case "off":
		runM7OptOut(t)
	case "full":
		runM7Full(t)
	case "hold":
		runM7Hold(t)
	case "inject":
		runM7Inject(t)
	default:
		t.Fatalf("unknown M7 acceptance scenario %q", scenario)
	}
}

func runM7OptOut(t *testing.T) {
	h, _, _, home, _, ctx := startM7Host(t, false, false, "")
	catalog, err := h.Request(ctx, "extensions", map[string]any{})
	if err != nil {
		t.Fatalf("extensions: %v", err)
	}
	for _, tool := range []string{"peer_list", "peer_send", "peer_delegate"} {
		if strings.Contains(string(catalog), tool) {
			t.Fatalf("peer tool %s was composed without CETAS_PEER_ENABLED=1: %s", tool, catalog)
		}
	}
	entries, err := os.ReadDir(filepath.Join(home, ".cetas", "peers"))
	if err == nil && len(entries) != 0 {
		t.Fatalf("peer registry was populated without opt-in: %v", entries)
	}
	if err != nil && !os.IsNotExist(err) {
		t.Fatalf("peer registry: %v", err)
	}
}

func runM7Full(t *testing.T) {
	h, model, events, home, cwd, ctx := startM7Host(t, true, true, "")
	catalog, err := h.Request(ctx, "extensions", map[string]any{})
	if err != nil {
		t.Fatalf("extensions: %v", err)
	}
	for _, tool := range []string{"peer_list", "peer_send", "peer_delegate"} {
		if !strings.Contains(string(catalog), tool) {
			t.Fatalf("opt-in terminal did not compose %s: %s", tool, catalog)
		}
	}

	session := m7RuntimeSession(t, ctx, h)
	dir := filepath.Join(home, ".cetas", "peers")
	target := m7WaitDescriptor(t, ctx, h, dir, session)
	if target.Surface != peer.SurfaceGo {
		t.Fatalf("Go terminal published surface %q", target.Surface)
	}
	// The native terminal starts in yolo, so the read-only delegated child
	// below also proves a widening parent posture never widens the child.
	if target.PermissionMode != "yolo" {
		t.Fatalf("native terminal permission posture = %q, want yolo", target.PermissionMode)
	}
	delegate := false
	notified := false
	for _, capability := range target.Capabilities {
		if capability == peer.CapabilityDelegate {
			delegate = true
		}
		if capability == peer.CapabilityNotifyOnIdle {
			notified = true
		}
	}
	if !delegate {
		t.Fatalf("CETAS_PEER_DELEGATE=1 did not advertise peer.delegate: %+v", target.Capabilities)
	}
	if !notified {
		t.Fatalf("the Go terminal does not advertise its one-shot idle subscription: %+v", target.Capabilities)
	}
	sender := m7StartSender(t, dir, cwd)

	// ── idle delivery wakes exactly one turn ────────────────────────────────
	idleBase := events.count("turn.completed")
	m7Send(t, ctx, sender, target, "m7_msg_idle", "m7-idle-fixture from sender")
	m7Wait(t, ctx, "idle peer turn", func() bool {
		return model.count("m7-idle-fixture") > 0 && events.count("turn.completed") >= idleBase+1
	})
	idleBody, _ := model.find("m7-idle-fixture")
	m7RequireEnvelope(t, idleBody, sender.SessionID())

	// ── busy delivery waits for a model boundary without interruption ──────
	busyBase := events.count("turn.completed")
	if _, err := h.Request(ctx, "turn_start", map[string]any{"prompt": "m7-busy-hold"}); err != nil {
		t.Fatalf("busy fixture turn: %v", err)
	}
	select {
	case <-model.holdStarted:
	case <-ctx.Done():
		t.Fatal("busy fixture never reached the model")
	}
	m7Send(t, ctx, sender, target, "m7_msg_busy", "m7-busy-mail from sender")
	time.Sleep(300 * time.Millisecond)
	if n := model.count("m7-busy-mail"); n != 0 {
		t.Fatalf("peer mail interrupted the blocked model call: %d model call(s)", n)
	}
	model.release()
	m7Wait(t, ctx, "busy mail at the next model boundary", func() bool {
		return model.count("m7-busy-mail") > 0 && events.count("turn.completed") >= busyBase+1
	})
	busyBody, _ := model.find("m7-busy-mail")
	m7RequireEnvelope(t, busyBody, sender.SessionID())

	// ── delegation runs a read-only child, not a main-session turn ──────────
	beforeStarted := events.count("turn.started")
	beforeCompleted := events.count("turn.completed")
	reply, err := sender.Delegate(ctx, target, "m7_corr_delegate", m7DelegateTask, 30*time.Second)
	if err != nil {
		t.Fatalf("peer_delegate: %v", err)
	}
	if !reply.OK || strings.TrimSpace(reply.Text) != m7DelegateOut {
		t.Fatalf("delegated summary did not travel back: %q (ok=%v, code=%s)", reply.Text, reply.OK, reply.Code)
	}
	delegateBody, found := model.findUser(m7DelegateTask)
	if !found {
		t.Fatal("delegated task never reached composition")
	}
	if !strings.Contains(delegateBody, "read-only") {
		t.Fatalf("delegated child did not run in read-only mode: %s", delegateBody)
	}
	if got, want := m7ToolNames(t, delegateBody), []string{"glob", "grep", "read"}; strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("delegated child tool face = %v, want %v", got, want)
	}
	if got, want := events.count("turn.started"), beforeStarted; got != want {
		t.Fatalf("delegation started a main-session turn: %d -> %d", want, got)
	}
	if got, want := events.count("turn.completed"), beforeCompleted; got != want {
		t.Fatalf("delegation touched the main-session turn stream: %d -> %d", want, got)
	}

	// ── the automatic wakeup budget is bounded and a human turn resets it ───
	baselineCompleted := events.count("turn.completed")
	if _, err := h.Request(ctx, "turn_start", map[string]any{"prompt": "m7-human-baseline"}); err != nil {
		t.Fatalf("budget baseline turn: %v", err)
	}
	m7Wait(t, ctx, "budget baseline completion", func() bool {
		return events.count("turn.completed") > baselineCompleted
	})
	budgetBase := events.count("turn.completed")
	for i := 1; i <= 10; i++ {
		m7Send(t, ctx, sender, target,
			fmt.Sprintf("m7_msg_budget_%02d", i),
			fmt.Sprintf("m7-budget-%02d from sender", i))
		if i <= 8 {
			m7Wait(t, ctx, fmt.Sprintf("automatic wake turn %d", i), func() bool {
				return events.count("turn.completed") >= budgetBase+i
			})
		}
	}
	m7Wait(t, ctx, "eight bounded wake turns", func() bool {
		return model.count("m7-budget-") >= 8 && events.count("turn.completed") >= budgetBase+8
	})
	time.Sleep(750 * time.Millisecond)
	if n := model.count("m7-budget-"); n != 8 {
		t.Fatalf("wakeup budget delivered %d turns, want exactly 8 before human input", n)
	}
	if _, err := h.Request(ctx, "turn_start", map[string]any{"prompt": "m7-human-reset"}); err != nil {
		t.Fatalf("budget reset turn: %v", err)
	}
	m7Wait(t, ctx, "parked mail after the reset", func() bool {
		return model.count("m7-budget-") == 10
	})
	for i := 1; i <= 10; i++ {
		marker := fmt.Sprintf("m7-budget-%02d", i)
		if model.count(marker) != 1 {
			t.Fatalf("%s was delivered %d times, want exactly once", marker, model.count(marker))
		}
	}
}

// runM7Inject proves mid-turn delivery in the real terminal: mail that arrives
// while a turn runs is folded into that turn at the next step boundary, so the
// running tool/model step is never interrupted and no extra turn is started.
func runM7Inject(t *testing.T) {
	h, model, events, home, cwd, ctx := startM7Host(t, true, false, "")
	t.Cleanup(model.releaseInjection)
	session := m7RuntimeSession(t, ctx, h)
	dir := filepath.Join(home, ".cetas", "peers")
	target := m7WaitDescriptor(t, ctx, h, dir, session)
	sender := m7StartSender(t, dir, cwd)

	startedBase := events.count("turn.started")
	completedBase := events.count("turn.completed")
	if _, err := h.Request(ctx, "turn_start", map[string]any{"prompt": "m7-inject-hold"}); err != nil {
		t.Fatalf("inject fixture turn: %v", err)
	}
	select {
	case <-model.injectStarted:
	case <-ctx.Done():
		t.Fatal("inject fixture never reached the model")
	}
	// The turn is running and has a further step. Mail sent now must ride it.
	m7Send(t, ctx, sender, target, "m7_msg_inject", "m7-inject-mail from sender")
	model.releaseInjection()

	m7Wait(t, ctx, "injected mail inside the running turn", func() bool {
		_, found := model.findUser("m7-inject-mail")
		return found
	})
	if got, want := events.count("turn.started"), startedBase+1; got != want {
		t.Fatalf("mid-turn delivery started another turn: %d -> %d", want, got)
	}
	m7Wait(t, ctx, "injected turn completion", func() bool {
		return events.count("turn.completed") > completedBase
	})
	if got, want := events.count("turn.started"), startedBase+1; got != want {
		t.Fatalf("mid-turn delivery left an extra turn behind: %d -> %d", want, got)
	}
	body, found := model.findUser("m7-inject-mail")
	if !found {
		t.Fatal("injected mail never reached the model")
	}
	m7RequireEnvelope(t, body, sender.SessionID())
	// The injected envelope is a user message inside the same turn, not a new
	// turn's prompt: exactly one turn was started and completed here.
	if got, want := events.count("turn.completed"), completedBase+1; got != want {
		t.Fatalf("mid-turn delivery produced %d completions, want %d", got, want)
	}
}

// runM7Hold proves the hold path end to end in the real terminal: unsolicited
// mail is acknowledged `held`, never enters the session on its own, is listed
// by the human review surface, and only an explicit local release (or discard)
// moves it. The model-facing tool catalog has no such operation.
func runM7Hold(t *testing.T) {
	h, model, events, home, cwd, ctx := startM7Host(t, true, false, "hold")
	catalog, err := h.Request(ctx, "extensions", map[string]any{})
	if err != nil {
		t.Fatalf("extensions: %v", err)
	}
	// The review surface is host-only: none of the composed peer tools can
	// list or release parked mail.
	got := m7PeerTools(t, catalog)
	want := []string{"peer_ask", "peer_delegate", "peer_inspect", "peer_list", "peer_reply", "peer_send"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("peer tool surface = %v, want %v", got, want)
	}

	session := m7RuntimeSession(t, ctx, h)
	dir := filepath.Join(home, ".cetas", "peers")
	target := m7WaitDescriptor(t, ctx, h, dir, session)
	sender := m7StartSender(t, dir, cwd)

	// ── policy holds mail instead of waking a turn ──────────────────────────
	startedBase := events.count("turn.started")
	ack, err := sender.Send(ctx, target, "m7_msg_hold", "m7-held-fixture from sender")
	if err != nil || ack.Status != peer.AckHeld {
		t.Fatalf("inbound=hold acknowledged %+v, %v", ack, err)
	}
	time.Sleep(750 * time.Millisecond)
	if n := model.count("m7-held-fixture"); n != 0 {
		t.Fatalf("held mail ran %d turn(s) without a local release", n)
	}
	if n := events.count("turn.started"); n != startedBase {
		t.Fatalf("held mail started %d turn(s)", n-startedBase)
	}

	// ── the human review surface sees exactly what was parked ───────────────
	held := m7HeldLines(t, ctx, h)
	if !strings.Contains(strings.Join(held, "\n"), "m7_msg_hold") {
		t.Fatalf("review surface does not list the held message: %v", held)
	}

	// ── an explicit local release delivers it as trust=false data ───────────
	release := m7ReleaseHeld(t, ctx, h, "m7_msg_hold", "release")
	if !strings.Contains(strings.Join(release, "\n"), "m7_msg_hold") {
		t.Fatalf("release did not report the message: %v", release)
	}
	m7Wait(t, ctx, "released mail", func() bool { return model.count("m7-held-fixture") > 0 })
	body, _ := model.find("m7-held-fixture")
	m7RequireEnvelope(t, body, sender.SessionID())
	if held := m7HeldLines(t, ctx, h); !strings.Contains(strings.Join(held, "\n"), "no held peer mail") {
		t.Fatalf("released mail stayed in the review queue: %v", held)
	}

	// ── a discarded message never reaches the session ───────────────────────
	ack, err = sender.Send(ctx, target, "m7_msg_discard", "m7-discard-fixture from sender")
	if err != nil || ack.Status != peer.AckHeld {
		t.Fatalf("second held send acknowledged %+v, %v", ack, err)
	}
	m7ReleaseHeld(t, ctx, h, "m7_msg_discard", "discard")
	time.Sleep(750 * time.Millisecond)
	if n := model.count("m7-discard-fixture"); n != 0 {
		t.Fatalf("discarded mail reached the session %d time(s)", n)
	}
	if held := m7HeldLines(t, ctx, h); !strings.Contains(strings.Join(held, "\n"), "no held peer mail") {
		t.Fatalf("discarded mail stayed in the review queue: %v", held)
	}
}

// m7PeerTools reads the composed peer tool names out of the extension zoo, so
// a release or discard tool would fail the acceptance run instead of hiding in
// a description.
func m7PeerTools(t *testing.T, payload []byte) []string {
	t.Helper()
	var zoo struct {
		Extensions []struct {
			ID    string `json:"id"`
			Roles []struct {
				Role  string `json:"role"`
				Items []struct {
					Label string `json:"label"`
				} `json:"items"`
			} `json:"roles"`
		} `json:"extensions"`
	}
	if err := json.Unmarshal(payload, &zoo); err != nil {
		t.Fatalf("extension catalog is not a zoo: %v: %s", err, payload)
	}
	names := make([]string, 0, 6)
	for _, entry := range zoo.Extensions {
		for _, role := range entry.Roles {
			if role.Role != "tools" {
				continue
			}
			for _, item := range role.Items {
				if strings.HasPrefix(item.Label, "peer_") {
					names = append(names, item.Label)
				}
			}
		}
	}
	sort.Strings(names)
	return names
}

// m7HeldLines asks the terminal's local review surface for parked mail.
func m7HeldLines(t *testing.T, ctx context.Context, h *Host) []string {
	t.Helper()
	payload, err := h.Request(ctx, "peer_held", map[string]any{})
	if err != nil {
		t.Fatalf("peer_held: %v", err)
	}
	return m7AnswerLines(t, payload)
}

// m7ReleaseHeld performs one explicit local decision on parked mail.
func m7ReleaseHeld(t *testing.T, ctx context.Context, h *Host, messageID, action string) []string {
	t.Helper()
	payload, err := h.Request(ctx, "peer_hold_release", map[string]any{
		"action": action, "message_id": messageID,
	})
	if err != nil {
		t.Fatalf("peer_hold_release %s %s: %v", action, messageID, err)
	}
	return m7AnswerLines(t, payload)
}

func m7AnswerLines(t *testing.T, payload []byte) []string {
	t.Helper()
	var answer struct {
		Lines []string `json:"lines"`
	}
	if err := json.Unmarshal(payload, &answer); err != nil || len(answer.Lines) == 0 {
		t.Fatalf("review reply is not a line list: %s: %v", payload, err)
	}
	return answer.Lines
}
