package tui

import (
	"encoding/json"
	"strings"

	ui "github.com/colmugx/cetas/cetas-go/internal/tui/components"
	transcriptui "github.com/colmugx/cetas/cetas-go/internal/tui/transcript"
)

// err stays a diagnostic for command callers and is never rendered beside the
// draft: a state redraw must not append the same failure repeatedly.
func (m *model) presentErrorNotice() bool {
	if m.err == "" {
		m.presentedError = ""
		return false
	}
	if m.err == m.presentedError {
		return false
	}
	m.presentedError = m.err
	if m.blocks == nil {
		m.blocks = map[int]transcriptui.Block{}
	}
	// err arrives verbatim: the same SGR allowlist as tool results keeps
	// hostile sequences off the screen.
	safe := ui.SanitizeSGR(m.err)
	at := len(m.transcript)
	m.transcript = append(m.transcript, "● "+safe)
	m.blocks[at] = transcriptui.Block{Kind: "error", Text: safe}
	return true
}

func (m *model) appendUser(text string) {
	m.welcomeHidden = true
	if m.blocks == nil {
		m.blocks = map[int]transcriptui.Block{}
	}
	at := len(m.transcript)
	// The raw line serves copy/search; display comes from the block.
	m.transcript = append(m.transcript, "> "+text)
	m.blocks[at] = transcriptui.Block{Kind: "user", Text: text}
}

// appendActivatedSkill mirrors the row replay derives from a persisted
// activation envelope, so a `$name` turn looks the same live and after resume.
func (m *model) appendActivatedSkill(name string) {
	m.welcomeHidden = true
	if m.blocks == nil {
		m.blocks = map[int]transcriptui.Block{}
	}
	args, err := json.Marshal(map[string]string{"name": name})
	if err != nil {
		m.err = "invalid skill activation: " + err.Error()
		return
	}
	at := len(m.transcript)
	m.transcript = append(m.transcript, "• activate_skill")
	m.blocks[at] = transcriptui.Block{
		Kind:      "tool",
		Name:      "activate_skill",
		State:     "succeeded",
		Arguments: args,
	}
	m.addHiddenSource(at, "activated skill: "+name)
}

// leadingSkillMention reads the `$name` form the composer documents. Inline
// mentions stay core-owned: the harness activates them, and replay shows the
// row from the persisted envelope.
func leadingSkillMention(value string) (string, bool) {
	trimmed := strings.TrimSpace(value)
	if !strings.HasPrefix(trimmed, "$") {
		return "", false
	}
	rest := trimmed[1:]
	end := 0
	for end < len(rest) {
		ch := rest[end]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') || ch == '_' || ch == '-' || ch == '.' || ch == ':' {
			end++
			continue
		}
		break
	}
	name := strings.TrimRight(rest[:end], ".:")
	if name == "" {
		return "", false
	}
	return name, true
}

func (m model) renderNotice(b transcriptui.Block) string {
	role := "muted"
	prefix := ""
	if b.Kind == "error" {
		role = "error"
		prefix = "● "
	}
	lines := strings.Split(b.Text, "\n")
	for i, line := range lines {
		if i == 0 {
			line = prefix + line
		}
		lines[i] = " " + m.theme().Role(role, line)
	}
	return strings.Join(lines, "\n")
}
