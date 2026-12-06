package tui

import (
	tea "charm.land/bubbletea/v2"
	"encoding/json"
	"strings"
	"testing"
)

func runCommandBatch(cmd tea.Cmd) {
	var walk func(tea.Cmd)
	walk = func(next tea.Cmd) {
		if next == nil {
			return
		}
		if batch, ok := next().(tea.BatchMsg); ok {
			for _, child := range batch {
				walk(child)
			}
		}
	}
	walk(cmd)
}

func TestBootstrapProviderPickerWithEmptySession(t *testing.T) {
	m := newModel()
	m.needsSetup = true
	m.host = &testHost{}
	updated, _ := m.Update(commandResult{name: "providers", payload: json.RawMessage(`{"providers":[{"id":"openai","name":"openai","signed_in":false,"methods":["api_key"]},{"id":"kimi","name":"kimi","signed_in":false,"methods":["api_key","oauth"]}]}`)})
	state := updated.(model)
	if state.modal != "providers" || len(state.modalValues) != 2 || !strings.Contains(state.modalPrompt, "First-run") {
		t.Fatalf("setup provider picker missing: modal=%q values=%#v prompt=%q", state.modal, state.modalValues, state.modalPrompt)
	}
	if state.session != "" {
		t.Fatal("setup must not fabricate a session before Agent composition")
	}
	updated, cmd := state.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	state = updated.(model)
	if cmd == nil || state.modal != "" {
		t.Fatalf("provider selection did not launch login: %q", state.modal)
	}
	if result, ok := cmd().(commandResult); !ok || result.name != "login" {
		t.Fatalf("unexpected setup command: %#v", result)
	}
}
func TestBootstrapUiCanAcceptSecretAndActivateRealSession(t *testing.T) {
	m := newModel()
	m.host = &testHost{}
	m.needsSetup = true
	m.applyEvent(event(`{"type":"ui.request","request_id":"u-setup","kind":"secret","prompt":"API Key"}`))
	if m.modal != "secret" || m.modalRequestID != "u-setup" {
		t.Fatalf("setup credential request not shown: %#v", m)
	}
	m.modalBuffer = []rune("private-token")
	if strings.Contains(m.View().Content, "private-token") {
		t.Fatal("secret appeared on PTY view")
	}
	updated, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	m = updated.(model)
	if cmd == nil || m.modalRequestID != "" || len(m.modalBuffer) != 0 {
		t.Fatal("setup secret not retired after answer")
	}
	m.applyEvent(event(`{"type":"auth.login","auth_id":"","provider":"openai","result":{"type":"success","feedback":"ok"}}`))
	if !strings.Contains(m.status, "initializing Agent") {
		t.Fatalf("setup login was mistaken for fully-ready: %q", m.status)
	}
	m.applyEvent(event(`{"type":"infra.ready","snapshot":{"session_id":"real-session"}}`))
	if m.needsSetup || m.session != "real-session" || m.status != "ready" {
		t.Fatalf("bootstrap did not activate runtime: %#v", m)
	}
}
func TestBootstrapFailureIsVisibleWithoutSecretDisclosure(t *testing.T) {
	m := newModel()
	m.needsSetup = true
	m.applyEvent(event(`{"type":"infra.setup_failed","detail":"private-key-should-not-be-displayed"}`))
	if !m.needsSetup || !strings.Contains(m.status, "incomplete") {
		t.Fatalf("setup failure was hidden: %q", m.status)
	}
	if strings.Contains(m.View().Content, "private-key-should-not-be-displayed") {
		t.Fatal("internal startup detail leaked into UI")
	}
}

func TestDirectMessageStartupAutoSubmitsOnceRuntimeAttaches(t *testing.T) {
	host := &sessionCatalogHost{}
	m := NewWithOptions(nil, "0.14.0", LaunchOptions{
		InitialPrompt: "audit auth concurrency",
	}).(model)
	m.host = host

	next, cmd := m.Update(commandResult{
		name:    "runtime_state",
		payload: json.RawMessage(`{"session_id":"cetas-boot-1","status":"ready"}`),
	})
	m = next.(model)
	runCommandBatch(cmd)

	if !m.running {
		t.Fatal("expected initial prompt to start a turn automatically")
	}
	if !host.sent("turn_start") {
		t.Fatalf("expected turn_start request, got calls: %#v", host.commands())
	}
}

func TestDirectMessageStartupSwitchesToInitialSessionBeforeSubmitting(t *testing.T) {
	host := &sessionCatalogHost{}
	m := NewWithOptions(nil, "0.14.0", LaunchOptions{
		InitialSession: "cetas-target-9",
		InitialPrompt:  "continue step 2",
	}).(model)
	m.host = host

	next, cmd := m.Update(commandResult{
		name:    "runtime_state",
		payload: json.RawMessage(`{"session_id":"cetas-default-1","status":"ready"}`),
	})
	m = next.(model)
	runCommandBatch(cmd)

	if !host.sent("switch_session") {
		t.Fatalf("expected switch_session to target session first, got: %#v", host.commands())
	}
	if host.sent("turn_start") {
		t.Fatal("must not submit initial prompt before switch_session completes")
	}

	next, cmd = m.Update(commandResult{
		name:    "switch_session",
		payload: json.RawMessage(`{"session_id":"cetas-target-9","status":"ready"}`),
	})
	m = next.(model)
	runCommandBatch(cmd)

	if m.session != "cetas-target-9" || !m.running || !host.sent("turn_start") {
		t.Fatalf("expected turn_start on cetas-target-9 after switch, session=%q running=%v calls=%#v", m.session, m.running, host.commands())
	}
}

func TestDirectMessageStartupParksPromptInComposerOnNeedsSetupOrFailedSwitch(t *testing.T) {
	host := &sessionCatalogHost{}
	m := NewWithOptions(nil, "0.14.0", LaunchOptions{
		InitialPrompt: "keep this prompt safe",
	}).(model)
	m.host = host
	m.needsSetup = true
	m.parkInitialPromptInComposer()

	if got := m.textarea.Value(); got != "keep this prompt safe" {
		t.Fatalf("expected prompt parked in composer during setup, got %q", got)
	}
	if host.sent("turn_start") {
		t.Fatal("must not submit prompt when setup is required")
	}
}
