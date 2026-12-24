# Changelog

Entries in this file are written by `scripts/release.py` at release time, as `## X.Y.Z (YYYY-MM-DD)` sections ordered newest first.

## 0.15.0 (2026-12-24)

## Native Ver.（cetas-go）

### Feats

- Start a turn straight from the command line: `cetas "<prompt>"`, `cetas -p "<prompt>"`, and `cetas -s <session-id>` open the TUI and submit/resume immediately; if first-run setup intervenes, the prompt is parked in the composer so it is never lost.
- Full-duplex same-session sharing: several Cetas instances can occupy the same session at once without any environment flag, the session lease is handed over automatically when the earlier occupant leaves, and prompts typed by peer occupants appear live in your transcript.
- Rex integration: inside a Rex terminal block Cetas reports its live state over OSC 7501 (`idle` / `working` / `blocked` / `done` / `error`) and receives the Rex block context in its system prompt, so Rex scripts and other agents can orchestrate it.
- GitHub Copilot subscription provider: sign in with GitHub device login, models available to your account are discovered automatically, OAuth access is renewed in the background, and Copilot quota / rate-limit usage is reported.
- Profiles can now carry skills, MCP servers and custom instruction text in addition to extensions.
- Explicit skill activation: `$name` (also CJK `¥name` / `￥name`) outside code blocks activates the skill before the first model call; user-invoked-only skills stay out of search results but remain activatable on demand.

### Fixes

- `/credentials` now completes end to end in the TUI (confirmation prompts can be answered and the result shows in the transcript); the selected credential backend is forwarded to provider login and provider tools, and macOS Keychain failures surface OSStatus diagnostics.
- The lazy tool gateway now reports a child tool failure (for example a bad argument or schema mismatch) back to the model with actionable details instead of aborting the turn.
- Model requests retry transient failures automatically — connection errors, 408/502/503/5xx, mid-stream resets, truncated streams — with a visible retry status; retries survive effort changes and re-login.
- Windows PowerShell tool: pipe deadlock and the 1-second stall are gone, output is read as UTF-8 with fallback and supports timeouts, read-only PowerShell cmdlets are auto-approved in Auto mode, and idiomatic `2>$null` no longer makes a read-only command look mutating.

## NPM Ver.（cetas-js）

### Feats

- Start a turn straight from the command line: `cetas-js "<prompt>"`, `cetas-js -p "<prompt>"`, `cetas-js -s <session-id>` (plus `--lang`) open the TUI and submit/resume immediately; with setup pending the prompt is parked in the editor.
- Full-duplex same-session sharing: multiple Cetas instances can occupy the same session at once without any environment flag, the session lease transfers automatically when the first occupant leaves, and prompts from peer occupants are rendered in the transcript.
- Rex integration: inside a Rex terminal block Cetas receives the Rex block context in its system prompt, while OSC 7501 reporting stays with the alt-screen renderer so frames are not duplicated.
- GitHub Copilot subscription provider: sign in with GitHub device login, models available to your account are discovered automatically, OAuth access is renewed in the background, and Copilot quota / rate-limit usage is reported.
- Profiles can now carry skills, MCP servers and custom instruction text in addition to extensions.
- Programmatic tool calling is now proactive: PTC Hybrid and the Bunraku script runner guide the agent to batch predictable work (3+ reads/searches/edits/checks, loops over files, bulk transforms, local filtering of large output) through `run_code` with staged progress instead of serial tool turns.
- Explicit skill activation: `$name` (also CJK `¥name` / `￥name`) outside code blocks activates the skill before the first model call; user-invoked-only skills stay out of search results but remain activatable on demand.

### Fixes

- `/credentials` now completes end to end in the TUI, the selected credential backend reaches provider login and provider tools, macOS Keychain failures report OSStatus diagnostics, and development checkouts build the keychain addon on demand.
- The lazy tool gateway now reports a child tool failure (for example a bad argument or schema mismatch) back to the model with actionable details instead of aborting the turn.
- Model requests retry transient failures automatically — connection errors, 408/502/503/5xx, mid-stream resets, truncated streams — with a visible retry status; retries survive effort changes and re-login.
- Windows PowerShell tool: pipe deadlock and the 1-second stall are gone, output is read as UTF-8 with fallback and supports timeouts, read-only PowerShell cmdlets are auto-approved in Auto mode, and `2>$null` no longer makes a read-only command look mutating.

## ACP Ver.（cetas-acp）

### Feats

- GitHub Copilot subscription provider: sign in with GitHub device login from the editor, account models are discovered automatically, OAuth access is renewed in the background, and Copilot quota / rate-limit usage is reported.
- Profiles can now carry skills, MCP servers and custom instruction text in addition to extensions.
- Explicit skill activation: `$name` mentions outside code blocks activate the skill before the first model call; user-invoked-only skills stay out of search results but remain activatable on demand.

### Fixes

- The lazy tool gateway now reports a child tool failure (for example a bad argument or schema mismatch) back to the model with actionable details instead of aborting the turn.
- Model requests retry transient failures automatically — connection errors, 408/502/503/5xx, mid-stream resets, truncated streams — instead of failing the prompt outright.
- Windows PowerShell tool: pipe deadlock and the 1-second stall are gone, output is read as UTF-8 with fallback and supports timeouts, and read-only PowerShell cmdlets are auto-approved in Auto mode.

## Run Ver.（cetas-run）

### Feats

- Pass the task with `-p` / `--prompt "<task>"` (mutually exclusive with `-- <task>`), and get stricter flag parsing for `--model`, `--effort`, `--session`, `--permission` and prompts.
- Rex integration: when launched from a Rex block, Cetas reports live status over OSC 7501 on stderr (stdout stays answer-only / pure JSONL) and injects the Rex block context into its system prompt.
- GitHub Copilot subscription provider: sign in with GitHub device login, account models are discovered automatically, OAuth access is renewed in the background, and Copilot quota / rate-limit usage is reported.
- Profiles can now carry skills, MCP servers and custom instruction text in addition to extensions.

### Fixes

- The lazy tool gateway now reports a child tool failure (for example a bad argument or schema mismatch) back to the model with actionable details instead of aborting the turn.
- Model requests retry transient failures automatically — connection errors, 408/502/503/5xx, mid-stream resets, truncated streams — instead of failing the run outright.
- Windows PowerShell tool: pipe deadlock and the 1-second stall are gone, output is read as UTF-8 with fallback and supports timeouts, and read-only PowerShell cmdlets are auto-approved in Auto mode.

## 0.14.0 (2026-12-06)

## General

### Feats

- Credential problems now fail with an actionable message that names the settings file that could not be read, instead of a vague "login failed" style error.

## Native Ver.（cetas-go）

### Feats

- Sessions on the same machine can now find and talk to each other.
- `/peer` reviews cross-session mail that policy parked for you, and only you can release it into the session or discard it; the agent itself has no way to approve its own inbound mail.
- Inbound cross-session mail honours a policy you set in `~/.cetas/settings.json` (`cross_session_inbound`: accept, hold, or refuse).
- `/credentials` chooses where provider credentials live — a plain file or the macOS Keychain — and works before any model is configured, so a broken backend can be cured before the first login.
- The agent can recall earlier work: it can search your past sessions and read a bounded window around a match, so a fresh session no longer starts from zero.
- Images attached with `@path` mentions or pasted from the clipboard are now actually delivered to OpenAI models that declare image input, and survive context compaction.

### Fixes

- The screen no longer stays garbled after a lock screen or display switch: regaining focus re-queries the terminal grid, an unchanged-size resize forces a repaint, and `Ctrl+L` forces one on demand.
- Resyncing a session whose event cursor jumped no longer deadlocks the terminal — the transcript recovers instead of freezing.
- Prompts you queued as follow-ups are returned to the composer when a turn fails or is cancelled, instead of being silently dropped.
- Markdown rendering is prepared in the background after startup, so the first screen appears without waiting for the renderer.

## NPM Ver.（cetas-js）

### Feats

- `/peer` lists cross-session mail held for you and releases or discards one entry — the same cross-session messaging and bounded delegation available in the native build, interoperating with it.
- `/credentials` switches credential storage between a file and the macOS Keychain, with the native Keychain module shipped in the npm bundle and reported as unavailable (never silently downgraded) on other platforms.
- The agent can search and read past sessions to recover earlier decisions, and those tools are protected from being shadowed by pi or MCP tools with the same name.
- Images attached with `@path` reach OpenAI models that declare image input and are preserved across compaction.

### Fixes

- A supported locale found in `LC_ALL` / `LC_MESSAGES` / `LANG` is now actually used; previously an unsupported first value (for example `C.UTF-8` alongside a Chinese `LANG`) masked it and forced an English UI.
- The peer owner lease on Linux now uses the correct exclusive-lock flag and verifies the claim from a second handle, so a broken runtime is reported instead of two sessions believing they own the same session.

## ACP Ver.（cetas-acp）

### Feats

- Credential reads now go through the storage backend you selected, so logins kept in the macOS Keychain are picked up by editor-driven sessions instead of only file storage working.
- The agent can search and read past sessions when answering from an editor, so it can ground itself in earlier work.
- Image prompts sent from the editor reach OpenAI models that declare image input.

## Run Ver.（cetas-run）

### Feats

- `cetas-run` login writes credentials through the selected backend, so a login done with Keychain storage is reused instead of being duplicated into the file store.

## 0.13.0 (2026-11-27)

## Native Ver.（cetas-go）

### Fixes
- `grep` no longer balloons on huge result sets.
- Reading the tail of a large file (`read` with a negative offset) now scans the file once instead of twice.
- Interrupting a running shell command now waits for the child to be confirmed stopped before releasing its slot, so an interrupted command can neither linger nor block the next one.
- `webfetch` decodes gzip-compressed responses again.
- Provider login can be retried immediately.
- Pi bridge outbox acknowledgement no longer fails when only entries or only messages are acked, so queued entries and messages drain instead of erroring out.

## NPM Ver.（cetas-js）

### Fixes
- `grep` streams ripgrep output and bounds what it retains.
- Interrupting a running shell command now waits for the child to be confirmed stopped (force-killing only if it outlives the grace window) before releasing its slot, so an interrupted command cannot block the next one.
- `webfetch` decodes gzip-compressed responses again — the request no longer disables transparent decoding — so compressed pages come back as readable text instead of binary garbage.

## 0.12.0 (2026-11-23)

## Native Ver.（cetas-go）

### Feats
- You can attach to another local app’s active session and follow its live progress and output in read-only mode, avoiding conflicting writers.
- Session switching and dashboard activity are clearer, with localized timestamps, improved status updates, and safer handling of sessions that are not yet composed.

## NPM Ver.（cetas-js）

### Feats
- PStack workflows and skills can be packaged directly with the app; 56 skills are reserved for explicit user invocation instead of appearing in the model-facing startup catalog.

## ACP Ver.（cetas-acp）

### Feats
- You can name and manage sessions with workspace context, making it easier to identify the project associated with a session.

## 0.11.7 (2026-11-18)

## Native Ver.（cetas-go）

### Feats
- Keep Pi custom session entries across restarts and deliver queued follow-up messages through the native session runtime.
- Receive background Pi notifications without creating misleading Agent turns.
- Let Pi extensions observe tool calls, including nested calls, without changing native tool approval or execution.
- Give Pi extensions up-to-date model and tool information for the active session.

## NPM Ver.（cetas-js）

### Feats
- Use PStack’s built-in workflows alongside existing Skills, with mode updates reflected in the status bar and no host-specific setup.
- Browse the Skills catalog for `$`-mention autocomplete, including while a turn is running.

## ACP Ver.（cetas-acp）

### Feats
- Use PStack’s built-in workflows through Skills, with no host-specific setup.

## Run Ver.（cetas-run）

### Feats
- Use PStack’s built-in workflows through Skills, with no host-specific setup.
- Log in to supported providers independently of setup, saving credentials for later use without requiring a runnable model.

## 0.11.6 (2026-11-17)

## General
### Feats
- Keep each connected surface on its own session, so switching sessions in one surface no longer changes the session used by another.
- Recover missed conversation updates after reconnects or runtime restarts, keeping session transcripts in sync without replaying stale events.

## Native Ver.（cetas-go）
### Feats
- Run allowlisted Pi extensions in an optional Bun guest and use their tools from the agent.
- Discover Pi slash commands and shortcuts in the terminal, run them with their arguments, and see command output directly in the TUI.
- Switch between the Providers and Magpie model managers, and sign in to Magpie from the terminal.
- Manage Pi extension packages with install, remove, and list commands, and see progress while Pi or Bun packages are being installed.

## 0.11.5 (2026-11-16)

## General
### Feats
- The native app can now load allowlisted Pi extensions into a session-specific JavaScript guest and expose their tools through the agent. Tool parameters are validated by the agent, and extensions can update the available tool catalog for subsequent operations.

## Native Ver.（cetas-go）
### Feats
- Manage Pi extension packages with `/pi install`, `/pi remove`, and `/pi list`. Installed packages are added to an allowlist and can be activated after restarting cetas-go.
- Choose whether to enable the experimental Bun guest with `/experimental`; cetas-go verifies the downloaded runtime before using it and keeps the existing guest available when Bun is not enabled.
- Use `/pi runtime status` and `/pi runtime prepare` to check or prepare the Bun runtime without enabling it.
- The terminal now initializes Markdown rendering only when needed, reducing idle startup and layout work.

## 0.11.4 (2026-11-14)

## General

### Feats
- Save and activate reusable profiles that bundle tools and instructions, including through direct commands without an interactive menu.
- Connect MCP servers lazily, discover their tools per session, and sign in to OAuth-protected servers without blocking startup or the first turn.

## Native Ver.（cetas-native）

### Feats
- Attach images to messages and display them in terminals that support Kitty graphics.
- Scan long tool outputs more easily with clearer expanded transcript formatting, denser consecutive tool-call output, and improved session-jump positioning.

### Fixes
- Keep heap diagnostics compatible with MoonBit’s allocator.
- Prevent session switches from leaving stale transcript reads queued ahead of the new session’s data.

## NPM Ver.（cetas-js）

### Feats
- Save and activate reusable profiles containing tools and instructions.
- Connect MCP servers lazily and log in to OAuth-protected servers.

## ACP Ver.（cetas-acp）

### Feats
- Save and activate reusable profiles containing tools and instructions.
- Connect MCP servers lazily and log in to OAuth-protected servers.

## Run Ver.（cetas-run）

### Feats
- Save and activate reusable profiles containing tools and instructions.

## 0.11.3 (2026-11-11)

## General

## Native Ver.（cetas-native）

### Feats

- Cetas Native now installs on Windows x64 in one command: `install.ps1` resolves the latest Cetas release (or `-Version X.Y.Z`), prints the full installation plan, and only starts downloading after you confirm.
- The Windows installer checks the release first: if `cetas-windows-x64.zip` or `SHA256SUMS` is missing it stops before touching your disk, and the archive it does download is verified against the published checksum.
- On Windows all four files land side by side — `cetas.exe`, `cetas-acp.exe`, `cetas-run.exe` and `cetas_moon.dll` — because the executable loads its core from that DLL, so a split installation cannot silently break.
- After installing, the installer runs `cetas --version`, `cetas acp --version` and `cetas run --version` itself, so a damaged or mismatched download fails at install time instead of on your first launch.
- `install.sh` now covers Windows as well (Git Bash, MSYS2, Cygwin) and installs the same four files; `-y`/`--yes` makes it suitable for unattended setups, and it warns you when the install directory is not on `PATH` or when another `cetas` would shadow the new one.
- `install.sh` shows the plan before it changes anything — host, target, version, repository, destination, archives, and every file it will write, with existing files marked as replaced — and asks for confirmation, so you can abort with no side effects; a piped curl-to-bash install still gets the prompt through your terminal.
- Native release binaries are now built size-first: MoonBit's generated C, dependency stubs and runtime compile through a size-optimizing compiler wrapper with section garbage collection, the Windows DLL links with link-time optimization and identical-code folding, the Go host drops symbols and dead code, so the downloads stay lean without any post-download unpacking or compression tricks.

## ACP Ver.（cetas-acp）

### Feats

- `cetas-acp` is covered by the same one-command install on Windows and Unix: the installer verifies the release checksum and then runs `cetas acp --version` for you, so an ACP binary that cannot start is reported during installation rather than when you open your editor.
- The Windows package keeps `cetas-acp.exe` in the same folder as the `cetas_moon.dll` it loads, so an ACP host installed by the script works without extra manual placement.
- `cetas-acp` is produced by the new size-first native build, so its download is smaller than in previous releases.

## Run Ver.（cetas-run）

### Feats

- `cetas-run` is delivered by the same verified installer on Windows and Unix, which runs `cetas run --version` after copying the files, so a broken one-turn runner is caught at install time.
- The Windows package keeps `cetas-run.exe` beside the `cetas_moon.dll` it loads, so scripted runs work straight after installation.
- `cetas-run` is produced by the new size-first native build, so its download is smaller than in previous releases.

## 0.11.2 (2026-11-11)

## General(Include Native Ver)

### Feats

- The native terminal now runs on Windows: `cetas.exe` is a cgo-free build that loads the Cetas core from a companion `cetas_moon.dll`, and the Windows download ships `cetas-acp.exe` and `cetas-run.exe` in the same folder, so `cetas acp` and `cetas run` work out of the box.
- You can now send images with a prompt. Mention an image file with `@` (PNG, JPEG, GIF, WebP, up to 5 MB) or paste an image from the clipboard on macOS, and it travels with your message; the mention stays in the prompt text for reference, and a file that does not resolve is reported as a warning instead of silently dropped.
- PNG attachments are drawn inline in the transcript on Ghostty and kitty (kitty graphics protocol), so you see the picture you sent; other formats and terminals fall back to a labelled attachment chip. `Esc` clears staged attachments before it does anything else.
- `@` file completion now covers far more of your project: 20,000 entries across 32 directory levels, using the same ignore rules as the read and glob tools, so the list matches the tree your tools actually see.
- `@` completion results are now ranked by real name match (exact, prefix, contains, path contains) instead of a fuzzy score, and entries that do not match at all are dropped — no more near-miss noise burying the file you meant.
- A one-command installer is available for the native trio (`cetas`, `cetas-acp`, `cetas-run`): it resolves the latest Cetas release, verifies every asset against `SHA256SUMS`, supports `--version` and `--dir`, installs all three side by side, and warns you when an npm-installed `cetas` would shadow the native one on `PATH`.

### Fixes

- Release executables for macOS and Windows are now code-signed before packaging: ad-hoc signing on macOS (per artifact, with the JIT entitlements the compiled Bun runtime needs) and a CI certificate signature on Windows. This is an integrity signature, not a trusted publisher identity, so Windows SmartScreen may still warn.
- Long sessions stay lean: rendered Markdown is held in an 8 MiB budgeted cache that evicts least-recently-used blocks and re-renders them from source on demand, instead of keeping every rendered message for the life of the session.
- Browsing sessions no longer stalls the conversation: the session catalog gets its own worker, so opening the picker on a machine with many session buckets does not delay paging the transcript you are reading, and vice versa.
- A slow transcript index no longer wedges a session: the UI wakes when the index deadline passes, retries within a bounded budget, and then gives up with a visible error instead of sitting on "loading transcript…" or silently restarting the probe on every redraw.
- A late result from a custom slash command can no longer overwrite your status line, transcript or composer — only the invocation you actually started can settle it.
- On Windows, the terminal's bridge to the agent core no longer allocates on every poll, so large or busy sessions stop paying for heap churn just to stay responsive.
- Transcript search hits are marked with a styled undercurl instead of a plain underline, so they stand out at a glance; terminals without styled underlines degrade to the old look.
- Native executables ship without Go debug symbols, so the downloads are smaller.

## Bun Ver.（cetas-bun）

### Fixes

- The macOS build is signed with the JIT entitlements its compiled Bun runtime requires, so `cetas-bun` starts on Apple silicon instead of being stopped at launch by the system.

## 0.11.1 (2026-11-10)

## General

### Feats

- The agent now writes code comments for one reason only — explaining intent the code cannot express. It stops narrating changes, keeps "this used to be…" history in your source, restates the obvious, and leaves sprint or milestone notes behind.
- The native `cetas` terminal (new Alpha build for macOS and Linux, shipped as `cetas`) is now a real terminal application instead of a bare transcript: welcome screen, dashboard, status line and theme follow the JavaScript host.

## Bun Ver.（cetas-bun）

### Feats

- Subagents now run in the background by default: spawning one returns its receipt immediately and the result arrives later as a follow-up turn, so your turn keeps going. Pass `background=false` when you really want to wait for the child.
- A new `stop_subagent` tool stops one child you spawned without ending your own turn and without touching its siblings: its parked questions close at once and its cancelled result still arrives as a follow-up. Unknown ids, children of another session, runs that already finished, and repeated stops report their real state instead of pretending a fresh cancellation, and a blocking run that has no separate handle is refused explicitly.

### Fixes

- Stopping a subagent and resuming the same child no longer confuses the display: the replaced run's terminal still reaches you once, but it no longer classifies, summarizes or disarms the run that replaced it.
- A subagent's question is no longer swallowed: once a question race ends or the child is shut down, the next question from that same child still reaches you.

## 0.11.0 (2026-11-06)

## General

### Feats

- All surface can now use OpenAI/Codex hosted Web Search.
- Z.ai GLM Coding Plan subscribers now get the plan's three bundled remote MCP servers — Web Search, Web Reader and Zread.

### Fixes

- Model calls now ride out network trouble instead of failing the turn.
- Answering one pending question no longer silently withdraws the others.

## Bun Ver.（cetas-bun）

### Feats

- Input typed while a turn is running is no longer dropped: it queues in order, stays visible as pending input, and starts as its own new turn as soon as the agent is idle — after an interrupt, a compaction or a failed turn alike — and only says the text was not delivered once three delivery attempts really failed.
- The status bar now shows what the active model brings: a `web_search` segment while the model is searching, and a provider capability segment such as `3/3 Official MCP` for the model's provider-owned MCP set.
- Board work now drives the app status: running tickets read "Board: N running", and a Board waiting on your answer flips the status to blocked with the question it is waiting for.
- Any Board question can be escalated to the product owner in one click ("Ask <PO name>") from the ticket inbox, instead of being answered by a separate refiner role.
- Pi extension packages that declare a directory entry (`"pi": {"extensions": ["./dist"]}`, as pi-web-access 0.46+ does) now load, and a package whose entry resolves to nothing fails on its own with a warning instead of breaking the whole scan.
- Pi packages can now change their active tool set at runtime: the tool list the model sees, with descriptions, schemas and prompt hints, follows the active set rather than the full registry.

### Fixes

- Subagent streams are clean: child-only facts (context occupancy, compaction progress) are filtered out before reaching the parent, and an event the host cannot parse names its own inner type instead of surfacing as a misleading "unknown type subagent_event".
- A closed or stalled Board tab can no longer queue unbounded frames or keep cetas from exiting, and a slow backend no longer stacks overlapping polls.

## Unreleased

### Events migration (devkit EventBus → posoco `@events`)

- All extensions and hosts now exchange cross-extension facts through posoco 0.24.1's
  typed `@events` / `EventSystem` (closed payload ADTs from the new `posoco/kit-events`
  protocol package: `StatusChanged`, `ToolExemptions`, `ModelSelection`,
  `DecisionSelection`, `ProviderStatus`, `ProfilesActivated`).
- Hosts create and exclusively transfer an `EventSystem` to the `Agent`; publishers
  below the composition layer receive owner-bound capabilities minted at assembly
  (`system.publisher(owner~)`).
- The devkit event system (`EventBus` / `BusSubscriber` / `status_bus_*` /
  `decode_status_op` / `STATUS_TOPIC` / `cetas_core.status_bus_token`) is removed
  outright: the deprecation window was skipped. `publish_status_*` keeps its
  behavior but drops the `EventBus` first argument and publishes typed
  `StatusChanged` on the process default `EventSystem`; see
  `extension/docs/events-migration.md`.
- Known unrelated environmental failures (identical at git HEAD): posoco-ext-mbtx
  guest-toolchain tests, posoco-ext-bunraku guest-execution tests.

## 0.10.14 (2026-10-29)

## Bun Ver.（cetas-bun）

### Fixes

- The Board ticket sheet no longer fabricates user story lines.

## 0.10.13 (2026-10-29)

## Bun Ver.（cetas-bun）

### Feats

- `/sessions` now has two scopes, `Current Folder` and `All` (press `tab` to switch): `All` mixes sessions from every project newest-first, labels each row with the folder it belongs to, and resuming a row from another project switches cetas into that directory — tools, workspace anchor and session bucket follow — before replaying that transcript.
- Board tickets can now be brought to the Scrum Master: ask a question about blockers, dependencies or the next step from the ticket sheet, and the answer arrives as a background advice run that never changes the ticket.
- The Scrum Master answers with the ticket's real coordination facts already in hand (stage, dependency states, other running work, open questions) plus read-only tools to re-read them by topic, instead of rediscovering the board on every question.
- Board teams now have a Scrum Master next to the Product Owner, and role names, skills and MCP tool selections are configured per role, so the Board addresses members by name ("Answer as Product Owner") instead of by raw role id.

### Fixes

- The Board dashboard now works in the npm channel, which runs on plain Node.
- Streamed tool calls are matched to the right row: a call arriving in fragments no longer adopts an unrelated pending call, and a missing provisional row can no longer break the turn's tool display.

## 0.10.12 (2026-10-28)

## Bun Ver.（cetas-bun）

### Feats

- A Board ticket is now carried by three accountable roles instead of one anonymous worker.
- Your configured MCP servers now reach Board team members.
- Board team settings are now per role and per project.
- A work profile (Software / Document / Analysis) changes what the team produces — the deliverable, the checks designed against it, and what verification means — without changing the team structure.
- Team questions now name their audience: requirement and design questions go to the Refiner, business trade-offs to you as Product Owner, and the inbox shows the route by member name instead of raw role ids.
- A new backlog item starts from a plain-language idea ("What do you want to build?"); the Refiner turns it into a three-line user story, rewrites the title, and fills in definition of done and priority.
- Work reports are recorded against the role that produced them, and Review falls back to the TE's result when no structured report was submitted, so a finished ticket never opens with an empty report.
- Opening the Board now tells you, in the session, that cetas is acting as your Product Owner for that Board and will coordinate your questions and requirements with the team.

## 0.10.11 (2026-10-27)

## General

### Fixes

- Nested tool calls made from inside `run_code` are now bounded to a fixed depth: a runaway chain stops with an invocation-limit result instead of recursing without end.
- Tool arguments are now checked against the full JSON Schema 2020-12 profile before a tool runs. Tools whose schemas use `oneOf`/`anyOf`/`$ref`, `pattern`, or numeric bounds now load correctly, and arguments that violate the schema are reported up front instead of failing inside the tool.

## Bun Ver.（cetas-bun）

### Feats

- A ticket can no longer be marked Ready until the story, description, implementation suggestions, and at least one definition-of-done item all exist — the Board tells you which field is still missing.
- Board questions now show who asked them and who they are addressed to, and answers record who answered; answering from the Board also posts an "answered" entry in the run's progress feed.

### Fixes

- Cancelling a turn now verifies the shell command actually stopped: a graceful signal, then a hard kill with a bounded confirmation wait. Commands that ignore the graceful signal are killed and reported as stopped instead of leaving a live process (and its concurrency slot) behind.
- In PTC-only mode, calling a tool that is folded into `run_code` now returns guidance telling the model to call it through `ctx.call(...)`, instead of a bare "not executed".

## 0.10.10 (2026-10-26)

## General

### Feats

- A conversation model and a decision model can now be chosen independently: `/decision` lists the provider's decision slots (with the active marker), rejects a chat slot, `/model` rejects a decision slot, and the choice is stored next to `model` in `~/.cetas/settings.json` so the terminal and ACP hosts restore it on the next start.
- Decision backends for more providers: OpenRouter `typesafe/jev-*` models, OpenCode Zen's SystemOne endpoint, and a dedicated Typesafe `jev` provider, each with its own credentials, timeout handling, and provider-specific errors instead of borrowing another provider's backend.

### Fixes

- A model-stream parse failure now reports the parse error plus the payload head and tail, so malformed tool arguments are diagnosable from the error itself.

## Bun Ver.（cetas-bun）

### Feats

- `/board` now opens the Board dashboard in your browser, and each ticket runs as a background worker with its own durable session.
- Follow Board work from the terminal: the Activities header shows the shaping or working ticket, its step count, elapsed time, and current tool or latest activity, without opening the dashboard.
- The agent can answer "why does this code exist?": `board_work` reports current tickets, finds tickets whose committed review mentions a path or ticket id, and shows one ticket's review report and feedback; opening the Board also tells the agent once to check provenance before deleting or reverting work.
- Splitting an oversized ticket now cancels the source ticket instead of deleting it, preserving its description and attempt history.

### Fixes

- Switching the model manager stops the open Board and says to reopen it with `/board`, instead of leaving a stale dashboard behind.
- `run_code` now selects each scoped tool from multi-tool providers, can run `bash` inside the nested scope without exposing shell session helpers, caps model-visible compiler diagnostics at 8K characters, and rejects untransportable attachments with an explicit error instead of dropping them.
- Failures in background work (live model-catalog refresh, Board command replies) are reported as errors instead of becoming unhandled rejections that take down the terminal.

## ACP Ver.（cetas-acp）

### Feats

- The saved `/decision` model survives editor restarts: cetas-acp restores the decision slot on every new session, keeps it selected (decision off) when the provider is temporarily missing instead of silently switching backends, and tells you to switch with `/decision` once the provider returns.

## Run Ver.（cetas-run）

### Feats

- The built-in `cetas-about` manual now carries the exact `cetas-run` version, so asking the agent which version it runs answers with the real distribution version.

## 0.10.9 (2026-10-23)

## Bun Ver.（cetas-bun）

### Feats

- Board tickets can now be executed: start a Ready ticket from the Board and Cetas runs it as a background worker, moves it through Running to In review, and files the outcome in the Board Inbox. One action starts the next Ready ticket, and finished results can be dismissed once handled.
- Pending questions can be answered with the new `/questions` command and `/answer`: both open the same reply panel used for live asks, with the correct input, confirm, or option controls. `/board stop` closes all local Board servers.
- Background shell sessions are now available: a long-running command can be started with `bash` in the background and checked, waited on, or stopped with `bash_status`, `bash_wait`, and `bash_kill` instead of blocking the turn.
- PTC `run_code` now accepts a complete `.mbtx` program through `source` — including imports and `main` — in addition to the inline handler body, and gives a clear correction when both are supplied or when a function signature is sent as inline code.

### Fixes

- `/board` now serves the full interactive Board app from the Bun build instead of the earlier minimal snapshot page, so the same Kanban, ticket inbox, and ticket controls work in packaged installs.
- OpenCode Zen responses that send explicit null `tool_calls` or null reasoning fields no longer fail with a response parse error; null is treated as an absent field and the normal fallback still applies.
- The PTC status segment now shows `Hybrid` instead of `PTC: Hybrid`, matching the other mode labels.

## 0.10.8 (2026-10-23)

## General

### Feats

- OpenCode Go can now be connected with an OpenCode Console account through a browser device-flow login, so you no longer need to create a personal API key. Console grants refresh automatically, route requests to the correct organization, and work alongside the existing API-key login.
- OpenCode account credentials now work consistently across the Go and Zen wires, including organization-scoped requests and the correct authentication scheme for each wire.

## Bun Ver.（cetas-bun）

### Feats

- Start a controlled workflow from one high-level goal with `/workflow <goal>`: Cetas runs real planning, shows the proposed task graph, and asks you to approve the graph and execution scope separately. After approval, one action prepares the authorized tasks and runs the next bounded execution wave without silently marking work complete.
- `/workflow` and `/board` are now normal, discoverable commands even when workflows are disabled. Enabling workflows asks for confirmation and preserves your existing provider and model settings.
- `/board` opens a token-protected live Kanban on localhost, showing tasks, dependencies, attempts and active agents across seven lanes, with pause, stop and cancel controls. The board shuts down with Cetas.
- `/ptc` opens an interactive mode picker for PTC Only, Hybrid or Direct, shows the active mode in the status bar, and applies the change from the next turn.
- Choice-based questions now include an “Other answer” option that opens a free-text field, so you are never trapped between the model’s suggested choices.

### Fixes

- Startup no longer waits for stored MCP OAuth credentials. Token refresh and server probes run in the background, so an expired credential can no longer delay the first turn by up to 30 seconds; MCP tools appear as soon as their probes finish.
- The protected Node distribution keeps tagged-template syntax intact and falls back safely when Bun’s whitespace pass rejects otherwise valid output, so the packaged CLI no longer ships broken JavaScript.
- `/workflow <goal>` now forwards the goal correctly, dispatches through the canonical workflow command, reports Board failures as command errors instead of crashing, and closes the local Board server on shutdown.
- Shell commands now enforce a hard deadline — 5 minutes by default, configurable up to 1 hour — stop the command and its child processes on timeout, and keep streamed output bounded. Hung children and output floods can no longer stall the app or exhaust memory.
- Model metadata now falls back to an alternate mirror when models.dev is unreachable, so context limits and capabilities still resolve on restricted networks.
- OpenCode streaming and response errors now name the exact provider plane (Zen or Go), making failures easier to diagnose.

## ACP Ver.（cetas-acp）

### Fixes

- Shell commands now enforce a hard deadline — 5 minutes by default, configurable up to 1 hour — stop the command and its child processes on timeout, and keep streamed output bounded. A stuck command or output flood can no longer stall an ACP session or exhaust memory.
- Shell output is decoded correctly when a UTF-8 character spans multiple pipe reads, and timeout failures now return a clear diagnostic instead of garbled or truncated output.
- Model metadata now falls back to an alternate mirror when models.dev is unreachable, so context limits and capabilities still resolve on restricted networks.
- OpenCode streaming and response errors now name the exact provider plane (Zen or Go), making failures easier to diagnose.

## Run Ver.（cetas-run）

### Feats

- Choice-based questions now include an “Other answer” option that opens a free-text field, so you can answer beyond the model’s suggested choices.

### Fixes

- Shell commands now enforce a hard deadline — 5 minutes by default, configurable up to 1 hour — stop the command and its child processes on timeout, and keep streamed output bounded. A stuck command or output flood can no longer stall a one-shot run or exhaust memory.
- Shell output is decoded correctly when a UTF-8 character spans multiple pipe reads, and timeout failures now return a clear diagnostic instead of garbled or truncated output.
- Model metadata now falls back to an alternate mirror when models.dev is unreachable, so context limits and capabilities still resolve on restricted networks.
- OpenCode streaming and response errors now name the exact provider plane (Zen or Go), making failures easier to diagnose.

## 0.10.7 (2026-10-22)

### Added
- [cetas-js] feat(cetas-js): register shared renderer for bash and powershell (8464e36)

## 0.10.6 (2026-10-21)

## Bun Ver.（cetas-bun）

### Feats

- Goal mode: run one persistent objective across many turns with `/goal <objective>`, `/goal status`, `/goal pause` and `/goal resume`. Runs are bounded (20 turns by default), progress is tracked in a plan you can inspect, and completion must be independently verified — Cetas asks you to approve the claimed result, a rejected claim sends the agent back to work within its remaining budget, and an unverified claim never counts as success. Pausing stores a versioned checkpoint tied to the session and its transcript; after a restart, resume restores that checkpoint only when the session and transcript still match, and otherwise refuses instead of repeating side effects.
- Session model restore: switching to or resuming a session now restores that session's model and effort immediately — the status bar updates and the transcript confirms it — instead of waiting for your first message. A `/model` choice you make afterwards is never overridden, and unavailable saved selections fall back with a clear warning.
- Images reach DeepSeek: with `image_input: true` on a vision-capable DeepSeek model, `@image` mentions are sent as real image parts and the model is advertised as accepting images. Without the opt-in the image is still announced to the model as an explicit placeholder instead of disappearing silently.
- DeepSeek V4 / V4.1 prompt profile: set `prompt_profile` so prompts are rendered the way DeepSeek's official recipe expects instead of guessing from a model alias, with reasoning effort names normalized to the values that profile uses (`minimal`/`low` → `low`, `medium`/`high`/`xhigh` → `high`, `max`/`ultra` → `max`).
- The grep tool accepts an opt-in regular expression (`regex: true`) for alternation, character classes, anchors and quantifiers, on both the ripgrep and built-in engines; literal search stays the default and an invalid pattern fails the search loudly.

### Fixes

- First launch is now race-free: a complete minimal settings file is published atomically, so two simultaneous launches cannot clobber each other and no half-written or empty file is ever read. An existing malformed file is reported to you instead of being silently replaced.
- Long DeepSeek conversations can be compacted without breaking the cached prompt prefix — compaction replays the same message head and tool declarations and accounts for earlier reasoning, so summaries stay faithful and cache hits survive; a stray tool call is rejected instead of being stored as the summary.
- Cancelling a turn now actually stops a running PowerShell command on Windows (graceful interrupt, then hard kill), and output collection is bounded so a lingering child process can no longer hang the turn.
- Changing reasoning effort no longer prints the model status twice.
- Workflow observation fixes: pause/stop/cancel acknowledgements refresh settlement instead of admitting new work, cancellation, timeout and transport failures produce distinct diagnostics, and a failed status read is surfaced once without retrying anything.

## ACP Ver.（cetas-acp）

### Feats

- Images attached in your editor now reach vision-capable DeepSeek models once `image_input` is enabled — they are sent as real image parts instead of being reduced to placeholders.
- DeepSeek V4 / V4.1 prompt profile: `prompt_profile` renders prompts per DeepSeek's official recipe rather than inferring a version from the model alias, and normalizes reasoning effort names to that profile's values.
- The grep tool accepts an opt-in regular expression (`regex: true`); literal search remains the default and invalid patterns fail clearly.

### Fixes

- DeepSeek compaction preserves the cached prompt prefix (same message head and tool declarations, earlier reasoning accounted for), so long editor sessions stay coherent and fast; a tool-call response is rejected rather than stored as a summary.
- Cancelling a turn stops a running PowerShell command on Windows, and output collection can no longer stall on a lingering child process.

## Run Ver.（cetas-run）

### Feats

- DeepSeek V4 / V4.1 prompt profile: `prompt_profile` renders prompts per DeepSeek's official recipe instead of inferring a version from the model alias, with reasoning effort names normalized to that profile's values.
- The grep tool accepts an opt-in regular expression (`regex: true`) for scripted investigations; literal search remains the default and invalid patterns fail clearly.

### Fixes

- DeepSeek compaction preserves the cached prompt prefix and earlier reasoning, so continuing a session by id stays coherent and fast.
- Cancelling an invocation now stops a running PowerShell command on Windows (interrupt, then hard kill) and bounds output collection, so a stuck or lingering child process no longer hangs automation.

## 0.10.5 (2026-10-20)

## General

### Feats

- Every Cetas client now gives DeepSeek models conservative reasoning safeguards by default.
- DeepSeek now helps break tool-call loops: after the same tool call is repeated three times in one user turn, the next request carries a convergence instruction asking the model to check whether another call would produce new evidence, then either change approach or return a supported partial answer.

### Fixes

- DeepSeek requests that include tools now replay assistant reasoning from earlier turns as required, fixing API rejections and failed follow-up tool calls that previously occurred when a plain assistant turn omitted its reasoning.
- Empty non-streaming DeepSeek replies cut off by the length limit no longer appear as blank answers: Cetas retries once at low effort and reports a warning, while partial answers and tool calls are never retried.
- The streaming repetition guard no longer fires after a stream has already completed, and long reasoning no longer overflows its span comparison.
- Reasoning ceiling and recovery settings now survive credential changes, effort changes and model-catalog rebuilds, so a configured protection cannot silently disappear mid-session.

## Bun Ver.（cetas-bun）

### Feats

- Controlled multi-agent workflows are now available as an opt-in feature. Enable `workflow.enabled` in `~/.cetas/settings.json`, then use `/workflow`: Cetas proposes a bounded task graph from your requirement, shows a DAG preview, and runs eligible tasks in parallel waves. You separately approve the graph, the execution scope, each task's trusted input and each wave, so planning cannot silently expand into execution.
- Long workflow runs stay controllable. `/board.workflow.status` and `/board.workflow.preview` report the live graph, budgets, attempts and blockers, while `pause`, `resume`, `stop` and `cancel` remain reachable even while another command or an execution wave is occupying the session.
- Workflows are isolated and predictable: each workflow pins its model and reasoning effort when first composed, planning agents have no tools, execution agents receive freshly scoped read/search/write/edit/shell tools under the current permission policy, and a successful agent reply never marks a task Done by itself.
- Workflow state is durable per workspace under `~/.cetas/board/`, with an append-only audit trail, execution identity journal and a single-writer lock. After a restart you can inspect the graph and identities read-only; Cetas never silently re-approves, resumes or replays work.
- Programmatic tool calling now cooperates with your normal toolset. The model can choose `run_code` when batching several predictable file, search or shell operations saves tokens and round trips, while native, Pi and MCP tools remain available for ordinary calls.
- `run_code` keeps full schemas for the core coding tools, while less-used capabilities are reduced to concise names and descriptions, cutting the batching prompt's size without losing precision on coding work.
- Delegation is now the `subagent` tool, and its run card shows the delegated task while the call is still forming, followed by live child progress. The card also surfaces the spawn settings that matter — kind, model and effort, background, resume, timeout, and tool or skill counts — and expanding it reveals the full task.

### Fixes

- Enabling programmatic tool calling no longer replaces or hides the normal tool surface: native, Pi and MCP tools stay visible and direct calls keep their usual dispatch.
- Nested calls inside `run_code` are checked individually by the permission policy and can be vetoed by plan mode after argument rewrites; the transport itself no longer requires a second blanket approval.
- Cancelling a turn now cancels an in-flight `run_code` and its nested calls instead of leaving orphaned work running behind the UI.
- Assistant messages produced by a child agent now appear reliably in the live transcript; previously they could be dropped when a child emitted a batched event.
- The terminal interface now follows the foreground and background colors your terminal actually advertises. Prompt and transcript surfaces choose readable light or dark tints, and when the terminal does not advertise colors they stay transparent instead of forcing a dark box onto a light terminal.
- Modal overlays preserve true terminal faint styling, so the veil no longer flattens dimmed content into a flat muted color.

## 0.10.4 (2026-10-19)

## Bun Ver.（cetas-bun）

### Feats

- Ask Cetas to solve a task with code: the built-in `run_code` tool lets the agent run MoonBit programs inside the current session — either a short inline body or a complete `.mbtx` program using the official MBTX SDK — with JSON input in, a JSON value out, cancellable execution and bounded output.
- Repeated code runs are fast: compiled programs are kept in a persistent per-program build cache (partitioned by MoonBit toolchain version), so later runs skip recompilation while each concurrent run executes its own private copy of the artifact instead of racing over a shared binary.
- `/status` now reports what your model manager actually knows: when a composed manager extension provides a status command, `/status` is routed to it (including Magpie gateway status), so provider, quota and gateway facts come from the manager rather than a shell-side guess, with the local summary kept as the fallback when no manager is present.

### Fixes

- The setup snapshot now marks the model you actually selected as active instead of flagging the first entry in the model catalog; a saved selection that is no longer in the catalog stays visible as pending rather than being silently swapped for another model.

## 0.10.3 (2026-10-19)

### Added
- [cetas-js] feat: add tests for non-blocking ask shell flow and notify_user renderer (19f90d7)
- [cetas-js] feat: implement non-blocking question handling with notify_user tool (f01883d)
### Fixed
- [cetas-js] fix(cetas): preserve default providers backoff and balance callback (df3295e)
- [cetas-js] fix(cetas): correct recovery constructor and ten-minute probe cap (5139b88)
- [cetas-js] fix(cetas): use short probing for Magpie transient gateway recovery (6ae71e2)

## 0.10.2 (2026-10-17)

## Bun Ver.（cetas-bun）

### Feats
- Sessions now remember their model: resuming a conversation restores the exact model and reasoning effort that produced it, so a session no longer silently falls back to your global default after a restart.
- Model selections are persisted as versioned, owner-qualified records, so multiple managers (built-in and Magpie) keep separate selections without overwriting each other, and records written by an older manager keep working with that same manager.
- The statusbar now shows how full your context window is — measured or estimated tokens used against the model's window, with a percentage. Estimates carry a `~` marker, and missing readings show `?` instead of a misleading zero.
- The statusbar header now displays the current git branch in a soft pastel green, so you always know which checkout you are working in.

### Fixes
- Copying selected transcript text now works over SSH and inside terminal multiplexers: the terminal clipboard transport (OSC 52) is used when no native clipboard is available, native clipboards without write support no longer abort the copy, and you get a single clear notice only when no clipboard transport exists at all.
- Autocomplete suggestions now expand to the full available width, so long `@`-paths and commands are no longer truncated to a narrow column, and the highlighted entry is emphasized across its entire row — the current selection is instantly visible.
- Statusbar secondary rows were re-ordered for readability: the active permission mode leads, provider quota windows (including weekly/monthly) are grouped together, and remaining metrics keep their reported priority order.
- The average speed in the statusbar is now a true weighted rate (total output tokens over total decode time), so bursts of short tool-call rounds no longer inflate the reported average.
- Live activity entries no longer show a redundant "1" next to running agents (now `⚡ agent(name) · ...`).

## 0.10.1 (2026-10-17)

## Bun Ver.（cetas-bun）

### Fixes
- Mouse text selection in the transcript works reliably again: dragging highlights exactly the characters you select — the highlight stays visible even inside colored Markdown output — and releasing copies precisely that range instead of the whole message.
- Finishing a selection now always clears the highlight and copies your text, including on terminals that report the mouse release without a button code, and a plain click no longer leaves inverse-video residue behind or copies anything.
- Backwards and multi-line drags copy the selected lines in the right order, and drags spanning several messages still copy each message in full — even parts currently scrolled out of the virtualized viewport — without rendering off-screen history just to complete the copy.

## 0.10.0 (2026-10-17)

## General

## Bun Ver.（cetas-bun）

### Feats
- Long sessions stay fast at any size: the transcript is now rendered through a virtual engine, so scrolling, resizing, and modal overlays only process what fits on your screen instead of the whole history — 10k-message sessions scroll smoothly, resume and rewind are instant, streaming Markdown renders incrementally (only the active block re-renders), and leaving the fullscreen view keeps your normal terminal scrollback intact.
- Search now covers the entire session, including text inside collapsed or off-screen tool results, with wraparound navigation and exact-match highlighting; select text with the mouse across message boundaries and copy exactly what you selected, or copy a message's source text directly.
- A new responsive two-tier statusbar leads with your model and reasoning effort plus the active model manager, surfaces rate-limit/reset and quota information right after, and keeps git branch and context usage in view — readable at any terminal width and colored from your terminal's own palette.
- Subagent runs, their pending questions, wakeups, and waiting results now share one compact Live Activities region — when a child agent asks you something, its question appears right there instead of scrolling away in the stream.
- Cetas now reports its agent state (working, waiting for your answer, waiting for authentication) to compatible terminals, so you can tell the agent is blocked on you without watching the session.
- New `/manager` command switches between the built-in providers and the Magpie gateway: switching atomically recomposes the agent with rollback on failure, each manager keeps its own model and reasoning-effort selection, and `/status` names the active manager. Magpie setup lives entirely in `/login` — local or remote gateway address typed in plain sight with only the key masked, credentials verified before anything is saved, and the model picker grouped by gateway owner with selectable routing groups.
- The `/quota` overlay shows each provider's real quota windows — plan, account, balance, per-window usage, pool sharing, unlimited flags, and reset times — and refreshes only on request via `/quota refresh`, with cached readings marked as such instead of posing as live data.
- Resuming a session restores the model and reasoning effort that produced its last turn, so picking up earlier work no longer silently runs on whatever model happens to be selected.
- Delegated subagents are manager-aware: the manager's model catalog is loaded at startup, so child agents work immediately after you switch to Magpie.

### Fixes
- Search no longer skips matches near the transcript ends (wraparound corrected) and highlights only exact visible matches.
- Your scroll position no longer jumps when earlier messages resize or their heights are re-measured, and copy failures are reported instead of failing silently.
- Exiting the fullscreen transcript no longer replays the session into your main scrollback.
- Dismissing the quota overlay releases the input lock, so the UI no longer stays stuck behind a modal veil.
- Codex WebSocket connections now deliver a usage-limit notice that arrives just before the connection closes as a proper rate-limit message instead of a generic transport error.
- Shell commands run in their own process group: cancelling a command or quitting kills the whole child tree instead of leaving orphaned background processes, and fatal shell failures surface cleanly instead of hanging the UI.
- The delegation tool is now offered only when a runnable child runner binary actually exists, so the agent never picks a delegate command that cannot start.
- Model-manager switching is safe under pressure: turns and commands are blocked during the handoff, gateway configuration is serialized against running turns, concurrent switches are guarded, a failed Magpie setup rolls back completely, and Magpie reconnects correctly after switching managers away and back.
- Model-group labels supplied by a gateway are sanitized before display.
- Image attachments now work when the terminal runs through Node (npm install).
- Local commands like `/quota` and `/status` appear in slash autocomplete again.
- The autocomplete popup renders above the composer with a background derived from your terminal's actual colors, and extreme terminal widths no longer break redraws.

## 0.9.1 (2026-10-15)

## Bun Ver.（cetas-bun）

### Feats
- Subagent questions now surface right in the stream: when a spawned subagent parks a question, its run card shows exactly what it asks — free-text input, a yes/no confirm, or a select with options — and the run status switches to "? waiting your answer", so you can tell a child is blocked on you rather than still working.
- Your replies to subagents are now on the record: each answer produces a dedicated transcript entry showing the question and the submitted answer side by side, both live and when replaying a saved session, replacing the bare "answer accepted" line.

### Fixes
- Fatal host faults no longer leave a frozen terminal: cetas now restores the terminal, releases background resources, logs full crash details, and exits with a clear pointer to restart and pick up your persisted session — instead of lingering as an unresponsive screen; cleanup failures during a crash no longer cascade, and a broken output pipe (e.g. a detached terminal) is detected instead of erroring repeatedly.

## 0.9.0 (2026-10-15)

### Added
- add opencode-go provider and update related tests and imports (37e52d4)
- implement version check and update notification system (f69e71c)

## 0.8.1 (2026-10-12)

## General

### Feats
- Cetas now knows each model's real context window instead of guessing: capacity is resolved from your own `context_window` setting, provider discovery, the on-disk provider cache, or a models.dev lookup cached to `~/.cetas/models_dev.json`. Auto-compact and context budgeting now run against the true window — previously, models whose providers didn't report a window had none — and an unverified 500k fallback is now labeled as such instead of being shown as fact.
- DeepSeek, Z.AI, and OpenAI-compatible provider catalogs now ship context-window metadata for their models.

### Fixes
- A `settings.json` saved with a leading UTF-8 BOM no longer breaks startup or model selection.

## Bun Ver.（cetas-bun）

### Feats
- `/model` and `/status` show the active model's context window together with where it came from (configured, provider, cache, or unverified fallback), and metadata refreshes automatically at startup, after login, and when you open the model picker — so newly released models get real windows without reinstalling.
- Subagents inherit the same model metadata, so delegated swarms budget and report context against the correct window too.
- Plan mode is smarter and safer: shell commands are judged by where they write, not by a command-name denylist. Scratch work into `/tmp` and `/dev/null` (including `tee`, `touch`, `cp`, even `rm -rf` of `/tmp` paths) runs freely while planning, workspace `.md` notes stay writable, and any command that could write outside those areas is stopped before it runs.

### Fixes
- A missing `~/.cetas/settings.json` now starts you with first-use defaults instead of failing, so fresh installs and Windows-edited settings files both load cleanly.
- The welcome banner's logo no longer renders with misaligned rows.

## ACP Ver.（cetas-acp）

### Feats
- Context usage reported to your editor is now computed from the active model's real context window (provider-reported, cached, models.dev, or your configured override), instead of only appearing when discovery happened to include one.
- Plan mode gets the same write-destination analysis: investigation commands run freely, scratch writes to `/tmp` and `/dev/null` are allowed while planning, and anything that could modify files outside the writable areas is rejected.

## Run Ver.（cetas-run）

### Feats
- One-shot runs now budget context against each model's true context window, so auto-compact engages at the right point even for models whose providers don't report capacity.
- Known context windows survive offline restarts by being restored from the provider cache.

## 0.8.0 (2026-10-12)

### Added
- [cetas-js] feat: add unit and e2e test scripts to package.json (d8da924)
- [cetas-js] feat: add test channel runner for unit and e2e tests (19e69b6)
- [cetas-js] feat: refresh Cetas identity, README, and terminal welcome (3eac969)
- [cetas-js] feat: remove unused (7e0ea99)
- [cetas-js] feat: remove unused imports from moon.pkg and update subproject commit reference (8dbeb26)
- [cetas-js] feat: update wakeup header terminology to reflect pending delivery status (a77d306)

## 0.7.0 (2026-09-30)

## General

### Feats
- Your saved model choice is never silently swapped anymore.

## Bun Ver.（cetas-bun）

### Feats
- Configure your subagent fleet from `~/.cetas/settings.json`: a new optional `subagent` section lets you restrict which model slots and reasoning efforts subagents may use, pin a default subagent model, and cap swarm size, per-group/global concurrency, timeouts, and spawn budget.
- Subagent kinds can now pin a reasoning effort.
- OpenAI/Codex model lists now survive offline.

### Fixes
- Switching models while a rate-limit retry is scheduled now cancels the stale follow-up before the switch, so an outdated retry can no longer fire after you've moved to another model or duplicate your requests.

## ACP Ver.（cetas-acp）

### Feats
- Startup now honors your saved model.
- OpenAI/Codex catalogs rebuild from cached discovery records, so the full model list — not just a single static model — is available offline after a prior refresh.

### Fixes
- Every ACP session now holds its own agent task scope for its whole lifetime, so background and delegated work can be submitted from the first prompt and is shut down cleanly when the session retires.

## Run Ver.（cetas-run）

### Feats
- Log in from the terminal: `cetas-run --login [provider]` runs the full authentication flow standalone, saves credentials to the shared Cetas home, refreshes the model catalog, and lets you pick your initial model (auto-selected when only one is available). Wasm builds get clear guidance to log in via Cetas `/login` with the same home.
- cetas-run is now published on Mooncakes: run one-shot turns anywhere with `moonx colmugx/cetas-run -- --yolo -- "your task"` — built for scripts, CI pipelines, agent swarms, and sandboxed MoonX execution.
- Friendlier first run: startup creates a minimal `~/.cetas/settings.json` with an onboarding guide, full `--help` output, and credentials shared with Cetas — if you're already logged in elsewhere, just retry your task.

### Fixes
- Reliable process exit codes on both native and wasm builds.

## 0.6.0 (2026-09-29)

## Bun Ver.（cetas-js/cetas-bun）

### Feats
- Rich media attachments are now first-class.
- Compaction and token estimation understand attachments, so context budgeting stays accurate in media-heavy sessions.
- Subagents report detailed background-task exit states, making parallel delegated work easier to trust and debug.
- Provider login is hardened with Node.js crypto-backed UUID generation.
- The lazytools gateway now tracks usage across every terminal tool event for more accurate stats.
- The default permission mode is now `yolo` — fewer approval interruptions out of the box.

### Fixes
- Responses-API providers encode assistant content as `output_text` for maximum compatibility.
- Turn status is correctly restored after running a mid-turn command, and approvals are now scope-honest.
- Image array validation failures no longer surface as spurious protocol errors in the event bridge.
- Permission grants are labeled by scope with an explicit tool-level grant option.

## ACP Ver.（cetas-acp）

### Feats
- Tool outcomes can now carry attachments through the ACP bridge, so editors like Zed receive full-fidelity results.
- Permission requests carry scopes, giving clients finer-grained approval decisions.
- Transient model failures are automatically classified and retried.
- Compaction and token estimation handle messages with attachments.
- The default permission mode is now `yolo`.

### Fixes
- Permission session grants are labeled by scope, with an explicit tool-level grant for precise control.

## Run Ver.（cetas-run）

### Feats
- One-shot session transcripts (JSONL) support media attachments end-to-end.
- Transient model failures are automatically classified and retried, keeping scripted runs resilient.
- Compaction and token estimation account for messages with attachments.
- Delegated work via herdr honors a `parent_yolo` setting, so sub-tasks inherit your autonomy preference.
- The default permission mode is now `yolo`.


## Memoh Ver.（cetas-memoh）

### Feats
- ACP session controls now expose model and reasoning-effort selection, with runtime context-window accounting refreshed when the active model changes.
- `cetas-memoh` is now part of the Cetas release train, with versioned Linux, macOS, and Windows binaries included in release artifacts.

### Fixes
- User cancellations now settle as ACP `cancelled` instead of being reported as application failures.
- Failed session construction now closes the Memoh Tools MCP bridge before returning, avoiding leaked connections during startup failures.

## 0.5.3 (2026-09-27)

## Bun Ver.（cetas-js/cetas-bun）

## ACP Ver.（cetas-acp）

## Run Ver.（cetas-run）

## 0.5.3 (2026-09-27)

## Bun Ver.（cetas-js/cetas-bun）

## ACP Ver.（cetas-acp）

## Run Ver.（cetas-run）

## 0.5.2 (2026-09-27)

## Bun Ver.（cetas-js/cetas-bun）

### Feats
- Plan reviews no longer expire.
- plan results now keep the full plan readable after your decision — expand with ctrl+o to re-read the accepted, revised, or dismissed plan.
- Sessions get stable, metadata-backed automatic titles.

### Fixes
- Plans are saved to disk the moment they are submitted, so a dismissed, failed, or unanswered review still leaves the plan text on file instead of losing it.

## ACP Ver.（cetas-acp）

### Feats
- Session titles advertised to ACP clients are now metadata-backed and stable — user-chosen names take priority, older sessions fall back to a legacy first-message title.
- Plan mode is now a proper write gate: its enter/exit tools bypass the permission prompt, while all other tools keep flowing through the permission policy.

### Fixes
- Plans are saved to disk the moment they are submitted, so a dismissed, failed, or unanswered review still leaves the plan text on file instead of losing it.

## 0.5.1 (2026-09-26)

## Bun Ver.（cetas-bun）

### Feats
- Subagents are now owned by the Bun runtime.

### Fixes
- Child agent tool construction no longer leaks the wrong filesystem.
- Memory extension MCP calls now report detailed, phase-aware failure reasons.

## ACP Ver.（cetas-acp）

### Feats
- Dynamic context window updates.

### Fixes
- The subagent tool is no longer part of the ACP tool catalog.
- Memory extension MCP calls now report detailed, phase-aware failure reasons.

## 0.5.0 (2026-09-25)

## Bun Ver.（cetas-js/cetas-bun）

### Feats
- Isolated subagents are now wired into the JS/Bun host.
- Plan mode gets first-class UI.
- Codex OAuth credentials are renewed automatically at load time.
- Shell execution is fully cancellable with graceful termination followed by a hard-kill fallback, and shell runtime handling across the host is more robust.
- Zcode delegation now supports background execution with proper task management, so long delegations keep the conversation responsive.
- The stats panel now reports token accounting and cache-aware usage, distinguishing unknown from genuinely zero cache telemetry.
- Skills get semantic search.
- The model now adjusts reasoning effort per call via a DecisionPort, spending tokens where they matter.
- AskQuestion gains lifecycle management with an optional UI port for cleaner interactive prompts.
- Tool outputs across the built-in toolkit are now bounded and compacted, dramatically cutting context token waste per turn.
- MCP external tool schemas and results, memory tool outputs, and deferred-tool payloads are capped and compacted, keeping long sessions lean.
- Subagents gained a global concurrency cap and a fresh per-run spawn budget, so long-lived sessions never silently exhaust their delegation allowance.
- Prompt-cache rejection state is now shared and preserved across rebuilds, protecting your cache hit rates.
- The herdr channel adds regex matching and background delegation, with restored resident delegation strategy and deferred-tool guidance.
- The lazy-tools meta layer keeps stable manifest surfaces and falls back to semantic DecisionPort matching when tool discovery is ambiguous.
- OpenCode Zen model retrieval is now async and more reliable for live catalog refreshes.

### Fixes
- Invalid CLI flag values now fail fast with clear error messages instead of confusing failures, and session management is steadier.
- Oversized prompt-cache keys are now hashed instead of rejected outright.

## ACP Ver.（cetas-acp）

### Feats
- Isolated subagents are now available over ACP.
- A new `auto` permission mode joins readonly / workspace_write / interactive / yolo, letting a DecisionPort preapprove safe actions automatically.
- Agents now stream thought chunks to the client immediately via `push_agent_thought_chunk`, so you see reasoning as it happens.
- Session renaming lands as a slash command: `/name <title>` retitles the persisted session and pushes the new name straight to your client.
- Codex OAuth credentials renew automatically at load time, with a full OAuth transport for the OpenAI provider.
- Shell execution is fully cancellable with graceful termination and a hard-kill fallback.
- Zcode delegation supports background execution with proper task management.
- Skills get semantic search, and the lazy-tools layer falls back to semantic matching for tool discovery.
- The model adjusts reasoning effort per call via a DecisionPort; `auto` permission mode is backed by tightened DecisionPort preapproval.
- AskQuestion gains lifecycle management with an optional UI port.
- Built-in tool outputs are bounded and compacted, along with MCP schemas and memory tool results, to cut context waste.
- Subagents gained a global concurrency cap and a fresh per-run spawn budget per turn.
- Prompt-cache rejection state is shared and preserved for providers.
- User request lifecycle events are now ingested into the ACP bridge for more accurate client state.

### Fixes
- Cancelled turns no longer leave the model transport in a broken state; cancellation handling is cleaner end to end.

## Run Ver.（cetas-run）

### Feats
- cetas-run is now part of the release pipeline and published.
- A new `auto` permission mode is available via `--permission auto` (and `--yolo` remains for unattended runs), backed by DecisionPort preapproval.
- Shell execution is fully cancellable with graceful termination and a hard-kill fallback.
- Skills get semantic search, and the lazy-tools layer falls back to semantic matching for tool discovery.
- The model adjusts reasoning effort per call via a DecisionPort.
- AskQuestion gains lifecycle management for cleaner interactive prompts.
- Prompt-cache rejection state is shared and preserved for Kimi, OpenRouter, and OpenAI-compatible providers.

### Fixes
- Invalid CLI flag values now produce clear error messages instead of silent misbehavior, and run-loop session handling is more reliable.

## 0.4.0 (2026-09-11)

## Bun Ver.（cetas-js/cetas-bun）

### Feats
- Model picker now shows provider quota windows and per-model pricing badges so you can pick the right model before spending tokens.
- Faster app launch when opening the model picker.
- New `/model quick-pick` command groups models by usage limits, balance, and other quick figures for one-keystroke switching.
- DeepSeek models gained explicit reasoning-effort levels and built-in pricing information.
- Herd progress reporting now runs on a dedicated delegate with a full JS backend channel for the bun terminal UI.
- The rtk command wrapper gained dedicated rewriter backends per runtime for more reliable command execution.

## ACP Ver.（cetas-acp）

### Feats
- DeepSeek models gained explicit reasoning-effort levels and built-in pricing information.

## Run Ver.（cetas-run）

### Feats
- Herd progress reporting now runs on a dedicated delegate with a native backend channel for one-shot runs.

## 0.3.2 (2026-09-09)

## Bun Ver.（cetas-js/cetas-bun）

### Feats

- Update package configurations to support native and JS targets

### Fixes

- Update posoco dependency to 0.15.0 and clean up unused imports in extensions
- Remove strconv dependency and fix string conversion in the Kimi extension usage reporting
- Update DeepSeek reasoning effort values to include `low` and improve model catalog handling

## ACP Ver.（cetas-acp）

### Feats

- Update package configurations to support native and JS targets

### Fixes

- Update posoco dependency to 0.15.0 and clean up unused imports in extensions
- Wrap libc system calls in a prefixed shim to avoid prototype collisions on Linux
- Remove strconv dependency and fix string conversion in the Kimi extension usage reporting
- Update DeepSeek reasoning effort values to include `low` and improve model catalog handling

## Run Ver.（cetas-run）

### Feats

- Rework output handling with StreamPrinter for clean stdout output
- Update package configurations to support native and JS targets

### Fixes

- Update posoco dependency to 0.15.0 and clean up unused imports in extensions
- Wrap libc system calls in a prefixed shim to avoid prototype collisions on Linux
- Remove strconv dependency and fix string conversion in the Kimi extension usage reporting
- Update DeepSeek reasoning effort values to include `low` and improve model catalog handling

## 0.3.1 (2026-09-09)

## Bun Ver.（cetas-js/cetas-bun）

### Feats
- Session titles are now generated and managed, with improved in-app session management
- New `posoco-ext-stats` extension providing speed metrics and cache accounting
- Zcode task delegation and tool integration
- Companion path resolution, session renaming, and project directory handling in session management
- Enhanced context state management with a new ctx segment
- Cross-platform user home resolution for more reliable configuration paths

### Fixes
- Stats reporting improvements
- MCP user `mcp.json` path handling on the user level
- More informative webfetch error messages for blocked hosts
- Statusbar now correctly reports valued segments
- Improved prompt cache key handling for better cache reuse

## ACP Ver.（cetas-acp）

### Feats
- Per-project session storage and slash command handling
- Session info updates surfaced to clients
- Zcode task delegation and tool integration
- Companion path resolution, session renaming, and project directory handling in session management
- Enhanced context state management with a new ctx segment
- Cross-platform user home resolution for more reliable configuration paths

### Fixes
- MCP user `mcp.json` path handling on the user level
- More informative webfetch error messages for blocked hosts
- Improved prompt cache key handling for better cache reuse
- More robust SSE stream processing and error handling for responses-based models

## Run Ver.（cetas-run）

### Feats
- Enhanced JsonlObserver and TraceObserver for improved event streaming
- Enhanced context state management with a new ctx segment
- Cross-platform user home resolution for more reliable configuration paths

### Fixes
- MCP user `mcp.json` path handling on the user level
- More informative webfetch error messages for blocked hosts
- Improved prompt cache key handling for better cache reuse
