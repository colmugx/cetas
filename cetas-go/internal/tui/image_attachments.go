package tui

import (
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
)

// A workspace `@path` image mention rides the turn as a file reference
// ({media_type, path, offset, length}) with zero base64 inside the harness
// command, so wire message size is independent of image size.

var imageMentionExts = map[string]string{
	".png":  "image/png",
	".jpg":  "image/jpeg",
	".jpeg": "image/jpeg",
	".gif":  "image/gif",
	".webp": "image/webp",
}

type imageAttachment struct {
	MediaType string
	Path      string
	Label     string
	Bytes     int64
	Temp      bool
}

var imageMentionPattern = regexp.MustCompile(`(?:^|\s)@([^\s@]+)`)

// `@`-tokens with an image extension; surrounding quotes/brackets and trailing
// punctuation are not part of the path.
func findImageMentions(prompt string) []string {
	var tokens []string
	for _, match := range imageMentionPattern.FindAllStringSubmatch(prompt, -1) {
		token := strings.TrimLeft(match[1], "(\"'{")
		token = strings.TrimRight(token, ")\"']},.:;!?")
		if _, ok := imageMentionExts[strings.ToLower(filepath.Ext(token))]; ok {
			tokens = append(tokens, token)
		}
	}
	return tokens
}

// resolveImageMentions stats matching workspace files without loading or
// base64-encoding their contents into memory or the command envelope.
func resolveImageMentions(prompt, cwd string) (attachments []imageAttachment, warnings []string) {
	seen := map[string]bool{}
	for _, token := range findImageMentions(prompt) {
		if seen[token] {
			continue
		}
		seen[token] = true
		candidate := filepath.Join(cwd, filepath.FromSlash(token))
		info, err := os.Stat(candidate)
		if err != nil || info.IsDir() {
			warnings = append(warnings, "@"+token+": no matching workspace image file; not attached")
			continue
		}
		mediaType := imageMentionExts[strings.ToLower(filepath.Ext(token))]
		attachments = append(attachments, imageAttachment{
			MediaType: mediaType,
			Path:      candidate,
			Label:     token,
			Bytes:     info.Size(),
		})
	}
	return attachments, warnings
}

func formatImageBytes(size int64) string {
	if size >= 1024*1024 {
		return formatMB(size)
	}
	kb := size / 1024
	if kb < 1 {
		kb = 1
	}
	return itoaInt(int(kb)) + " KB"
}

func formatMB(size int64) string {
	tenths := (size * 10) / (1024 * 1024)
	whole := tenths / 10
	frac := tenths % 10
	return itoaInt(int(whole)) + "." + itoaInt(int(frac)) + " MB"
}

func writeClipboardTempPNG(data []byte) (string, error) {
	f, err := os.CreateTemp("", "cetas-clipboard-*.png")
	if err != nil {
		return "", err
	}
	path := f.Name()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return "", err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(path)
		return "", err
	}
	return path, nil
}

// Tests replace this probe. Terminals deliver a pasted image as an empty paste,
// so no bytes cross stdin.
var readClipboardImage = func() (imageAttachment, bool) {
	if !clipboardImageSupported() {
		return imageAttachment{}, false
	}
	out, err := exec.Command("osascript", "-e", "the clipboard as «class PNGf»").Output()
	if err != nil {
		return imageAttachment{}, false
	}
	data := decodeAppleScriptPNG(string(out))
	if len(data) == 0 {
		return imageAttachment{}, false
	}
	tmpPath, err := writeClipboardTempPNG(data)
	if err != nil {
		return imageAttachment{}, false
	}
	return imageAttachment{
		MediaType: "image/png",
		Path:      tmpPath,
		Label:     "clipboard.png",
		Bytes:     int64(len(data)),
		Temp:      true,
	}, true
}

func clipboardImageSupported() bool {
	if os.Getenv("CETAS_NATIVE_DISABLE_IMAGE_PASTE") != "" {
		return false
	}
	return runtime.GOOS == "darwin"
}

// decodeAppleScriptPNG parses «data PNGf<hex>;» output into raw bytes.
func decodeAppleScriptPNG(out string) []byte {
	open := strings.Index(out, "PNGf")
	if open < 0 {
		return nil
	}
	hexBody := out[open+4:]
	if end := strings.IndexAny(hexBody, ";\n\r»"); end >= 0 {
		hexBody = hexBody[:end]
	}
	data, err := hex.DecodeString(strings.TrimSpace(hexBody))
	if err != nil {
		return nil
	}
	if len(data) < 8 || string(data[:4]) != "\x89PNG" {
		return nil
	}
	return data
}

func (m *model) stageImageAttachments(attachments []imageAttachment) {
	for _, attachment := range attachments {
		duplicate := false
		for _, existing := range m.pendingImages {
			if existing.Label == attachment.Label && existing.Path == attachment.Path {
				duplicate = true
				break
			}
		}
		if duplicate {
			continue
		}
		m.pendingImages = append(m.pendingImages, attachment)
		if thumb, ok := m.stageKittyThumb(attachment); ok {
			m.pendingKitty = append(m.pendingKitty, thumb.transmits)
		}
	}
}

func (m *model) clearStagedImages() {
	for _, thumb := range m.kittyThumbs {
		m.pendingKitty = append(m.pendingKitty, kittyDeleteImage(thumb.id))
	}
	for _, att := range m.pendingImages {
		if att.Temp && att.Path != "" {
			_ = os.Remove(att.Path)
		}
	}
	m.kittyThumbs = nil
	m.pendingImages = nil
}

// Some terminals (Ghostty among them) deliver a pasted image as one line naming
// a file; returns the workspace-relative token when the file is attachable.
func pasteImagePath(content, cwd string) (string, bool) {
	line := strings.TrimSpace(content)
	if line == "" || strings.ContainsAny(line, " \t\n\r\"'") || strings.HasPrefix(line, "@") {
		return "", false
	}
	ext := strings.ToLower(filepath.Ext(line))
	if _, ok := imageMentionExts[ext]; !ok {
		return "", false
	}
	abs := line
	if !filepath.IsAbs(abs) {
		abs = filepath.Join(cwd, filepath.FromSlash(line))
	}
	info, err := os.Stat(abs)
	if err != nil || info.IsDir() {
		return "", false
	}
	if rel, err := filepath.Rel(cwd, abs); err == nil && !strings.HasPrefix(rel, "..") {
		line = filepath.ToSlash(rel)
	}
	return line, true
}

func (m *model) stagedImageSummary() string {
	if len(m.pendingImages) == 0 {
		return ""
	}
	labels := make([]string, 0, len(m.pendingImages))
	for _, attachment := range m.pendingImages {
		labels = append(labels, "🖼 "+attachment.Label+" ("+formatImageBytes(attachment.Bytes)+")")
	}
	return strings.Join(labels, " ") + " — Enter sends, Esc clears"
}
