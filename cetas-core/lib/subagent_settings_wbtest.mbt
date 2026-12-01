///|
async test "subagent settings load through the injected workspace fs" {
  let fs = FakeFs::FakeFs()
  let home = "/home/test"
  let (config, kinds) = load_cetas_subagent_settings(fs, home~)
  assert_true(config == @subagent_kit.SubagentConfig::defaults())
  assert_true(kinds.is_empty())
  assert_true(fs.files.is_empty())

  let path = settings_path(home)
  fs.files[path] = "\uFEFF{\r\n\"subagent\":{\"default_model\":\"test/model\",\"kinds\":[{\"name\":\"poteto-agent\",\"description\":\"user override\"}]}}"
  let (config, kinds) = load_cetas_subagent_settings(fs, home~)
  assert_eq(config.default_model, Some("test/model"))
  guard kinds is [kind] else { fail("expected one settings kind") }
  assert_eq(kind.name, "poteto-agent")
  let extras = cetas_subagent_extra_kinds(kinds)
  assert_true(extras.length() > 1)
  assert_true(extras[0].name == "poteto-agent")
  assert_eq(extras[extras.length() - 1].description, "user override")
  assert_eq(kinds.length(), 1)

  fs.fail_ops["read_file"] = true
  try load_cetas_subagent_settings(fs, home~) catch {
    error => assert_true(error.to_string().contains("read failed"))
  } noraise {
    _ => fail("read errors must not silently use subagent defaults")
  }
}

///|
test "subagent settings distinguish malformed JSON and invalid sections/kinds" {
  for
    (text, expected) in [
      ("\uFEFF{broken", "is not valid JSON"),
      ("[]", "must be an object"),
      ("{\"subagent\":42}", "settings.subagent:"),
      (
        "{\"subagent\":{\"kinds\":[{\"name\":\"x\"}]}}", "settings.subagent.kinds:",
      ),
    ] {
    try subagent_settings_from_json(text) catch {
      error => {
        assert_true(error.to_string().contains("cetas.subagent"))
        assert_true(error.to_string().contains(expected))
      }
    } noraise {
      _ => fail("expected invalid subagent settings to fail")
    }
  }
}

///|
test "subagent catalog canonicalizes shell names and preserves tool-face distinctions" {
  let builtin = @kind.KindCatalog::builtin()
  guard builtin.get("explore") is Some(explore) else {
    fail("expected a zero-configuration exploration kind")
  }
  assert_eq(explore.mode, @permission.ReadOnly)
  assert_eq(explore.tools, Some(["read", "glob", "grep"]))
  let input = @kind.KindCatalog::with_entries([
    { ..explore, tools: Some(["bash", "ps1", "read", "bash"]), },
    { ..explore, name: "default_face", tools: None, },
    { ..explore, name: "empty_face", tools: Some([]), },
  ])
  let output = compose_cetas_subagent_catalog(input, name => {
    if name == "bash" {
      "ps1"
    } else {
      name
    }
  })
  assert_eq(output.names(), input.names())
  guard output.get("explore") is Some(normalized) else {
    fail("normalizing the catalog must not drop entries")
  }
  assert_eq(normalized.tools, Some(["ps1", "read"]))
  assert_true(output.get("default_face") is Some({ tools: None, .. }))
  assert_true(output.get("empty_face") is Some({ tools: Some([]), .. }))
}
