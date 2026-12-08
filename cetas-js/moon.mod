// cetas-js — bun-runtime host for cetas.
//
// Target: js (bun runtime; Node-compatible node:fs / node:crypto FFI).
// Filesystem access goes through posoco-ext-workspace (JsWorkspaceFs);
// credential persistence through posoco-ext-credentials.
// UI via pi-tui (driven from host.ts).
// Agent logic reuses cetas-core.

name = "colmugx/cetas-js"

version = "0.14.0"

readme = "README.mbt.md"

repository = "https://github.com/colmugx/cetas"

license = "Apache-2.0"

keywords = [ "cetas", "js", "bun", "pi-tui" ]

description = "Cetas JS host — bun runtime + pi-tui UI, reuses cetas-core for agent logic"

preferred_target = "js"

supported_targets = "js"

import {
  "colmugx/posoco-ext-peer@0.1.0",
  "colmugx/posoco@0.28.2",
  "colmugx/posoco-ext-bunraku@0.2.0",
  "colmugx/cetas-core@0.2.0",
  "colmugx/posoco-ext-profiles@0.2.0",
  "posoco/devkit@0.4.1",
  "colmugx/posoco-ext-context@0.2.0",
  "colmugx/posoco-ext-credentials@0.1.0",
  "colmugx/posoco-ext-fs-session@0.4.0",
  "posoco/ext-llm@0.2.0",
  "posoco/ext-oauth@0.1.0",
  "colmugx/posoco-ext-openai@0.1.0",
  "colmugx/posoco-ext-permission@0.2.1",
  "colmugx/posoco-ext-ratelimit@0.4.0",
  "colmugx/posoco-ext-workspace@0.1.0",
  "colmugx/cetas-ext-forme@0.2.0",
  "colmugx/cetas-extras@0.1.0",
  "colmugx/posoco-ext-read@0.2.0",
  "colmugx/posoco-ext-write@0.2.0",
  "colmugx/posoco-ext-edit@0.2.0",
  "colmugx/posoco-ext-glob@0.2.0",
  "colmugx/posoco-ext-grep@0.2.0",
  "colmugx/posoco-ext-astgrep@0.1.0",
  "colmugx/posoco-ext-webfetch@0.1.0",
  "colmugx/posoco-ext-bash@0.2.0",
  "colmugx/posoco-ext-ps1@0.1.0",
  "colmugx/posoco-ext-skills@0.2.0",
  "colmugx/posoco-ext-pstack@0.2.0",
  "colmugx/posoco-ext-askquestion@0.1.0",
  "colmugx/posoco-ext-handoff@0.1.0",
  "colmugx/posoco-ext-lazytools@0.2.0",
  "colmugx/posoco-ext-zai-coding-plan@0.1.0",
  "posoco/ext-herdr@0.1.0",
  "colmugx/posoco-ext-rex@0.1.0",
  "colmugx/posoco-ext-magpie@0.1.0",
  "colmugx/posoco-ext-mcp@0.6.1",
  "colmugx/posoco-ext-plan@0.5.1",
  "colmugx/posoco-ext-pi-adaptor@0.1.0",
  "colmugx/posoco-ext-stats@0.1.0",
  "colmugx/posoco-ext-statusbar@0.3.0",
  "colmugx/posoco-ext-subagent@0.1.3",
  "colmugx/posoco-ext-kind@0.1.0",
  "colmugx/posoco-kit-subagent@0.1.1",
  "colmugx/posoco-kit-model-management@0.1.0",
  "colmugx/posoco-ext-agileteam@0.1.0",
  "posoco/kit-events@0.1.0",
}
