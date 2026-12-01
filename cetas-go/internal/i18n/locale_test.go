package i18n

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLanguagesAndFallback(t *testing.T) {
	if value := For("zh-CN", "welcome.tagline"); !strings.Contains(value, "智能体") {
		t.Fatal(value)
	}
	if value := For("fr", "welcome.tagline"); value != "One agent. Every surface." {
		t.Fatal(value)
	}
	if Normalize("zh_CN.UTF-8") != "zh-CN" || Normalize("en_GB") != "en-US" {
		t.Fatal("normalization")
	}
}
func TestResolveAndSave(t *testing.T) {
	home := t.TempDir()
	path := filepath.Join(home, ".cetas", "settings.json")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("{\"providers\":{\"key\":\"original\"},\"ui\":{\"theme\":\"dark\"}}"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := Save(home, "zh-CN"); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil || !strings.Contains(string(data), "\"key\": \"original\"") || !strings.Contains(string(data), "\"theme\": \"dark\"") {
		t.Fatalf("settings lost data: %s %v", data, err)
	}
	language, rest, err := Resolve([]string{"--lang", "en-US", "--version"}, func(string) string { return "" }, home)
	if err != nil || language != "en-US" || len(rest) != 1 || rest[0] != "--version" {
		t.Fatalf("flags: %s %#v %v", language, rest, err)
	}
	language, _, err = Resolve(nil, func(string) string { return "" }, home)
	if err != nil || language != "zh-CN" {
		t.Fatalf("stored: %s %v", language, err)
	}
}

func TestSharedLocaleContract(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "i18n", "locale-contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		Name     string
		Args     []string
		Env      map[string]string
		Settings string
		Locale   string
		Error    bool
	}
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			home := t.TempDir()
			if tc.Settings != "" {
				path := settingsFile(home)
				if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(path, []byte(tc.Settings), 0600); err != nil {
					t.Fatal(err)
				}
			}
			got, _, err := Resolve(tc.Args, func(key string) string { return tc.Env[key] }, home)
			if (err != nil) != tc.Error || (!tc.Error && got != tc.Locale) {
				t.Fatalf("locale=%q, err=%v; want locale=%q, error=%v", got, err, tc.Locale, tc.Error)
			}
		})
	}
}
