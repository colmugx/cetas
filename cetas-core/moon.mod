// Learn more about moon.mod configuration:
// https://docs.moonbitlang.com/en/latest/toolchain/moon/module.html

name = "colmugx/cetas-core"

version = "0.2.0"

readme = "README.mbt.md"

repository = "https://github.com/colmugx/cetas"

license = "Apache-2.0"

keywords = [ "cetas", "posoco", "host", "core" ]

description = "Cetas core — host-agnostic application/domain logic shared by every Cetas surface"

import {
  "colmugx/posoco@0.28.5",
  "colmugx/posoco-ext-profiles@0.2.0",
  "posoco/devkit@0.4.1",
  "posoco/ext-llm@0.2.0",
  "posoco/ext-oauth@0.1.0",
  "posoco/kit-events@0.1.0",
  "colmugx/cetas-ext-forme@0.2.0",
  "colmugx/posoco-ext-read@0.2.0",
  "colmugx/posoco-ext-write@0.2.0",
  "colmugx/posoco-ext-edit@0.2.0",
  "colmugx/posoco-ext-glob@0.2.0",
  "colmugx/posoco-ext-grep@0.2.0",
  "colmugx/posoco-ext-astgrep@0.1.0",
  "colmugx/posoco-ext-webfetch@0.1.0",
  "colmugx/posoco-ext-bash@0.2.0",
  "colmugx/posoco-kit-fuwabox@0.1.0",
  "colmugx/fuwabox@0.1.0",
  "colmugx/posoco-ext-ps1@0.1.0",
  "colmugx/posoco-ext-skills@0.2.0",
  "colmugx/posoco-ext-handoff@0.1.0",
  "colmugx/posoco-ext-magpie@0.1.0",
  "colmugx/posoco-ext-deepseek@0.2.0",
  "colmugx/posoco-ext-typesafe@0.1.0",
  "colmugx/posoco-ext-kimi@0.1.0",
  "colmugx/posoco-ext-openai@0.1.0",
  "colmugx/posoco-ext-copilot@0.1.0",
  "colmugx/posoco-ext-custom@0.1.0",
  "colmugx/posoco-ext-opencode-zen@0.2.0",
  "colmugx/posoco-ext-opencode-go@0.1.0",
  "colmugx/posoco-ext-zai@0.1.0",
  "colmugx/posoco-ext-zai-coding-plan@0.1.0",
  "colmugx/posoco-ext-openrouter@0.1.0",
  "colmugx/posoco-ext-workspace@0.1.0",
  "colmugx/posoco-ext-context@0.2.0",
  "colmugx/posoco-ext-credentials@0.1.0",
  "colmugx/posoco-ext-fs-session@0.4.0",
  "colmugx/posoco-ext-permission@0.2.1",
  "colmugx/posoco-ext-askquestion@0.1.0",
  "colmugx/posoco-ext-kind@0.1.0",
  "colmugx/posoco-ext-pstack@0.2.0",
  "colmugx/posoco-ext-subagent@0.1.3",
  "colmugx/posoco-kit-subagent@0.1.1",
  "colmugx/posoco-ext-ratelimit@0.4.0",
  "colmugx/posoco-kit-model-management@0.1.0",
  "colmugx/posoco-ext-mcp@0.6.1",
}
