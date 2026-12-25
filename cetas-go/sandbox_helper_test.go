package main

import "testing"

func TestBootstrapFuwaboxHelperSetsEnvAndLinuxRequiredDefault(t *testing.T) {
	env := map[string]string{}
	bootstrapFuwaboxHelperWith(
		func() string { return "/opt/cetas/bin/fuwabox-helper" },
		"linux",
		func(k string) string { return env[k] },
		func(k, v string) error { env[k] = v; return nil },
	)
	if env[envFuwaboxHelper] != "/opt/cetas/bin/fuwabox-helper" {
		t.Fatalf("expected FUWABOX_HELPER to be set, got %q", env[envFuwaboxHelper])
	}
	if env[envCetasSandbox] != "required" {
		t.Fatalf("expected CETAS_SANDBOX=required on Linux when bundled, got %q", env[envCetasSandbox])
	}
}

func TestBootstrapFuwaboxHelperRespectsExplicitOverrides(t *testing.T) {
	env := map[string]string{
		envCetasSandbox: "off",
	}
	bootstrapFuwaboxHelperWith(
		func() string { return "/opt/cetas/bin/fuwabox-helper" },
		"linux",
		func(k string) string { return env[k] },
		func(k, v string) error { env[k] = v; return nil },
	)
	if env[envFuwaboxHelper] != "/opt/cetas/bin/fuwabox-helper" {
		t.Fatalf("expected FUWABOX_HELPER to be set, got %q", env[envFuwaboxHelper])
	}
	if env[envCetasSandbox] != "off" {
		t.Fatalf("expected explicit CETAS_SANDBOX=off to be preserved, got %q", env[envCetasSandbox])
	}
}

func TestBootstrapFuwaboxHelperDoesNotOverrideExplicitHelperPath(t *testing.T) {
	env := map[string]string{
		envFuwaboxHelper: "/custom/helper",
	}
	bootstrapFuwaboxHelperWith(
		func() string { return "/opt/cetas/bin/fuwabox-helper" },
		"linux",
		func(k string) string { return env[k] },
		func(k, v string) error { env[k] = v; return nil },
	)
	if env[envFuwaboxHelper] != "/custom/helper" {
		t.Fatalf("expected custom FUWABOX_HELPER to stay unchanged, got %q", env[envFuwaboxHelper])
	}
}
