# Devlog

## fix(core): reconcile permission results across partial hooks

`PENDING` | 2027-01-01

- **Changes**: Match an unresolved input-based permission to the same tool and input when a result supplies a call ID. Keep missing Windsurf paths and commands absent.
- **Reason**: Claude can miss a start or rewrite arguments after it. Windsurf may omit the command on completion.
- **Result**: Reproduced both permission cases and a Windsurf command left running. `make test` passes 39 + 299 tests.

## fix(core): match tool results to their originating calls

`e246109` | 2027-01-01

- **Changes**: Match a supplied call ID exactly. Results without an ID require a single running call in the same subagent with the same tool and, when present, input.
- **Reason**: A repeated result for A could finish a parallel call B, clear its permission and replace its output.
- **Result**: Reproduced the mix-up across a SQLite reopen. `make test` passes 39 + 297 tests, including duplicate, stale, ambiguous and ID-less results.

## chore(release): bump to 0.2.10

`c98f895` | 2026-12-08

- **Changes**: Cut `## [0.2.10] - 2026-12-08` in `CHANGELOG.md`, bumped `Resources/Info.plist` to `0.2.10` (build `14`), and backfilled commit hash `f88272b` on the previous devlog entry.
- **Reason**: Release v0.2.10 shipping DeepSeek dsh native Cordis plugin, browser-connected web jump, and projcache/plugin subagent folding, Cursor real titles/migration/hook fixes, Antigravity offscreen Hub AX picker jump, and 2d/3d reviewed-session retention options.
- **User feedback**: "发版。"
- **Result**: Ready to merge `develop` → `main` and publish GitHub Release `v0.2.10` signed by team `5KZD8GBF7G`.

## fix(deepseek): fold dsh subagents via session_projcache and harden native plugin

`f88272b` | 2026-12-08

- **Changes**:
  - Extended `DeepSeekIndex` (`Sources/YaaCore/DeepSeekIndex.swift`) to parse `rows.subagentCatalog` (walking dsh's multi-chunk `ChunkedList` `head -> previous`) and each session's own `rows.subagent.val.identity` / `subagentTiming.descriptorSeen` while respecting `record.identity.inheritedEventCount` (`seq >= inheritedEventCount`, matching `dsh`'s `session.isOwnSeq` rule so ordinary user forks of subagents stay top-level). Added canonicalized symlink-safe caching (`ioLock` serialized scans + memory-only `cachedParentLink` for `@MainActor` hot paths), multi-hop `parentLink(for:)` with cycle refusal, `markKnownSubagent(_:)`, `DeepSeekIndex.unresolvedParentKey`, and `preferredTitle` (preferring subagent descriptor/catalog labels over truncated prompts).
  - Added `Normalizer.legacyDeepSeekSubagentId(_:)` (`Sources/YaaCore/Normalizer.swift`) to catch legacy `@deepseek-ai/dsh-hooks-claude-code` `SubagentStart` / `SubagentStop` payloads (which pass the child ID as both `session_id` and `agent_id`) without attaching a subagent to itself, and updated `CallerLink.rootCaller` (`Sources/YaaCore/Models.swift`) to keep resolving past `DeepSeekIndex.unresolvedParentKey`.
  - Wired `.deepseek` subagent folding into `AppModel` (`Sources/YaaKanban/AppModel.swift`): startup `syncAllDeepSeekSubagents()` before `beginActivity()` (mutating `sessions` + `markUnsaved` directly so `meta["heartbeat"]` is never clobbered), live `ingest()` hint + memory-only parent linking, off-main-thread `syncDeepSeekMetadata` catalog refresh + upgrade from `unresolvedParentKey` to concrete root parent (preserving clean subagent titles), `scan()` coverage for folded `.running`/`.stuck`/`.needsInput` subagents (with recency-bounded unresolved retries), sentinel-safe `reparentChildren`, and iterative cycle-safe `jump(_:)`.
  - Hardened the native Cordis plugin in `Sources/YaaIntegrations/DeepSeek.swift`: bounded `parentOf` / `subagentLabels` caches retained across `subagent/end` and `session/disposed`, `subagent/catalog` & `subagent/descriptor` label capture, live `ctx.sessions` and unconditional `ctx.subagents.rootOf` fallback (caching `treeRoot` before disposal for cold-resumed grandchildren), and dropping unparented `origin === "subagent"` sessions instead of leaking them as standalone cards.
  - Added regression tests in `Tests/YaaCoreTests/DeepSeekIndexTests.swift` and Node.js behavioral tests in `Tests/YaaIntegrationsTests/InstallerTests.swift`; updated `CHANGELOG.md`.
- **Reason**: Two root causes combined to show `dsh` subagents (e.g. `4c5daae3-...` under `session-bcb56ea5-...`, and `dee8c01e-...` under `session-0476606e-...`) as standalone `待验收` cards: (1) existing machines still running the pre-`5cbc898` legacy `@deepseek-ai/dsh-hooks-claude-code` bundle emit standalone `SessionStart`/`UserPromptSubmit`/`PreToolUse`/`PostToolUse`/`Stop` events under each subagent's own `session_id` (and self-referential `SubagentStart`/`SubagentStop`), while `DeepSeekIndex` and `AppModel.linkParent` did not link DeepSeek subagents from `~/.dsh/storages/session_projcache`; (2) the native Cordis plugin also had latent leak paths for unparented subagents and nested/cold-resumed grandchildren after child disposal or HMR reload.
- **User feedback**: Screenshot of two `OthTok` `dsh` cards ("视频项目复盘与..." and "你是一名对抗性..."), reporting "修bug：dsh，下面是subagent".
- **Process**: Inspected live `history.sqlite`, `~/.dsh/storages/session_projcache/sessions/*.json`, compressed `session.v4.jsonl.zstd` headers, and `@deepseek-ai/dsh-subagent` / `dsh-hooks-claude-code` sources. Wrote red-first tests in `InstallerTests` and `DeepSeekIndexTests`, verified isolated `dsh web --dump-config` composition against a temp `DSH_HOME`, then ran an independent adversarial review subagent (`b7e78880`) which uncovered 4 critical, 3 medium, and 1 low issues (startup `heartbeat` clobber, inherited `subagent/descriptor` misclassifying user forks of subagents, cold-resumed grandchild `rootOf` + post-disposal `subagent_stop` drop, `.stuck`/`.needsInput` folded subagent skip in `scan()`, symlinked dir cache mismatch, main-thread disk scans & concurrent cache overwrite, `reparentChildren`/`CallerLink` sentinel handling, and cyclic catalog jump recursion) — all fixed and unit-tested. Verified `make build`, `script -q /dev/null make test` (294 tests / 47 suites), `make l10n` (525 keys / 0 problems), and `make install`.
- **Result**: Existing and newly spawned `dsh` subagents fold under their parent card with clean labels (and disappear from top-level review cards) even before updating the legacy `dsh` hook bundle, while ordinary user forks remain independent top-level cards.

## fix(antigravity): open and locate offscreen conversation picker via Hub AX instead of focus-only ⌘K

`b4ddc83` | 2026-12-05

- **Changes**:
  - Added `AntigravityWindowMatch` (`showsConversation(windowTitle:hubURLs:conversationId:conversationTitle:)` and whitespace-normalized `showsTitle(_:title:)`) and `AntigravityPickerMatch.query(forTitle:)` in `Sources/YaaCore/AntigravityIndex.swift`, plus unselected highlight-split CJK span matching in `AntigravityPickerMatch.score` (restricted to known-project targets so outside-of-project titles cannot swallow project badges).
  - Reworked `AntigravityAdapter` in `Sources/YaaKanban/TerminalJumper.swift`:
    - Open the conversation picker via the Hub toolbar's `"Search Conversations"` `AXButton` first (pure AX, avoiding `CGEvent.postToPid` `⌘K` drops and IME/focus/guest-browser pitfalls), keeping `⌘K` as a secondary fallback (while adopting any late-mounting picker before posting `⌘K`).
    - Locate the open picker dialog directly in local-origin Hub `AXWebArea`s via short-circuiting shallow BFS (`scanHubDialogsBFS`, depth ≤ 8, non-container role pruning) instead of only traversing `ancestorDialog(of: kAXFocusedUIElement)`, while leaving unrelated Hub modals (Settings, Delete, Rename) untouched and excluding remote webpages / generic localhost dev servers (`isLocalOrigin`, `hubTitleMatch`, `prioritizedHubWebAreas`).
    - Raised `enclosingWebArea` depth cap from `24` to `64` (live Antigravity `Message input` sits at depth 26) and `ancestorDialog` from `10` to `16`.
    - Prefer authoritative Hub `/c/<id>` URLs over truncated window titles for both the fast path (`windowShowsConversation`) and `waitForPickerActivation` (requiring 3 consecutive closed polls or exact Hub URL match, capped at 2 activation attempts).
    - Serialized Antigravity jumps on a dedicated `jumpQueue` with generation tracking (`reserveGeneration` / `beginGeneration` / `finishGeneration`): deduplicates rapid double-clicks on the same target, supersedes stale clicks (including slow `openApplication` launch callbacks and `selectSideQuestionTab`), and waits synchronously for `Escape` dismissal in `closePickerIfOpen` when frontmost so a superseded jump cannot close the next click's picker.
  - Added regression tests (`antigravityWindowMatchPrefersHubURLOverTitle`, CJK highlight-split & query cases) in `Tests/YaaCoreTests/ReducerTests.swift`; updated `CHANGELOG.md`.
- **Reason**: Clicking an Antigravity conversation hidden behind `"Show N More"` in the sidebar (e.g. `48f78fc6-4ae6-4dce-8a75-df3dcd1df5d3`, `"3D全场景融合优化方案"`, #10 in `LY-Analysis`) fell back to `openViaPicker` and failed 100% of the time: `postKey(0x28, .maskCommand)` (`⌘K`) did not open the picker (`dialogs=0`), and falling back to `AXPress` on `"Search Conversations"` DID open the `AXApplicationDialog` at depth 3 under the Hub `AXWebArea` but kept `kAXFocusedUIElement` on the toolbar `AXButton` outside the dialog, so `focusedPicker(of: app)` always returned `nil` and exited without even closing the dialog.
- **User feedback**: Screenshot of `3D 全场景融合优...` (`LY-Analysis`, `已验收`) with message "这个对话点不开".
- **Process**: Verified live `history.sqlite` focus history (5 clicks on `48f78fc6`, 2 on `4375bc96`, both collapsed behind `"Show 14 More"` while mounted links jumped cleanly) and live Antigravity 2.36.0 AX probes (confirming `⌘K` `dialogs=0`, `"Search Conversations"` `AXPress` opening dialog at depth 3 with `focused=AXButton`, and pure-AX button → BFS dialog → `AXSetValue("conversations:3D全场景融合优化方案")` → `AXPress(row)` navigating directly to `/c/48f78fc6-4ae6-4dce-8a75-df3dcd1df5d3` in ~350 ms even while another app was frontmost). Ran an independent adversarial review subagent (`56a5eabf`), catching 2 critical (`Escape` race on supersession / non-frontmost drop, non-short-circuiting 1,500-node BFS + redundant scans), 5 medium (`closedPolls > 0` false positive + 14× retry storm, un-gated `selectSideQuestionTab`, remote `" - Antigravity"` guest-page hijacking, non-`/c/` Home/Settings false matches, late-opening picker discarded before `⌘K`), and 3 low issues — all resolved and unit-tested. Verified `make build`, `make test` (290 tests / 47 suites passing), `make l10n` (525 keys / 0 problems across 9 locales), and `make install`.
- **Result**: Local `~/Applications/YaaKanban.app` rebuilt, signed, and installed; clicking offscreen/collapsed Antigravity conversations now jumps cleanly via the Hub Search Conversations picker.

## fix(deepseek): focus the browser connected to dsh web instead of Terminal

`61da8cd` | 2026-12-05

- **Changes**:
  - Added pure-`libproc` TCP socket discovery helpers in `Sources/YaaCore/ProcessUtil.swift` (`path(of:)`, `arguments(of:)`, `tcpSockets(of:)`, `listeningLocalPorts(of:)`, `tcpPeerPids(connectedToServerPid:ports:)`, `findListeningDshWeb()`) to discover `dsh web`'s local listening port and pinpoint whichever browser currently holds an `ESTABLISHED` connection to it (Dia, Chrome, Arc, Safari/`WebKit.Networking`, Firefox, Zen, Brave, Edge, Vivaldi, Comet, PWAs, or any other browser) without requiring Automation/Accessibility permissions or `runtime.json`.
  - Updated `DeepSeekRuntime.hasLiveWebServer` (`Sources/YaaCore/DeepSeekIndex.swift`) with a 2 s TTL fallback to `ProcessUtil.findListeningDshWeb()` when `runtime.json` is absent.
  - Added `FocusWatcher.automationStatus` (`Sources/YaaKanban/FocusWatcher.swift`).
  - Reworked `TerminalJumper.jumpDeepSeek` (`Sources/YaaKanban/TerminalJumper.swift`): never falls through to Terminal for a `dsh web` session; resolves the live connected browser(s) via TCP peer sockets; fixes AppleScript `.sdef` dictionary compilation by interpolating allowlisted literal bundle IDs (`tell application id "<bundleId>"`); adds dedicated Dia tab switching (`focus t` across `tabs of w` and `profiles of w -> tabs of prof` per `Dia.sdef`) and Arc `spaces of w` traversal; prioritizes already-allowed AppleScript -> AX window raise on connected browser (0 prompts when active tab) -> one-time Automation consent for that single connected browser only when buried in a background tab -> bringing that exact connected browser forward; opens `dsh web` in the default browser only when no browser tab is connected.
  - Added `processUtilDetectsListeningPortAndConnectedPeerPid` and `dshWebCommandMatcher` tests in `Tests/YaaCoreTests/DeepSeekIndexTests.swift`.
- **Reason**: Clicking a DeepSeek card before updating the plugin (no `runtime.json`) fell through to Terminal (`hostApp(of: agentPid)`). In addition, `tell application id bid` (variable) failed to compile browser-specific AppleScript terms (`active tab index`, `focus`, `profiles`) at runtime, Dia was misclassified as Chromium (`Dia.sdef` uses `focus t` and read-only `window.index`), and there was no way to locate whichever non-default browser (e.g. Dia) actually had `dsh web` open without pre-granted Automation permission.
- **User feedback**: "你现在打开的话只会给我打开 Terminal 这个有点离谱啊。打开 Terminal 有啥用呢？我最后还是要打开界面啊。当然这人家设计的有点麻烦，就它最终这个浏览器在哪里打开都行，这怎么办呢？想想办法"
- **Process**: Verified live `dsh web` (PID `71348`, `127.0.0.1:3080`) and connected `Dia` NetworkService helper (PID `17317` -> `Dia.app` PID `17185`) via `libproc` in ~7.2 ms; inspected `/Applications/Dia.app/Contents/Resources/Dia.sdef` and compile-verified Dia, Chrome, and Safari AppleScripts with `osacompile`. Verified `script -q /dev/null make test` (289/289 tests passing), `make l10n` (525 keys / 0 problems), and `make install`.
- **Result**: Clicking a DeepSeek card now pinpoints and raises the exact browser hosting `dsh web` (switching directly to its tab when scriptable) even before updating the plugin or when using any non-default browser, and only opens a new tab in the default browser when no `dsh web` tab is open.

## fix(deepseek): native Cordis plugin onboarding, session metadata, and web jump

`5cbc898` | 2026-12-04

- **Changes**:
  - **One-click native Cordis plugin (`I1`, `I2`)**: Replaced the legacy `yaakanban-dsh` bundle + manual `dsh plugin --profile web add file:...` approval workflow in `Sources/YaaIntegrations/DeepSeek.swift` with a single-file Cordis plugin at `~/.dsh/yaakanban/plugin.mjs` registered via a marked YAML block in `~/.dsh/cordis.patch.yml` (loaded across all `dsh` profiles and hot-reloaded by `dsh-hmr`). Added safe YAML sequence validation (`---`, column-0 `- `, refusing `...` / indented lists / CRLF / unmatched markers, preserving symlinks as `[]\n` on uninstall), legacy bundle auto-migration + `dsh plugin remove yaakanban-dsh` best-effort cleanup (`Sources/yaak/main.swift`, 20 s per-profile timeout), and `FileChange.backup = false` (`Sources/YaaIntegrations/Integration.swift`) so uninstalling `runtime.json` never creates a `.yaak.bak` copy of web launch tokens.
  - **Brand icon & card/detail display (`D1`, `D2`, `D4`)**: Added monochrome DeepSeek whale SVG (`Resources/AgentIcons/deepseek.svg`); extended `Normalizer.deepseekSchema` (`Sources/YaaCore/Normalizer.swift`), `AgentEvent.Kind.replyPreview` (`Sources/YaaCore/Models.swift`), `SessionReducer` (`Sources/YaaCore/SessionReducer.swift`), and `SessionState.toolCallCount` (`Sources/YaaKanban/SessionViews.swift`) for live titles, prompts, streaming/final reply previews, token usage, context usage, and root-folded subagents. Added read-only mtime-cached `DeepSeekIndex` (`Sources/YaaCore/DeepSeekIndex.swift`) reading `~/.dsh/storages/session_projcache/sessions/<id>.json` and coalesced off-main-thread `AppModel.syncDeepSeekMetadata` (`Sources/YaaKanban/AppModel.swift`) with `createdAt`/`modifiedAt` guards preventing stale Turn-1 leaks, live-reply truncation, and resumed-session Activity token spikes.
  - **Interactive questions & plan review (`D3`)**: Added `exit_plan_mode` (while keeping Claude Code's `ExitPlanMode` as an interactive permission) to `Normalizer.askTools` and plan-heading extraction in `askText(tool:)`; updated `StuckDetector` (`Sources/YaaCore/StuckDetector.swift`) to never mark `askTools` stuck and to heal pre-existing `.stuck` top-level ask tools (without ping-ponging `.running` or promoting subagent tools). Suppressed spurious `needs_input` in `plugin.mjs` when `approval.policy === 'never'`.
  - **Click-to-open `dsh` (`J1`)**: Native plugin writes live `dsh web` server URLs to `~/.dsh/yaakanban/runtime.json` (mode `0600`, scoped inside `ctx.inject(['webApp'])` and cleaned on exit). Added mtime+TTL-cached `DeepSeekRuntime` (`Sources/YaaCore/DeepSeekIndex.swift`), `SessionState.isGone` liveness across server restarts, `TerminalJumper.jumpDeepSeek` (`Sources/YaaKanban/TerminalJumper.swift`, off-main-thread Automation check, 2 s `osascript` timeout, `missing value` guards, browser/PWA-only AX window fallback, IPv6/loopback origin matching, non-Wave `bringForward()`), and a dedicated DeepSeek stopped-server alert (`AppModel.jump`) with translations across all 9 `Resources/*.lproj/Localizable.strings`.
  - Added tests in `Tests/YaaCoreTests/DeepSeekIndexTests.swift` and `Tests/YaaIntegrationsTests/InstallerTests.swift`; updated `Architecture.md`, `docs/spec.md`, `README.md`, and `CHANGELOG.md`.
- **Reason**: DeepSeek `dsh` integration previously required manual terminal commands (`dsh plugin --profile web add …`), showed a fish icon and bare folder name with no prompt/reply/tokens, flagged `exit_plan_mode` as `可能卡住`, and failed to open `dsh` when clicking cards.
- **User feedback**: "dsh接入要优化，首先现在要用户手动输入terminal就很不友好，可以点击然后自动完成。然后，显示也不对。还有一个问题 点击后dsh无法打开" + screenshot of `exit_plan_mode` marked `可能卡住`, followed by "按建议" approving `I1, I2, D1–D4, J1` (deferring `J2` client-module session switching).
- **Process**: Verified Cordis loader & `dsh-hmr` behavior against installed `@deepseek-ai/dsh` `0.2.2-rc.5`. Ran an independent adversarial code review subagent (`c940171f`), catching 4 critical + 3 medium + 2 low issues (`runtime.json.yaak.bak` token leak, `StuckDetector` ping-pong, `plugin.mjs` `webApp` scope / `approvalPolicy='never'` / leak cleanup, `syncDeepSeekMetadata` Turn-1 leak / 120-char clobber / Activity spike / fabricated `settledAt`, main-thread `AEDeterminePermissionToAutomateTarget` / missing `osascript` timeout / non-browser AX false matches / `isGone` disk thrash, YAML `---`/`...`/indent/symlink/idempotency edge cases, Claude `ExitPlanMode` regression, `dsh` cleanup hang, and gone-session Terminal alert) — all fixed and unit-tested. Verified `make l10n` (525 keys / 0 problems across 9 locales), `make test` (287 tests / 47 suites passing), isolated `DSH_HOME` end-to-end test with real `dsh web` + `dsh headless`, and `make install`.
- **Result**: Local `~/Applications/YaaKanban.app` rebuilt, signed, and running; clicking Update on DeepSeek in Settings hot-loads the native plugin into running `dsh web` without manual terminal commands.
- **Notes**: `J2` (optional `dsh.client` browser module for auto-switching active session inside an already-open SPA tab) remains deferred.

## fix(cursor): sync real titles, drop spoofed Claude hooks, and complete Cursor 3.25 tracking

`f8cc9d2` | 2026-12-02

- **Changes**:
  - **C1 (`state.vscdb` metadata)**: Added `CursorSummary` and `CursorIndex` (`Sources/YaaCore/CursorIndex.swift`, updated `Architecture.md`) to read Cursor's real sidebar title, status, `contextTokensUsed`, `contextTokenLimit`, and workspace path from `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` (`cursorDiskKV`, single-key `WHERE key = ? AND json_valid(CAST(value AS TEXT))` with single-parse multi-path `json_extract`, DB + WAL stamp caching, monotonic stamp guards, transient `SQLITE_BUSY`/`SQLITE_LOCKED` tolerance, and `TranscriptPeek.clip` title truncation). Wired coalesced off-main-thread `AppModel.syncCursorMetadata` (`Sources/YaaKanban/AppModel.swift`) at launch (20 most recent Cursor sessions), on `beforeSubmitPrompt`/`stop`, and in `scan()` for active/untitled/recent (`< 600s`) Cursor sessions.
  - **C2 (`move_agent_to_root` predecessor convergence)**: Added `CursorIndex.migratedPredecessors` + `AppModel.reconcileCursorMigrations` to silently dismiss live unpinned predecessor Cursor cards aborted right after `move_agent_to_root` once a newer Cursor session replaces them (deterministic ordering, two-phase candidate collection preventing mutual dismissal, exact title match or differing-cwd empty-prompt fallback, respecting `restoredAt >= moveAt` and later/same-timestamp tools). Placed launch reconciliation after `beginActivity()`, `tick()`, `syncLanes()`, and `Wire.drainSpool` so `meta["heartbeat"]` is never clobbered.
  - **C3 (duplicate `claude-code` hooks)**: Added `Normalizer.isCursorSpoofedClaudeHook` (`Sources/YaaCore/Normalizer.swift`) and an early pre-trim drop in `Sources/yaak/main.swift` to ignore `~/.claude/settings.json` hook invocations fired by Cursor 3.25+ (`cursor_version` present on stdin JSON).
  - **C4 (`AskQuestion` + `postToolUseFailure`)**: Updated `Normalizer.cursorSchema` and `askText` (`Sources/YaaCore/Normalizer.swift`) so `preToolUse` on `AskQuestion`/`AskUserQuestion` transitions to `.needsInput` reading `questions[0].prompt` and `title`, and `postToolUseFailure` extracts nested `error.message`; added `postToolUseFailure` to `CursorIntegration.events` (`Sources/YaaIntegrations/JSONHooks.swift`) while intentionally omitting `sessionEnd` (Cursor IDE shares one extension-host PID across chats).
  - **C5 (`stop` token usage)**: Added `AgentEvent.Kind.usageDelta` (`Sources/YaaCore/Models.swift`), `SessionReducer` accumulation with duplicate-stop guards (including `turns.isEmpty`), inclusive/exclusive cache deduction in `Normalizer.cursorSchema`, and live `Activity.tokenDelta` counting for Cursor past the 10-minute `freshSession` window (`Sources/YaaCore/Activity.swift`).
  - **C6 (Cursor `.jsonl` transcripts)**: Extended `TranscriptPeek` (`Sources/YaaCore/TranscriptPeek.swift`) to parse Cursor `role: "user"|"assistant"` JSONL lines, unwrap balanced trailing `<user_query>…</user_query>` only on Cursor lines (`j["type"] == nil`), skip title/head scanning when `readTitles: false`, and wired `ClaudeSessionScanner` (`Sources/YaaKanban/ClaudeSessionScanner.swift`, keyed by `s.id` with `!p.isEmpty` guards) and `AppModel.scan()` (preserving `peek.title` and `peek.lastPrompt` on merge).
  - Added `CursorIntegrationTests` in `Tests/YaaCoreTests/ReducerTests.swift` and updated `Tests/YaaIntegrationsTests/InstallerTests.swift`, `docs/spec.md`, and `CHANGELOG.md`.
- **Reason**: Cursor 3.25.9's `MCP:move_agent_to_root` split the user's `OthTok project development` chat from `87092bd0` (`.cursor`, aborted) into `b7de98fa` (`OthTok`, empty initial prompt) while YaaKanban never read Cursor's real sidebar title from `state.vscdb`, making the running chat look missing under the wrong prompt text. Live diagnosis also uncovered Cursor 3.25.9 firing `~/.claude/settings.json` hooks alongside `~/.cursor/hooks.json`, unhandled `AskQuestion` (`questions[0].prompt`) and `postToolUseFailure`, ignored `stop` token counts, and unread Cursor `.jsonl` transcripts.
- **User feedback**: "cursor运作有问题，这个实际上在运行但是现在没显示。" (with screenshot of `OthTok project development` running in Cursor sidebar), followed by "按建议" approving C1–C6.
- **Process**: Diagnosed against live Cursor 3.25.9 `state.vscdb` (benchmarked 3.83 s for prefix scan vs 3.4 ms for single-key `json_extract`) and `history.sqlite`. Ran an independent adversarial code review subagent that caught 6 P0/P1 bugs and 3 P2 issues (pre-`beginActivity()` heartbeat clobber, `sessionEnd` shared-PID eviction/CLI-resume breakage, `migratedPredecessors` title-load race / mutual-dismissal / `restoredAt` / same-timestamp-tool bugs, malformed BLOB `SQLITE_ERROR` batch poisoning, `Activity.tokenDelta` >10m Turn-1 drop, duplicate stop on empty turns, exclusive Anthropic token underflow, `<user_query>` unwrapping on Claude prompts / `<attached_files>`, and uncoalesced `syncCursorMetadata` + 256 KB head reads) — all fixed and covered by unit tests. Verified `make build` (0 new warnings), `script -q /dev/null make test` (36 + 280 = 316 tests / 50 suites passing), `make l10n` (524 keys / 0 problems across 9 locales), and `make install` (signed by team `5KZD8GBF7G`).
- **Result**: Installed `~/Applications/YaaKanban.app` immediately synced real Cursor titles (`OthTok project development`, `Video access inquiry`) in live `history.sqlite` and is listening cleanly on `yaak.sock`; Settings › Agent integrations › Cursor offers one-click Update to add `postToolUseFailure` while all other fixes are live immediately.
- **Notes**: `sessionEnd` must stay out of `CursorIntegration.events` unless `isLive` and `isGone` are redesigned for multi-chat shared-PID Cursor IDE windows.

## feat(settings): add 2d and 3d reviewed-session retention options

`f09a1c9` | 2026-12-02

- **Changes**:
  - Added `Attention.retentionChoices` (`[240, 480, 720, 1440, 2880, 4320]`), `Attention.defaultRetentionMinutes` (`1440`), and `Attention.snapRetention(_:)` in `Sources/YaaCore/Models.swift`; wired `Preferences` (`Sources/YaaKanban/Preferences.swift`) to use them.
  - Updated `SettingsView.duration(_:)` (`Sources/YaaKanban/SettingsPage.swift`) to format whole multi-day durations (`>= 2880` min) as `"%lld d"`, wrapped the retention row in `ViewThatFits(in: .horizontal)` with a narrow-window fallback, and tightened `Segmented` horizontal padding for 5+ items with `.lineLimit(1)` (`Sources/YaaKanban/DesignSystem.swift`).
  - Added `"%lld d"` translations across all 9 `Resources/*.lproj/Localizable.strings`, added unit tests in `Tests/YaaCoreTests/ReducerTests.swift`, and updated `docs/spec.md` and `CHANGELOG.md`.
- **Reason**: Users who want reviewed (`已验收`) cards to remain on the board across multi-day work stretches were capped at 24 hours.
- **User feedback**: "新增允许自动清理已验收任务时间到2d 3d。现在最高24h。"
- **Process**: Verified `make build` (0 new warnings), `make test` (via `zsh -m -c 'make test'` so `WaveRPCTests.shellAtPromptNeedsAShellInTheForeground` runs in its own foreground pgrp; 36 + 274 tests all passing), `make l10n` (524 keys / 0 problems across 9 locales), `make install` (signed by team `5KZD8GBF7G`), and inspected rendered `settings-alerts.png` via `yaak snapshot` confirming clean single-row alignment for all 6 options (`4 小时`–`3 天`).
- **Result**: Reviewed-session auto-clear retention now supports 4h / 8h / 12h / 24h / 2d / 3d (defaulting to 24h) and local `~/Applications/YaaKanban.app` is rebuilt and running.

## chore(release): bump to 0.2.9

`3982821` | 2026-11-29

- **Changes**: Cut `## [0.2.9] - 2026-11-29` in `CHANGELOG.md` (polishing the Antigravity summary line), bumped `Resources/Info.plist` to `0.2.9` (build `13`), and backfilled commit hash `5874c7b` on the previous devlog entry.
- **Reason**: Release v0.2.9 shipping Antigravity App/CLI/IDE support, new-agent hook detection reminders, the 2-column Agent integrations grid, and host-app jump liveness fixes.
- **User feedback**: "帮我发版，主要优化就是支持了Antigravity"
- **Result**: Ready to merge `develop` → `main` and publish GitHub Release `v0.2.9` signed by team `5KZD8GBF7G`.

## fix(antigravity): check host desktop app instead of stale daemon PID for jump liveness

`5874c7b` | 2026-11-29

- **Changes**:
  - Added `SessionState.isCodexApp` and `SessionState.isGone(isProcessAlive:isHostAppRunning:)` (`Sources/YaaCore/Models.swift`): persistent desktop-app sessions (`isAntigravityApp` and `isCodexApp`) check whether their host desktop app is running rather than whether their recorded backend daemon `agentPid` is still alive, while CLI sessions (including `agy` CLI and terminal Codex) continue checking `agentPid` and `.ended` sessions stay gone.
  - Added `TerminalJumper.codexRunningApp(for:)` and `TerminalJumper.hostDesktopAppRunning(for:)` (`Sources/YaaKanban/TerminalJumper.swift`), filtered `!$0.isTerminated` in `antigravityRunningApp(for:)`, and prioritized `codexRunningApp(for:)` ahead of `hostApp(of: agentPid)` in `jump(to:)` so stale-PID reuse cannot misroute Codex App clicks.
  - Updated `AppModel.isGone(_:)` (`Sources/YaaKanban/AppModel.swift`) to delegate to `SessionState.isGone`, and guarded `AppModel.jump(_:)` so desktop-app sessions that inherited Wave environment variables never fall into the expired-Wave-token alert when their desktop app is closed.
  - Added unit tests `desktopAppLivenessFollowsHostAppNotStalePid` in `Tests/YaaCoreTests/ReducerTests.swift`; updated `CHANGELOG.md`.
- **Reason**: Antigravity Desktop App / IDE (and Codex Desktop App) host all conversations under one shared backend daemon (`language_server` / app-server). After a Mac reboot or app restart, the app launches with a new daemon PID while every conversation remains visible in its sidebar, but pre-restart sessions in `history.sqlite` still carried the old dead `agentPid` (33 of 38 active idle Antigravity cards on live DB had dead PID `5094` vs current `1489`). `AppModel.isGone` checked only `ProcessUtil.isAlive(agentPid)` and popped up `"Antigravity 进程已不在 — 是否在 Antigravity 中打开此对话？"` on every click (and showed `"在原终端恢复"` in tooltips/menus), even though confirming ran the exact same `jumpAntigravity` path and jumped immediately.
- **User feedback**: Reported that after rebooting the Mac, clicking many Antigravity conversations prompted that the conversation was not open in Antigravity and asked whether to open it, even though those conversations were visible in Antigravity's sidebar and jumped normally on confirmation.
- **Process**: Verified live running processes (`Antigravity` PID `767`, `language_server` PID `1489`) against `history.sqlite` (33/38 active idle Antigravity sessions carrying dead pre-reboot PID `5094`, 0 top-level `ended` rows, 19/19 Codex App rows having `tty == nil`). Verified red-to-green TDD on `desktopAppLivenessFollowsHostAppNotStalePid`, `make build`, `make test` (all suites passing), `make l10n` (523 keys / 0 problems across 9 locales), and `make install`.
- **Result**: Local `YaaKanban.app` rebuilt, signed (team `5KZD8GBF7G`), and installed; clicking pre-reboot/pre-restart Antigravity App/IDE and Codex App conversations now jumps straight into the running app without a bogus confirmation prompt, while still prompting when the desktop app is actually closed.
- **Notes**: `StuckDetector.evaluate` and `AntigravityIndex.reconcile` intentionally keep checking `ProcessUtil.isAlive(agentPid)` so a crashed or reboot-interrupted mid-turn session still surfaces accurately without false background-work holds.

## fix(antigravity): fix ⌘K picker jump for virtualized offscreen conversations

`5ade525` | 2026-11-29

- **Changes**:
  - Extended `AntigravitySummary`, `AntigravityJumpTarget`, and `AntigravityIndex.readDB` (`Sources/YaaCore/AntigravityIndex.swift`) to read `project_id` and `workspace_uris`, resolve project display names via `conversations_fts` metadata rows (`chunk_index = -1`, ordered by `last_modified_time ASC` so renamed projects use the latest name; ~0.25 ms), derive standalone workspace basenames from `workspace_uris`, flag unindexed projects (`hasUnknownProject`), and return `nil` on transient SQLite errors (`SQLITE_BUSY`) so mtime cache entries are never poisoned.
  - Added `AntigravityPickerMatch` (`Sources/YaaCore/AntigravityIndex.swift`) to score and select Antigravity `⌘K` conversation picker rows across both leaf `AXStaticText` rows (`<title> [<project>] [<worktree|snippet>] [Delete Unarchive] <age>`) and structured / highlight-split child rows while rejecting prefix-colliding titles, known-wrong projects, and pagination rows.
  - Rewrote `AntigravityAdapter.openViaPicker` and shared `TerminalJumper.jumpAntigravity` (`Sources/YaaKanban/TerminalJumper.swift`): strictly filter `kAXWindowsAttribute` to real `AXWindow`s, detect Antigravity's Hub `AXApplicationDialog` + ARIA `AXComboBox` (`aria-activedescendant` moves `kAXFocusedUIElement` onto the highlighted `AXStaticText` row) without hijacking Settings/Delete/guest-browser modals, fall back to the Hub header's `Search Conversations` button when focused in a guest webview, always prefix `conversations:` (safe under Unified Search and prefix-colliding titles like `Search:`/`Files:`/`>`), bound `pressElementOrAncestor` inside the dialog, support Return confirmation, and press Escape only when we opened the picker and it remains open.
  - Added regression unit tests in `Tests/YaaCoreTests/ReducerTests.swift` (`antigravityIndexResolvesProjectDisplayNamesAndOutsideOfProject`, `antigravityPickerMatchHandlesLeafAndStructuredRows`); updated `CHANGELOG.md`.
- **Reason**: Antigravity's sidebar is a virtualized list (~24–28 mounted rows), so conversations scrolled out of the viewport (such as `AGYCLI Plugin PR Review` in `Outside of Project` at the bottom) fall back to `openViaPicker` (`⌘K`). The old picker code failed 100% of the time because it waited for `kAXFocusedUIElement` with `AXRole == AXTextField` (missing `AXComboBox` + `aria-activedescendant` focus on `AXStaticText`), missed `AXApplicationDialog`, matched strict title equality against leaf rows containing relative age suffixes (`AGYCLI Plugin PR Review 4h`), and exited without pressing Escape.
- **User feedback**: Screenshot of `AGYCLI Plugin P...` (`antigravity:c553b856-4478-41f3-9978-a9ca6c74d4ee`) with note "这个对话无法跳转。".
- **Process**: Verified live `history.sqlite` focus clicks (8 repeated clicks on `c553b856` interspersed with working top-of-sidebar jumps), live Antigravity 2.36.0 AX dumps (confirming virtualized 24–28 row sidebar, `h=1` overscan links still work via `AXScrollToVisible` + `AXPress`, and `⌘K` picker uses `AXGroup(AXApplicationDialog)` + `AXComboBox("Search for conversations...")` + leaf `AXStaticText("AGYCLI Plugin PR Review 4h")` with `aria-activedescendant`), and live `AXSetValue("conversations:AGYCLI Plugin PR Review")` filtering cleanly to 1 result. Ran an independent adversarial code review (against Antigravity `main.js` and live DB), which caught 10 edge cases (score-1/3 false positives, highlight-split spans, worktree/archived/FTS-snippet rows, Unified Search + prefix-colliding titles, Settings/Delete/guest-browser modal safety, `realWindows` phantom fallback, FTS `chunk_index = -1` scan cost + rename ordering + `SQLITE_BUSY` cache poisoning) — all fixed and unit-tested. Verified `make build` (0 new warnings), `make test` (272 tests / 45 suites passing), `make l10n` (523 keys / 0 problems across 9 locales), and `make install`.
- **Result**: Local `YaaKanban.app` rebuilt, signed (team `5KZD8GBF7G`), and installed; offscreen/unmounted Antigravity conversations (including `outside-of-project`, renamed projects, worktrees, and archived threads) now jump reliably via the `⌘K` picker fallback.
- **Notes**: Screen locked (`com.apple.loginwindow`) during the final verification phase, so post-install interactive click-through of `c553b856` via the `⌘K` picker awaits screen unlock; live `AXSetValue("conversations:AGYCLI Plugin PR Review")` and single-result `AXStaticText` rendering were verified directly against Antigravity 2.36.0 before lock.

## fix(antigravity): end killed subagents and reconcile missed-Stop idle state

`d281e2f` | 2026-11-29

- **Changes**:
  - Extended `AntigravitySummary` and `AntigravityIndex` (`Sources/YaaCore/AntigravityIndex.swift`) to read `last_modified_time` (with 4-tier SQL schema fallback keeping 7/6/3-column compatibility and rejecting Go zero timestamps), expose `isFullyIdle` (`!killed && !notFullyIdle && status == "CASCADE_RUN_STATUS_IDLE"`), and centralize lifecycle reconciliation in `AntigravityIndex.reconcile(_:summary:now:isAlive:)`:
    1. `summary.killed == true`: immediately ends active sessions (`.running`/`.stuck`/`.needsInput`) and lingering `.idle` subagents via `.sessionEnd` at `max(lastEventAt, lastTurnEnded, lastModifiedAt)` (without alerting or wiping already-idle top-level review state).
    2. Held background-work release (`not_fully_idle` cleared) and background-work re-hold (existing behavior).
    3. Missed-`Stop` fallback: settles `.running`/`.stuck` turns with no running tools once `isFullyIdle` has `lastModifiedAt > lastEventAt + 1 s` and has settled past `idleSettleGrace` (15 s) so normal `Stop`/`USER_CANCELED` hooks always win.
  - Updated `AppModel` (`Sources/YaaKanban/AppModel.swift`) to delegate Antigravity lifecycle sync (`syncAntigravityState`) to `AntigravityIndex.reconcile` and guard `ingest` against late/spooled hooks reviving already-killed conversations.
  - Added regression unit tests in `Tests/YaaCoreTests/ReducerTests.swift` (`antigravityIndexParsesLastModifiedTimestamps`, `antigravityReconcileEndsKilledSubagentsAndWorkers`, `antigravityReconcileSettlesMissedStopAndBackgroundHolds`); updated `CHANGELOG.md`.
- **Reason**: Killing an Antigravity subagent via `manage_subagents(kill)` (or `swarm(kill)`) sets `killed = 1`, `status = CASCADE_RUN_STATUS_IDLE`, `not_fully_idle = 0` in `conversation_summaries.db` without firing Antigravity's `Stop` hook. Because Antigravity conversations share one long-lived `language_server` PID, `StuckDetector` saw the process alive and flagged the already-exited subagent (`DJOneHub Reliability Auditor`, `60a787a1`) as stuck (`96 分钟无新事件`) permanently inside its parent card (`评估 djonehub 4G 接入可靠性`).
- **User feedback**: Screenshot of `评估 djonehub 4G 接入可靠性` showing stuck subagent `DJOneHub Rel... 96 分钟无新... 1时36分` with note "还有一个要修，这个subagent已经退出了。".
- **Process**: Verified live `history.sqlite`, `conversation_summaries.db`, and parent transcript `82c18eab` L122–L123 confirming `manage_subagents(Action="kill")` killed `60a787a1` at `15:07:55+08:00` (`killed=1`, `status=CASCADE_RUN_STATUS_IDLE`, `not_fully_idle=0`, no `Stop` hook, shared `language_server` PID `5094`), and audited all 108 Antigravity sessions across both DBs. Verified `make build` (0 new warnings), `make test` (all suites passing), `make l10n` (523 keys, 0 problems), `make install`, and confirmed live `history.sqlite` immediately transitioned `60a787a1` to `ended`.
- **Result**: Killed Antigravity subagents and workers end cleanly without turning stuck or lingering under their parent card; existing stuck row `60a787a1` self-healed on launch.
- **Notes**: `AntigravityIndex.parseTimestamp` handles Go's variable-length fractional seconds (0–9 digits) and filters out Go zero times (`0001-01-01 00:00:00+00:00`) found in `antigravity-cli`.

## fix(antigravity): fold tool-invoked nested agy CLI via ANTIGRAVITY_SOURCE_METADATA

`a3ed1b6` | 2026-11-29

- **Changes**:
  - Updated `CallerLink.envCaller(environment:)` (`Sources/YaaCore/Models.swift`) to extract the calling conversation ID from `ANTIGRAVITY_SOURCE_METADATA` (`tool.conversationId` / `tool.conversation_id` / top-level `conversationId` / `rootConversationId`) when `ANTIGRAVITY_AGENT=1`, before falling back to `ANTIGRAVITY_CONVERSATION_ID`.
  - Updated `AppModel.ingest` and `AppModel.linkParent` (`Sources/YaaKanban/AppModel.swift`) to resolve DB-linked Antigravity parent IDs through `CallerLink.rootCaller`, keeping subagents spawned inside a tool-invoked `agy` session folded one level deep under the visible root card.
  - Added regression unit tests and a real `yaak` CLI spool test in `Tests/YaaCoreTests/ReducerTests.swift`; updated `CHANGELOG.md`.
- **Reason**: When an Antigravity conversation invokes `agy -p` through `run_command`, `agy` overwrites `ANTIGRAVITY_CONVERSATION_ID` with its own newly created conversation ID when running its hooks, while leaving `ANTIGRAVITY_AGENT=1` and `ANTIGRAVITY_SOURCE_METADATA={"tool":{"conversationId":"<caller>",...}}` intact. Because `CallerLink.envCaller` only read `ANTIGRAVITY_CONVERSATION_ID`, `callerSessionId` equaled the child's own ID and was discarded as a self-reference, leaving both `parentId` and `calledByAgent` nil. Every nested `agy -p` escaped onto the board as a top-level card, and any run interrupted mid-turn (e.g. SIGINT before `Stop`) surfaced as an orange `可能卡住 · 进程已退出` card instead of folding and settling cleanly on process exit.
- **User feedback**: Reported two `agy-adrafinil-probe` (`Run \`sleep 30\` wi...`) cards showing `可能卡住` + `进程已退出`.
- **Process**: Inspected live `history.sqlite` and `conversation_summaries.db`, confirming all 7 `/private/tmp/agy-adrafinil-probe` `agy -p` runs launched by Antigravity session `5afdba18` had `parentId = nil` and `calledByAgent = nil` (two SIGINT-terminated runs went `stuck` / `进程已退出`). Isolated probes with `YAAK_HOME` confirmed both nested `agy -p` (overwrites `ANTIGRAVITY_CONVERSATION_ID` with self while keeping `ANTIGRAVITY_AGENT=1` + `ANTIGRAVITY_SOURCE_METADATA`) and clean-env user-started `agy -p` (sets only `ANTIGRAVITY_CONVERSATION_ID`, neither `ANTIGRAVITY_AGENT` nor `ANTIGRAVITY_SOURCE_METADATA`). Verified red-to-green via `make build`, `make test`, `make l10n`, `make install`, and a post-install live isolated `agy -p` spool probe.
- **Result**: Nested `agy` runs invoked from Antigravity tool shells now resolve `callerSessionId` to the calling conversation, fold cleanly under it, and settle silently on exit without triggering `可能卡住 · 进程已退出`; user-started `agy` sessions remain top-level.
- **Notes**: Pre-existing `agy-adrafinil-probe` cards from before the fix were already dismissed by the user.

## fix(antigravity): fold tool-invoked CLI agents under calling conversation

`d147760` | 2026-11-28

- **Changes**:
  - Extended `HookEnvelope` (`Sources/YaaCore/Models.swift`) with optional backward-compatible `callerSessionId: String?` and added `CallerLink.envCaller(environment:)`, `CallerLink.envCalledByAgent(agent:environment:)`, and `CallerLink.rootCaller(from:excluding:among:resolveParent:)` (plus `callerSessionId` and `resolveParent` parameters on `CallerLink.caller`). Recognizes Antigravity's tool-shell environment (`ANTIGRAVITY_AGENT=1` + `ANTIGRAVITY_CONVERSATION_ID=<id>`) while keeping `.antigravity` in `CallerLink.hosts` so manually opened interactive terminals stay independent.
  - Added `AntigravityIndex.rootParentId(ofConversationId:home:)` (`Sources/YaaCore/AntigravityIndex.swift`) to resolve raw Antigravity conversation UUIDs across `.gemini/antigravity`, `.gemini/antigravity-cli`, and `.gemini/antigravity-ide` DBs.
  - Wired `CallerLink.envCaller` and `CallerLink.envCalledByAgent` into `Sources/yaak/main.swift`, and updated `AppModel.ingest` / `linkParent` (`Sources/YaaKanban/AppModel.swift`) to pass `callerSessionId` with `antigravityParentKey(forSessionKey:)` root resolution and `reparentChildren(of:to:)` flattening when a parent session later folds under a root.
  - Added unit tests in `Tests/YaaCoreTests/ReducerTests.swift` (`CallerLinkTests` + `antigravityRootParentLookupByRawConversationIdChecksFlavorDBs`) and updated `docs/spec.md` and `CHANGELOG.md`.
- **Reason**: Antigravity conversations invoking headless CLI agents (such as `claude -p` to call an MCP tool) showed up as standalone top-level Claude Code cards that turned into lingering `已验收` cards on `SessionEnd`, because `.antigravity` is in `CallerLink.hosts` and `yaak` only recognized `CLAUDECODE=1`.
- **User feedback**: Asked what a `Call mcp__plaud__...` (`LY-Analysis` / `已验收` / `DONE`) card was, then approved optimizing YaaKanban to fold Antigravity tool-invoked CLI sessions under their calling conversation.
- **Process**: Verified against live `history.sqlite` and Antigravity's `app.asar` (0 hits for `ANTIGRAVITY_AGENT` / `ANTIGRAVITY_CONVERSATION_ID`) and `language_server` (explicitly injects both only on agent tool shells). Verified with `make build`, `make test`, `make l10n`, isolated `YAAK_HOME` CLI hook spool test, and `make install`.
- **Result**: Local `YaaKanban.app` rebuilt, signed, installed, and verified; CLI agents invoked by Antigravity now fold under the calling Antigravity card (and leave the board cleanly on exit) while interactive terminals remain top-level.
- **Notes**: Existing ended `claude -p` cards recorded before this update already have `parentId = nil` in `history.sqlite` and can be dismissed normally; all future runs link automatically.

## fix(antigravity): resolve btw side-question titles and parent+tab jumping

`1fd4648` | 2026-11-28

- **Changes**:
  - Extended `AntigravityIndex` (`Sources/YaaCore/AntigravityIndex.swift`) with `sideQuestionParentId` (`isSideQuestion`) and `AntigravityJumpTarget` (`conversationId`, `conversationTitle`, `sideQuestionTitle`): parses parent `raw_summary` field 15 (`ConversationAnnotations`: `f17` `side_question_cascade_ids`, `f18` `side_question_titles`) and reads the `conversation_parents` table in `conversation_summaries.db` (gracefully skipping if absent). Side questions keep `parentId == nil` (staying independent cards with their own status, review alerts, and folded subagents) while resolving their real `side_question_titles` and routing `jumpTarget(for:)` through both `parentId` and `sideQuestionParentId` to the host sidebar conversation.
  - Updated `AppModel.antigravityJumpTarget(for:)` (`Sources/YaaKanban/AppModel.swift`) and `TerminalJumper` / `AntigravityAdapter` (`Sources/YaaKanban/TerminalJumper.swift`) to accept `AntigravityJumpTarget`, switch to the host conversation, wait for navigation, and select the matching `agy-aux-tab` button in the right side panel (expanding a collapsed `Toggle Side Panel` when `AXExpanded == false` and restoring it cleanly if the tab was closed). Also updated `windowShowsTitle` to match Antigravity's `...`-truncated macOS window titles.
  - Added regression test `antigravitySideQuestionsResolveTitlesAndJumpTargets` in `Tests/YaaCoreTests/ReducerTests.swift` and updated `docs/spec.md` and `CHANGELOG.md`.
- **Reason**: Antigravity stores `/btw` side-question cascades outside `conversation_summaries` (linking them via `conversation_parents` and parent `annotations.side_question_*`), with no `/c/<id>` sidebar link and excluded from `⌘K` conversation search (`NOT EXISTS (SELECT 1 FROM conversation_parents ...)`). Consequently `/btw` cards displayed raw prompts instead of their generated titles and failed to auto-switch when clicked.
- **User feedback**: Reported Antigravity `btw` panel conversations showing independently without being able to auto-switch; confirmed preference to keep `btw` cards independent (preserving their own running/review state, notifications, and subagents) while fixing titles and auto-jumping to their host conversation and `btw` tab.
- **Process**: Verified live `conversation_summaries.db` (`conversation_parents` + parent `raw_summary` field 15), `annotations/*.pbtxt`, `app_storage.json` (`aux-pane-v2-session` `sideQuestionView`), `language_server` proto descriptors, and live Antigravity AX tree (`agy-aux-tab` with active `bg-secondary`, `Toggle Side Panel` with `AXExpanded`). Built, tested, installed, and verified live against running `YaaKanban.app` and `history.sqlite`.
- **Result**: Local `YaaKanban.app` rebuilt, signed, installed, and verified; `/btw` cards now show their real titles, keep their own subagents folded, and jump straight to their host conversation and side-question tab.
- **Notes**: Promoted `/btw` conversations gain a `conversation_summaries` row and leave `conversation_parents`, so the annotation fallback intentionally skips any id already present in `conversation_summaries`.

## fix(antigravity): fold workflow workers and label subagents

`378c20c` | 2026-11-28

- **Changes**:
  - Extended `AntigravityIndex` (`Sources/YaaCore/AntigravityIndex.swift`) to read `conversation_summaries.raw_summary` (keeping 6-column and 3-column schema fallbacks) with a minimal bounds-checked protobuf wire reader over `CascadeTrajectorySummary.trajectory_metadata` (field 17, `CortexTrajectoryMetadata`): resolves child parent IDs from `parent_conversation_id` (f5), `source_metadata.tool.conversation_id` (f12.f1.f1), `source_metadata.conversation_id` / `root_conversation_id` (f12.f4 / f12.f6), and non-self `root_conversation_id` (f6), and extracts concise subagent/worker labels from `source_metadata.tool.title` (f12.f1.f4), `subagent_spec.role` (f8.f2), or non-`self` `subagent_spec.type_name` (f8.f1) when SQLite `title` is empty.
  - Updated `AppModel.linkParent(_:)` (`Sources/YaaKanban/AppModel.swift`) not to cache negative Antigravity lookups in `linkChecked` (since `AntigravityIndex` is already an mtime-cached O(1) dictionary lookup), preventing missed links if a row's metadata lands after initial insertion.
  - Added regression test `antigravityRawSummaryLinksWorkflowWorkersAndSubagentRoles` in `Tests/YaaCoreTests/ReducerTests.swift` and updated `docs/spec.md` and `CHANGELOG.md`.
- **Reason**: Antigravity's `run_workflow` spawns worker conversations whose SQLite `parent_conversation_id` column stays empty (`nesting_depth = 0`) while storing the parent/root conversation UUID and worker task title inside `raw_summary` (`trajectory_metadata.root_conversation_id` and `trajectory_metadata.source_metadata.tool`), causing workflow workers (`Task ID: B1/B3/B4/B5/B8`) to appear as standalone top-level cards on the board instead of folding under their parent conversation.
- **User feedback**: Screenshot showing five standalone `Task ID: B5/B8/B4/B1/B3` cards in `LY-Analysis` with note "这堆应该是subagent。".
- **Process**: Verified exact protobuf descriptors (`CascadeTrajectorySummary`, `CortexTrajectoryMetadata`, `SourceMetadata`, `ToolSourceMetadata`, `SubagentSpec`) from Antigravity's `language_server` and audited every row of live `conversation_summaries.db` (confirming `f17.f6 != conversation_id` matches all 15 `invoke_subagent` children and all 5 `run_workflow` workers with zero false positives across top-level conversations). Verified `make build` (0 new warnings), `make test` (296 tests / 49 suites), `make l10n` (523 keys / 0 problems across 9 locales), `make install`, and inspected live `history.sqlite` confirming all 6 `run_workflow` workers (`B1`–`B5`, `B8`) and all `invoke_subagent` children now link to their parent conversation with clean role/task labels.
- **Result**: Local `YaaKanban.app` rebuilt, signed, installed, and live-verified; workflow workers and subagents fold cleanly under their parent card with concise labels.
- **Notes**: Top-level conversations set `trajectory_metadata.root_conversation_id == conversation_id` (or omit it), so self-references are filtered out; `fork_parent_conversation_id` (outer field 24) is deliberately ignored so manual user forks remain standalone conversations.

## fix(antigravity): hold background tasks and fix notification focus

`83fc6b6` | 2026-11-28

- **Changes**:
  - **Antigravity background-task wait tracking**: Extended `AntigravitySummary` / `AntigravityIndex` (`Sources/YaaCore/AntigravityIndex.swift`) to read `status`, `not_fully_idle`, and `killed` from `conversation_summaries.db` (with 3-column legacy schema fallback) and expose `isBackgroundWorking` (`!killed && notFullyIdle`) and `backgroundTaskId`. Updated `AppModel` (`Sources/YaaKanban/AppModel.swift`) to hold Antigravity `.turnEnd` turns via `backgroundTasks` whenever `not_fully_idle == 1` (preventing premature `.idle` / `待验收` / "Done" notifications while waiting on background commands, subagents, or timers, and avoiding false 5-min stuck alerts via `StuckDetector.heldByLiveAgent`), schedule fast 0.7 s / 2.0 s settle rechecks for normal-turn DB flush lag, settle/revive cleanly on `start()` / `scan()`, and scope `claudeBackgroundAgents` / `forgetBackgroundTasks()` strictly to `.claudeCode`.
  - **Notification-click activation for Antigravity**: Updated `Notifier.userNotificationCenter(_:didReceive:withCompletionHandler:)` (`Sources/YaaKanban/Notifier.swift`) to invoke `onAction` / `onNewAgentAction` on the main queue before calling `done()`, preserving NotificationCenter's activation context. Added `TerminalJumper.activateAntigravity(_:)` (`Sources/YaaKanban/TerminalJumper.swift`) combining `unhide()`, `bringForward()`, LaunchServices `NSWorkspace.openApplication` (`activates = true`, handling hidden apps, closed-window Electron tray state, cross-Space switching, and macOS 14+ cooperative activation), launch fallback when `antigravityRunningApp` is nil, and `kAXFrontmostAttribute` in `AntigravityAdapter.raise`.
  - Added regression tests in `Tests/YaaCoreTests/ReducerTests.swift` and updated `docs/spec.md` and `CHANGELOG.md`.
- **Reason**: Antigravity fires its `Stop` hook when an agent ends its planner turn to wait reactively on a background command (e.g. `b3ee618e` waiting on `task-360`/`task-365` in `LY-Analysis`), while keeping `not_fully_idle = 1` in `conversation_summaries.db`, causing YaaKanban to prematurely mark still-running sessions as finished. Separately, clicking a macOS notification banner called `done()` before dispatching `jump`, and `bringForward()` alone could fail to raise Antigravity when hidden, on another Space, in tray mode, or racing NotificationCenter focus.
- **User feedback**: Reported `antigravity:b3ee618e-a16d-4376-bc3b-d584a00f8c91` still waiting on background commands while shown as finished in YaaKanban; also reported clicking macOS notification banners sometimes failed to bring up the Antigravity app.
- **Process**: Verified live `conversation_summaries.db`, `transcript.jsonl`, and Antigravity `main.js` (`OF(a)` / `isBackgroundWorking` driven by `notFullyIdle`). Verified `make build` (0 new warnings), `make test` (295 tests / 49 suites), `make l10n` (523 keys / 0 problems across 9 locales), `make install`, and checked live `history.sqlite` against `conversation_summaries.db` confirming `not_fully_idle = 1` idle-turn sessions (`fc8b1995`, etc.) now stay `running` with `backgroundTasks = ["antigravity:background"]` while `not_fully_idle = 0` (`99e24d52`) settles cleanly to `idle` / `待验收`.
- **Result**: Local `YaaKanban.app` rebuilt, signed, installed, and verified live on running Antigravity sessions.
- **Notes**: `isBackgroundWorking` tracks Antigravity's own `not_fully_idle` column (so non-daemon background tasks, running subagents, workflows, and timers keep the session running, while daemons / killed / truly finished sessions clear `not_fully_idle` to `0`).

## feat(antigravity): real titles, subagent folding, uniform Settings grid

`e872a02` | 2026-11-28

- **Changes**:
  - **Antigravity real titles & subagent folding**: Added read-only, DB+WAL mtime-cached `AntigravityIndex` (`Sources/YaaCore/AntigravityIndex.swift`) querying `~/.gemini/antigravity*/conversation_summaries.db` for real conversation titles (`title`) and subagent parent links (`parent_conversation_id`, walking up to the root conversation). Wired into `AppModel` (`start`, `ingest`, `scan`, `linkParent`, `jump`) so Antigravity cards display real conversation titles instead of the first user prompt, subagents fold cleanly under their parent (removing phantom unjumpable subagent cards), and jumping always targets the root conversation.
  - **Antigravity jump reliability**: Upgraded `AntigravityAdapter` (`Sources/YaaKanban/TerminalJumper.swift`) with a window-title fast path (`<title> - ...`), Chromium C++ `AXUIElementsForSearchPredicate` (`AXLinkSearchKey`) + 60k-node DFS fallback gated on real `/c/<id>` links (`SessionState.antigravityConversationId(fromURL:)`), `AXScrollToVisible` before `AXPress`, and a `⌘K` conversation picker (`conversations:<title>`) fallback (closing with Escape on miss) for conversations hidden behind sidebar pagination (`idleVisibleLimit`), collapsed projects, or archive.
  - **Uniform Settings › Built-in agents grid**: Fixed every `AgentCard` in `Sources/YaaKanban/SettingsPage.swift` to identical `108pt` height with per-agent live session stats (`total` / `active`), moved essential `postInstallNote` caveats into an on-demand `ⓘ` tooltip/popover (removed redundant ZCode note and trimmed Antigravity note), and moved `.needsAuthorization` steps to a dedicated full-width card above the grid so grid cards never warp. Updated all 9 `Localizable.strings` (523 keys), `Architecture.md`, `docs/spec.md`, `CHANGELOG.md`, and added `AntigravityIndex` + URL extraction tests in `Tests/YaaCoreTests/ReducerTests.swift`.
- **Reason**: Settings agent cards had uneven heights with empty gaps and noisy inline notes; Antigravity cards showed raw first user prompts instead of real titles; and clicking some Antigravity conversations failed to jump because subagents had no sidebar rows and older/paginated top-level conversations weren't mounted in the sidebar DOM.
- **User feedback**: Requested uniform-size Built-in Agent cards with per-agent stats and only essential notes; reported Antigravity jump worked for some conversations and failed for others; requested real Antigravity conversation titles instead of first user message.
- **Process**: Cross-referenced live `history.sqlite` against `~/.gemini/antigravity/conversation_summaries.db` and `annotations/*.pbtxt` (confirming 4 of 15 sessions were `nesting_depth=1` subagents with empty titles and no sidebar rows, plus 6+ conversations in one project hitting `idleVisibleLimit=5` / `onlyShowFirstFewConvos` and archived rows). Verified `make build` (0 new warnings), `make test` (294 tests / 49 suites), `make l10n` (523 keys / 0 problems across 9 locales), `impeccable detect --json --scope layout` (0 findings), `make install`, and visually inspected live `yaak snapshot` (`settings.png`: all 10 cards pixel-uniform with live stats, sidebar showing real Antigravity titles with subagents folded).
- **Result**: Local `YaaKanban.app` rebuilt, signed, and installed; Settings grid is completely uniform with live stats, Antigravity cards show real titles and fold subagents, and jump covers open windows, sidebar links, and picker-searchable hidden conversations.
- **Notes**: `AntigravityIndex` checks both `conversation_summaries.db` and `-wal` mtimes so WAL-buffered title updates surface immediately without checkpoint delay. The `⌘K` fallback never touches the clipboard and always sends Escape if no exact title match closes the picker.

## feat(antigravity): add logo, Settings grid, and conversation jump

`2f9f912` | 2026-11-28

- **Changes**:
  - Added the official Antigravity monochrome vector icon (`Resources/AgentIcons/antigravity.svg`, extracted from Antigravity's app bundle with `viewBox="10 10 160 160"` to match sibling agent icon optical weight).
  - Replaced the single-column Built-in agents list in `Sources/YaaKanban/SettingsPage.swift` with a responsive 2-column card grid (`LazyVGrid` + `AgentCard`, equalized row heights, aligned status/action footer, no nested `GroupCard`).
  - Added direct Antigravity conversation jumping (`AntigravityAdapter` in `Sources/YaaKanban/TerminalJumper.swift` and `SessionState.matchesAntigravityURL` in `Sources/YaaCore/Models.swift` + `AntigravityJumpTests` in `Tests/YaaCoreTests/ReducerTests.swift`): activates Antigravity, enables `AXManualAccessibility`, locates the sidebar `<a href="/c/<conversationId>">` `AXLink` via `kAXURLAttribute`, raises its window and performs `kAXPressAction` (falling back to window-title match on project name or app focus when Accessibility is unavailable). Updated `CHANGELOG.md` and `docs/spec.md`.
- **Reason**: Settings › Built-in agents took excessive vertical space as single rows, Antigravity still used an SF Symbol fallback instead of its real logo, and Antigravity Desktop exposes no conversation deep-link URL scheme so clicking a finished Antigravity card only brought the app forward without switching conversations.
- **User feedback**: "这里一行一个 agent 太占空间了，你直接拆成一个block 状的一个样子，然后一行放两个左右，然后变成一个 grid 的这种感觉，然后 Anti Gravity 的 logo 需要换成真实的 Anti Gravity 的 logo"; "还有一个问题，我发现现在点击 Anti Gravity 的已经完成的这个部分没有办法跳转到对应的对话上面去。"
- **Process**: Verified Antigravity 2.36.0's `dist/main.js`, `dist/preload.js`, and embedded Hub UI `main.js` to confirm `antigravity://` only handles OAuth/marketplace/teleport/home links while every sidebar row renders an unvirtualized `<a href="/c/<cascadeId>">` (`ButtonLink`). Verified rendered `settings.png` via `yaak snapshot` (2-column grid alignment and Antigravity icon across Settings and sidebar cards), ran `impeccable detect --json --scope layout` (0 findings), `make build` (0 new warnings), `make test` (293 tests / 49 suites), `make l10n` (521 keys / 0 problems across 9 locales), and `make install`.
- **Result**: Local `YaaKanban.app` rebuilt, signed, and installed with the 2-column Settings grid, official Antigravity logo, and Accessibility-driven conversation switching.
- **Notes**: Antigravity conversation switching relies on the conversation row being present in the DOM (e.g. visible sidebar or history) and macOS Accessibility permission granted to YaaKanban (same requirement as Wave/Tabby tab switching); when the link isn't present it falls back to matching the window title / activating Antigravity.

## feat(antigravity): add Antigravity support and new-agent hook reminder

`1a51f23` | 2026-11-28

- **Changes**:
  - **Antigravity integration**: Added `AgentKind.antigravity`, `AntigravityIntegration` (`Sources/YaaIntegrations/Antigravity.swift`, managing top-level `"yaakanban"` entry in `~/.gemini/config/hooks.json` with flat arrays for `SessionStart`/`PreInvocation`/`Stop`, `"*"` matcher-grouped arrays for `PreToolUse`/`PostToolUse`, `enabled: false` `.needsAuthorization` check, foreign hook preservation, and bare `~/.gemini` exclusion), protojson stdout replies in `yaak hook antigravity` (`{"decision":"allow"}` for `PreToolUse`/`Stop`, `{}` otherwise), `AgentEvent.Kind.invocationStart` for multi-step `PreInvocation` turns, `Normalizer.antigravitySchema` (`ask_question`/`ask_permission` -> `.needsInput`, `USER_CANCELED` -> `.interrupted`, ignoring `~/.gemini/config` fallback cwd), PascalCase tool summaries & `ToolKind` mapping, `TranscriptTally.Format.antigravity` (`PLANNER_RESPONSE` uncached+cached tokens and reply extraction), `isAntigravityApp` routing in `TerminalJumper` (app activation vs `agy --conversation <id>` CLI resume), and `CallerLink.hosts` support.
  - **New-agent hook reminder**: Added `NewAgentDetector` (`Sources/YaaCore/NewAgentReminder.swift`), `Preferences` persistence (`remindNewAgents`, `knownDetectedAgents`, `notifiedNewAgents`), `NSWorkspace.didLaunchApplicationNotification` observer + launch/60 s rechecks in `AppModel`, `Notifier` `"new_agent"`/`"new_agents"` categories with Install actions, compact `NewAgentsNotice` banner on `FloatingPanelView`, menu-bar row, Settings badge, Settings › Agent integrations top banner, and Settings › Alerts toggle.
  - Updated all 9 `Resources/*.lproj/Localizable.strings` (521 keys), `Architecture.md`, `docs/spec.md`, `CHANGELOG.md`, and added tests (`InstallerTests.antigravity`, `ReducerTests` Antigravity lifecycle/transcript/CLI JSON tests, `NewAgentReminderTests`).
- **Reason**: Antigravity (App, `agy` CLI, IDE) had no built-in hook integration, and users installing a new supported agent had no prompt to wire up YaaKanban hooks.
- **User feedback**: "你看一下，现在我们的项目还不支持 Anti Gravity，因为我自己用了一下，发现 Anti Gravity 是没有反应的，需要你接入。同时还有一个新的功能需要加入，就是在有新的 Agent 被安装，就是在我们已经支持的列表里面被安装到用户的电脑里的时候，去提醒用户是否要更新 Hook"
- **Process**: Verified Antigravity hook contract against official `antigravity.google/docs/hooks.md`, local builtin docs (`agy-customizations`/`antigravity_guide`), `Antigravity.app` Info.plist (`com.google.antigravity`), `agy --help`, and real `transcript.jsonl` payloads. Independent adversarial review caught 14 issues (including inverted `input_tokens` vs `cache_read_tokens` accounting in `Usage.swift`, mid-Setup-Guide reminder leak, `isInstalled` scoping outside `root["yaakanban"]`, stale multi-agent notification actions, Antigravity App-launched-from-terminal misrouting, late spooled `PreInvocation` guard, swallowed install errors, and Swift 6 concurrency warning); all fixed and re-verified with `make build`, `make test` (292 tests / 48 suites, 0 new warnings), `make l10n` (521 keys, 0 problems across all 9 locales), and `make install`.
- **Result**: Local `YaaKanban.app` built, signed, installed, and listening; `yaak status` reports `antigravity: notInstalled` and `yaak install --agent antigravity --dry-run` produces the expected `~/.gemini/config/hooks.json` without modifying user hook configs.
- **Notes**: Antigravity `PreToolUse` requires `{"decision":"allow"}` (which delegates to default approval policy rather than bypassing it; empty stdout or `{}` fails closed). `PLANNER_RESPONSE.input_tokens` is uncached input disjoint from `cache_read_tokens`, so context size is `input_tokens + cache_read_tokens`.

## fix(build): pass -isysroot to linker under Swift 6.4 swiftbuild

`2db8a88` | 2026-11-26

- **Changes**: Updated `Makefile` and `scripts/bundle.sh` to prefer `/Applications/Xcode.app/Contents/Developer` when `DEVELOPER_DIR` is unset (and scope CLT `TEST_FLAGS` to CommandLineTools only), pass `-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDK_PATH"` to `swift build` / `swift test`, and pre-create the `.stringsdata` output directory in `make l10n` with an absolute path so it works under default `swiftbuild`. Added an `otool -l` `LC_BUILD_VERSION` SDK guard (`>= 26`) for both `YaaKanban` and `yaak` in `scripts/bundle.sh` and `scripts/release.sh`. Added `CHANGELOG.md` Fixed entry and precipitation doc `docs/precipitation/261126_swiftbuild_sdk_version_appearance.md`.
- **Reason**: Updating to macOS 27 Command Line Tools (Swift 6.4.2) switched `swift build` to `swiftbuild`, which invokes `swiftc -sdk` without `SDKROOT`; `swiftc` passes `--sysroot` instead of `-isysroot` to Apple clang 21, causing clang to ignore `SDKSettings.json` and stamp `LC_BUILD_VERSION sdk = minos (14.0)`. AppKit on macOS 27 then switched to legacy Sonoma compatibility colors (`windowBackgroundColor` `#1E1E1E` → `#323232`, brighter than `#2A2A2A` cards so existing card shadows looked blown out; light `underPageBackgroundColor` `#F6F6F6` → `#9F9F9F`). Also prevents future `make release` builds from shipping the regression.
- **User feedback**: Reported unexpected card shadows and drastically different Overview UI in recent local builds; approved proposed build-script fix ("修").
- **Process**: Verified root cause via 3-way controlled offscreen snapshot comparison (identical working tree linked with `sdk 14.0` vs `sdk 27.0` vs v0.2.7 `sdk 26.4`). After updating build scripts, ran `sh -n`, `make build`, `make test` (248 tests / 43 suites), `make l10n` (502 keys, 0 problems), and `make install`, confirmed `LC_BUILD_VERSION sdk 27.0` on debug/release/installed `YaaKanban` and `yaak`, verified `codesign --verify --deep --strict`, negative-tested `check_sdk` against a synthetic `sdk 14.0` binary, and verified installed app offscreen snapshots (`#1E1E1E` dark canvas, `#2A2A2A` card, `#F6F6F6` light sidebar).
- **Result**: Local installed app restored to `sdk 27.0` with expected dark/light system colors; `make build`, `make test`, `make l10n`, and `make install` all pass under default `swiftbuild`.
- **Notes**: Under `swiftbuild`, debug products live at `.build/out/Products/Debug/` rather than `.build/<arch>-apple-macosx/debug/`; `scripts/bundle.sh` resolves binaries via `swift build --show-bin-path`.

## feat(custom): support user-defined custom agents via CLI and Settings

`9f04b9e` | 2026-11-26

- **Changes**: Added `AgentKind.custom`, `CustomAgent` / `CustomAgentStore` / `AgentIdentity` (`Sources/YaaCore/CustomAgent.swift`), optional backward-compatible `customAgentId` and `customFormat` on `HookEnvelope` / `AgentEvent` / `SessionState` (`custom:<id>:<session>` keys), and generic + Claude-compatible normalization in `Normalizer`. Extended `yaak` CLI (`yaak hook custom <event> --id <id> [--format generic|claude]` + payload flags, blocking permission replies in plain or Claude JSON format, `yaak custom list|snippet|prompt`, `yaak status`). Added `CustomAgentsSection` and `CustomAgentSheet` in Settings › Agent integrations (monogram / SF Symbol / imported SVG & PNG icons, protocol toggle, interactive approval toggle, `{session_id}` resume template, one-click AI integration prompt, CLI/hook snippet, and Send Test Event), plus `AgentIdentity` grouping/filtering in `MainWindow` sidebar and `OverviewCards`. Updated all 9 `Localizable.strings`, `docs/spec.md`, `CHANGELOG.md`, and added `CustomAgentTests`.
- **Reason**: Allow users to integrate proprietary, forked, or unsupported coding agents into YaaKanban with full tracking, alerts, approvals, and terminal jump/resume.
- **User feedback**: Confirmed all 4 design choices: CLI generic + Claude-compatible protocol, Settings UI + zero-registration plug-and-play, blocking permission approval + resume command template, flexible icons (monogram / SF Symbol / image) + AI integration prompt + test event button.
- **Process**: Built and ran full test suite (`YaaCoreTests` + `YaaIntegrationsTests`, including live Unix socket CLI approval & spool tests in `CustomAgentTests`), verified all 502 localized strings across 9 languages (`l10n-check.py` 0 problems), and installed via `make install`.
- **Result**: All tests pass, localization clean across all 9 locales, app bundled and installed locally.
- **Notes**: On macOS 27 Command Line Tools (Swift 6.4.2), `SwiftUI.@State` requires `SwiftUIMacros` from Xcode (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`); `make l10n` under `swiftbuild` is now handled directly in `Makefile` without `--build-system native` (see `fix(build)` entry above).

## fix(jump): leave clipboard untouched when opening or reopening Wave

`4be4243` | 2026-11-25

- **Changes**: `TerminalJumper.resume` no longer calls `copyResume` up front before Wave / Terminal / iTerm automatic reopen; Wave copies only inside its `failed` callback before `waveFailed()`, Terminal/iTerm copy only if `osascript` exits non-zero, and unsupported terminals keep copying in `default`. `TerminalJumper.jump` brings Wave forward without calling `copyContext` when Wave is matched via `hostApp` / `termProgram` without a `waveBlockId`. CHANGELOG Fixed line.
- **Reason**: Automatic reopen in Wave runs via `WaveRPC.type` or `wsh createblock` (and Terminal/iTerm via `osascript`) without using the clipboard, yet `resume` unconditionally overwrote the clipboard first, and live Wave sessions without `waveBlockId` (e.g. scanner-discovered or tmux) fell into the generic `copyContext` branch.
- **User feedback**: "有个问题 目前点击打开waveterminal的时候会复制指令到clipboard 要求不要影响用户的clipboard 用完还原。"
- **Process**: Audited all `NSPasteboard` writes across the repo (`TerminalJumper.swift`, `FeedbackPrompt.swift`); confirmed Wave jump/resume never relies on the clipboard, so avoiding the write altogether is cleaner than save-and-restore (also avoids polluting clipboard history managers).
- **Result**: `make build`, `make test`, and `make install` verified.
- **Notes**: Explicit copy actions ("Copy resume command", "Copy cwd / session", "Switch to <app> and Copy", and Wave resume failure fallback) still copy as advertised.

## docs(claude): record a live hook capture in the signal audit

`efb3ffb` | 2026-11-20

- **Changes**: Audit doc (`docs/precipitation/261119_claude_code_signal_mapping_audit.md`): new "Live capture" section; the stdin-truncation open item is replaced by its result.
- **Reason**: Check against live payloads what the audit had inferred from binary strings and transcripts.
- **User feedback**: "执行2" (approved a live `claude -p` capture writing to the real `~/.claude/projects`).
- **Process**: Four `claude -p --model haiku` runs in `/tmp/yaak_probe/work`, with probe hooks added through `--settings` (user settings untouched; the installed yaak hooks ran alongside). Scenario: two parallel Bash, one failing Bash, a background `sleep 20`, a Read of a 96 KB file. Probes: a Python one dumped payloads; a C one timed stdin from `main()`.
- **Result**: Event order and the Stop `background_tasks` shape (`{id,type,status,description}`, final Stop `[]`) match our reading. YaaKanban stored the session as 6 tools, 2 turns, ended. Hook stdin is a socket, and the whole payload (97 KB included) is already buffered at process start (EOF < 0.1 ms). So the 60 ms stdin budget does not truncate, and two lost PostToolUse events stay unexplained.
- **Notes**: Fields we ignore: `prompt_id`, `permission_mode`, `effort.level`, `duration_ms`, `mcp_server`, `stop_hook_active`, `session_crons`. The four test sessions remain as ended cards and as transcripts under `~/.claude/projects/-private-tmp-yaak-probe-work`.

## fix(panel): let the floating panel be dragged again

`a0c27ce` | 2026-11-20

- **Changes**: `BoardPanel.exempt`: a `PanelDragExempt.Marker` covers `visibleRect ∩ bounds`, not `visibleRect`. CHANGELOG Fixed line.
- **Reason**: On macOS 27.0.1 the marker's `visibleRect` reached past its bounds: the logo's 96×22 marker reported `{{-10,-875},{300,907}}`, i.e. the whole window. So every press counted as one on a card or the logo, `isMovableByWindowBackground` was switched off at each press, and the panel never moved.
- **User feedback**: "另外修问题：现在侧边栏无法拖动。"
- **Process**: Reproduced with synthetic CGEvent drags (peeked rail and undocked panel): no move from any point. Temporary `sendEvent` logging showed `exempt=true` everywhere, and pinned it on the logo marker's rect. A minimal NSPanel test also showed that SwiftUI content with an opaque fill never moves a window by its background, while clear areas do. After the fix: drags on the header, its top padding and the bottom move the panel (-38 for a -40 drag); a press on a card or the logo does not. The right side of the header (buttons) stays put, as intended.
- **Result**: `make test` 272 passed; installed. The panel was put back at its saved frame after the test drags.
- **Notes**: Views that no longer clip to bounds make `visibleRect` unreliable as an area test; intersect with `bounds`.

## fix(claude): align background, mid-turn and session-file signals

`38663fa` | 2026-11-19

- **Changes**:
  - Stop's `background_tasks` (`backgroundInFlight`): a waited-on id the list leaves out is marked (`unlistedTasks`); unlisted again, or with the session quiet 15 s (`AppModel.dropUnlistedTasks`), it is dropped. A late (spooled) Stop is ignored for this and for `turnEnd` (`isBeforeLastTurn`, also before a joined report).
  - `TranscriptTally.endedTasks`: tasks the transcript shows over (final notice, Monitor expiry, also `queue-operation enqueue` records), minus SendMessage revivals; `AppModel.endReportedTasks` ends them. The first read after launch covers the whole file, so stored cards are repaired.
  - `settleHeldTurn`: the last task ending without a new turn (transcript, Stop list) finishes the held turn where it ended.
  - Harness prompts (`<task-notification>`, `<cross-session-message`, `[Cross-session idle notice]`, `Normalizer.isInjectedPrompt`) arriving mid-turn join the open turn (`Turn.joinedAt/joinedPrompt`); not pushback, not the last prompt. A marker read later that precedes the join splits the turn.
  - Marker slack no longer needs the previous turn flagged interrupted; a PermissionRequest replayed after its call ran is ignored; failed TaskStop "No task found" ends the task; SendMessage `revivedAgentId`.
  - Session files read with `JSONValue.parseLeading` (torn tail); spool drained every 5 s scan, not only at launch.
- **Reason**: Forward audit of Claude Code signals (docs/precipitation/261119_claude_code_signal_mapping_audit.md). Real sessions read as running after they finished: 12 expired Monitors left from before 19c41a5 (aacc96fc), 80 notice turns left open in 17 sessions, peer messages counted as pushback, 2 of 16 live session files unparsed.
- **User feedback**: "能不能做个正向研发，正向分析整个cc使用过程中的各类信号，以及当前对应到我们内部状态管理的这些映射、接收是否正确"; "这个也是 已经结束了 但显示还在继续" (session aacc96fc).
- **Process**: Signals verified against Claude Code 2.1.328 binary strings, hook docs, a spooled Stop payload and local transcripts (read-only). Adversarial review found 5 counterexamples (late Stop list wiping the next turn's task; done-then-running when a task finishes during the final reply; Esc + notice + marker reading idle; marker after a prompt typed on a question; spool-drain gaps); all but the short spooled-prompt case fixed and tested.
- **Result**: `make test` 272 passed. After `make install` session aacc96fc read idle with no background tasks; the one remaining held card waits on a Monitor that is still live.
- **Notes**: aacc96fc's last expiry (`b1ddoqri1`) was never written as a user line, only as `queue-operation enqueue`. Open: spooled prompt of a short turn is still dropped; Workflow launches and some Notification types unmapped; pushback counts permission rejections (`…for tool use`).

## fix(claude): end a turn stopped by Esc from its transcript marker

`36c8a14` | 2026-11-19

- **Changes**: `SessionReducer` `.interruptSeen`: when the marker falls in the last turn, that turn is still open, the session is running/stuck/needs input and no tool started after the marker, the turn ends at the marker (`endTurn`). Test `transcriptMarkerEndsTheTurnEscLeftOpen`; CHANGELOG 0.2.7 Fixed line.
- **Reason**: Esc fires no Stop hook. The only end signal used was the session file going idle more than 1 s after our last hook; Esc 65 ms after a tool's PostToolUse falls inside that guard, so the turn stayed open and the stuck detector later flagged it "no new events".
- **User feedback**: "现在已经停止了 但是还显示在进行" (session 72859fc6, YaaKanban "发版本").
- **Process**: Stored state: turn 1 open but `interrupted == true` (transcript marker `[Request interrupted by user for tool use]` at 08:04:11.249Z), last PostToolUse 08:04:11.119Z, `~/.claude/sessions/79879.json` idle at 08:04:11.184Z (inside the 1 s guard), no idle_prompt Notification; status turned stuck after the 5 min silence.
- **Result**: `make test` 258 passed.
- **Notes**: Cards already marked interrupted are not re-scanned (markInterrupts skips them), so the existing card stays until its session gets a new event. Part of a wider Claude signal audit in progress.

## fix(claude): end the wait for a Monitor that expired

`19c41a5` | 2026-11-19

- **Changes**: `Normalizer.notifiedTasks` also counts a notice whose event is `[Monitor expired after …]` as the task ending. Test `stopNoLongerWaitsForAMonitorThatExpired`; CHANGELOG 0.2.7 Monitor line extended.
- **Reason**: A Monitor that times out (default 30 min) sends a `<task-notification>` with an `<event>` and no `<status>`, so its id stayed in `backgroundTasks` and every later Stop was held: the session read as running for ever.
- **User feedback**: "这个实际上已经完成了 但还计算为进行中" (LY-Analysis/AppleGolfDemo session 2ef27035).
- **Process**: The stored session had 5 Monitor ids in `backgroundTasks`, last turn ended; its transcript shows each ended with only the expiry event. Across all local transcripts, expiry notices never carry `<status>` (~670 seen); a Monitor whose script exits does get `<status>completed</status>`.
- **Result**: `make test` 257 passed.
- **Notes**: Sessions already stored with stale ids are not cleared by this; their next event from a new process (resume) or turning background tracking off clears them.

## feat(panel): count work while away in the 1-hour leverage

`206ac34` | 2026-11-19

- **Changes**: `ActivityReport` gains `awayWorkDoneBuckets` (work while away per slice it was done in, absences begun before the range included); `creditWork` refactored to slice targets with one helper and credit present, departure-credited away and done-in-slice away separately. `rollingLeverage` now uses `Ep/P + Ea/(P + m)` with Ea from `awayWorkDoneBuckets`, so the panel/rail figure, its trend and its baseline (`typicalLeverage`) include away work. Help text updated in 9 locales; spec and CHANGELOG updated.
- **Reason**: The panel showed ~1.x while 概览 showed ~8 today: the panel counted only work while present, the day figure counts away work too.
- **User feedback**: "为啥现在侧边栏看到的杠杆和主界面差别很大？现在主界面8，侧边栏1.x" → "悬浮窗的离开期间的工作也要计算在内"
- **Process**: Chose crediting by when the work was done rather than the day figure's rule (credit to the slice the absence began in): with a 1-hour window, an absence begun over an hour ago would otherwise never show after the user returns. Tests adjusted: rolling leverage equals the report's when the absence starts inside the window, and counts only the in-window part when it began before.
- **Result**: `make test` 256 tests pass; installed locally.
- **Notes**: While the user is away for a whole hour, P < 60 s gives no figure, as before. Away work drops out of the panel figure an hour after it was done. The day figure and day bars are unchanged.

## perf(report): compute activity reports off the main thread

`7be1d0b` | 2026-11-19

- **Changes**: New `YaaCore/ReportQueue.swift`: a serial `.userInitiated` queue owning a read-only second SQLite connection (`Store(readingFrom:)`, WAL) and the lanes-before cache moved out of `AppModel`. `AppModel.report` returns the cached report, or the last one of the same length and resolution whose end is within a tenth of its span (the panel trend's range moves every minute), and computes the new one on the queue; its arrival bumps an observed counter so the asking views redraw. Only a report with nothing to show is computed synchronously (`computeNow`). `record`/backfill tell the queue to drop stale lanes-before entries, queued after pending computes.
- **Reason**: Step 2 of the plan after the Codex audit (#2): `RecentFigures` in the panel ran the trend report's SQLite reads and aggregation on the main thread inside the unfold/fold rebuild.
- **User feedback**: "按照建议做。"
- **Process**: Hover bench, 10 rounds each, back to back (load ~10–15): peek→first onSize median 95 ms → 83 ms; fold→onSize unchanged ~47 ms. `sample` during 6 hover rounds in steady state: `AppModel.report`/`ReportQueue` no longer on the main thread (before: ~73 of 7818 samples); the only main-thread SQLite left is `flushSaves` (snapshot writes, Codex #6). The first report after launch is still computed synchronously by design.
- **Result**: `make test` 256 passed (new `reportQueueReadsWhatWasWritten`); installed.
- **Notes**: Figures can show the previous minute's trend for one redraw. `similar`/`reports` each capped at 24 entries.

## perf(store): find each session's last lane once per session

`9820945` | 2026-11-19

- **Changes**: `Store.lanes(before:)` and `held(before:)` share `lastLaneRows`: one indexed lookup per distinct session, joined back by rowid, instead of a correlated subquery tested against every lane row. Test for same-`at` ties (later insert wins).
- **Reason**: `sample` during hover unfold/fold (load ~55) showed ~160 of ~5000 main-thread samples in `Store.lanes(before:)`, called from `AppModel.report` inside `RecentFigures.body` (the panel's leverage figures, in both folded and unfolded panel). Rebuilding on a fold re-ran it when its cache key moved.
- **User feedback**: "可以 继续优化让卡片建的更快上"; "同时你让codex gpt 6.2 sol high 跑性能优化分析，研究当前整个app潜在的性能问题".
- **Process**: On the real history (33k activity rows, 11k lane rows, 445 sessions), Python sqlite3, 20 runs: old 25.1 ms, new 4.1 ms; identical output (md5). Hover bench (8–10 rounds, trace build), peek→first onSize median: 132 ms (load 35) → 100 ms (load 24) → 90–97 ms (load 10–15). Load varied too much between runs for a precise figure. Codex (`auto/gpt-6.2-sol`, high, read-only) audit independently flagged the same report path as finding #2.
- **Result**: `make test` 255 passed; installed.
- **Notes**: The report still runs synchronously on the main actor; moving `report` to a store worker is the bigger fix (Codex #2). Other Codex findings not acted on: broad `sessions` observation (#3), main-actor polling/PID probes (#4), main-thread SQLite commits (#6), hook-path deadline (#7).

## perf(panel): bound the text a card lays out

`7dfdef0` | 2026-11-19

- **Changes**: `String.clipped(lines:)` (150 chars a line); card reply, needs-input, prompt, recap and sub-agent detail texts pass through it before `Text`.
- **Reason**: Typesetting sets up the whole string regardless of `lineLimit`; replies and prompts in the history reach 8193 chars (mean ~700/450). `sample` showed CoreText (`TTypesetterAttrString::Initialize`, `boundingRectWithSize`) as the largest part of building full cards.
- **Process**: Ablation at load 10–15, 10 rounds each: without 97 ms median peek→onSize, with 90 ms. Within run-to-run noise: the gain is not shown on this machine's current sessions; kept as a bound for long messages.
- **Result**: `make test` 255 passed.

## perf(panel): size the list for the fold it is laid out in

`e6ab1c8` | 2026-11-19

- **Changes**: `FloatingPanelView` keeps the chrome height (all but the list) per fold state (`chromes[folded]`) instead of one value.
- **Reason**: The list's cap is room height minus chrome. Right after a fold or unfold, chrome still held the other state's value, so the first layout sized the list wrong (unfold 1419.6 → 1394, fold 1362 → 1387.6) and a second layout followed, reporting a second size; `fit` started the slide again, and each `startSlide` → `place` forces a full `NSHostingView` layout (~28 ms each under load, 669 of 7746 main-thread samples).
- **User feedback**: "展开延迟也要修。"
- **Process**: Temporary file traces + CGEvent hover script, load avg 12–15. Before: unfold peek→done 531–759 ms (two onSize, two slideStart), fold peekEnds→done 343–461 ms. After: one onSize and one slideStart each way; unfold 395–515 ms, fold 278–334 ms. Also measured d825eb7 here (fold now 95–150 ms to onSize). Traces removed.
- **Result**: `make test` 255 passed; installed.
- **Notes**: Unfold still spends 200–330 ms between peek and the first size report, rebuilding every full `SessionCard` (mostly CoreText measurement of card text). Untried lever: start the slide toward the last unfolded frame before setting `room.peek`, so the glass opens while the cards build; must keep the folded content's own size report from retargeting the slide back.

## perf(panel): reuse known card heights when the rail folds

`d825eb7` | 2026-11-19

- **Changes**: `NarrowSessionCard` keeps `measured` (the `Measure` key its height was taken for); on appear with a height already known from `BoardList.heights` it records the key and skips the hidden full-card measurement until the key changes.
- **Reason**: Sidebar hover unfold/fold lags badly under high CPU. Folding creates every `NarrowSessionCard` anew; each laid out a hidden full `SessionCard` for 500 ms just to re-learn the height the full card had a frame earlier.
- **User feedback**: "cpu占用高的时候观察到，侧边栏hover的展开/收起延迟非常大，不跟手。"
- **Process**: Unified log store was corrupt (disk had filled), so added temporary file traces in `FloatingPanelController` (entered/peek/onSize/slideStart/step/slideDone) and drove the pointer with a CGEvent script, load avg ~15 on 10 cores. Unfold: peek→first onSize 210–700 ms, slide 140 ms + restart (onSize fires twice: 1455.6 then 1394 high). Fold: peekEnds→onSize 80–460 ms, onSize→slideStart up to 300 ms. `sample` during hovers: main thread's largest app frame was this measurement, 281 ms inside a 749 ms `NSHostingView.layout` pass (`SidebarRail.swift:81` geometry action). Traces removed before commit.
- **Result**: `make test` 255 passed; installed. After-fix timing NOT measured: the screen locked mid-run and synthetic hovers stopped reaching the panel.
- **Notes**: Unfold cost (building every full `SessionCard`) is not addressed here. Remaining levers: start the slide from the known target width instead of waiting for SwiftUI's size report; avoid the double onSize that restarts the slide. Bench script: synthetic `mouseMoved` via `CGEvent.post(tap: .cghidEventTap)`; needs an unlocked screen.

## fix(claude): keep a session running while a Monitor watches

`10a28c7` | 2026-11-19

- **Changes**: `Normalizer.backgroundLaunch` counts `Monitor` (`tool_response.taskId`) as a background task; `notifiedTasks` ends only tasks whose `<task-notification>` carries a `<status>`. Tests: `stopWaitsForAMonitorUntilItsStreamEnds`, `notificationNamesEveryFinishedTask`.
- **Reason**: Sessions with a live Monitor showed 已验收/idle. Monitor's PostToolUse response is `{persistent, taskId, timeoutMs}`, not `backgroundTaskId`, so it was never waited for; and each Monitor event (a `<task-notification>` with `<task-id>` but no `<status>`) would have ended the wait anyway.
- **User feedback**: "这个对话实际上有monitor在等待外部，但没有计算。"
- **Process**: Read the history DB (read-only): 72 Monitor responses, all keys `persistent/taskId/timeoutMs`; 435 notifications `Monitor event` without status; every finishing notice (Agent, Background command, Monitor stream ended/failed, killed, MCP task) has `<status>`.
- **Result**: `make test` 255 passed.
- **Notes**: Sessions already idle are not revived; the next Monitor they launch is tracked. A persistent Monitor holds the session running until it stops or the agent process exits (stuck detection's live-agent check still applies). Background MCP tasks (moved after 120 s) are still not tracked; their response is text only.

## chore(release): bump the version to 0.2.6

`e9a78bb` | 2026-11-18

- **Changes**: `CHANGELOG.md` Unreleased → `[0.2.6] - 2026-11-18`; `Info.plist` 0.2.6 (build 10).
- **Reason**: Ship the panel navigation changes, leverage arrow slope, CPU reductions and the permission-prompt/notification fixes.
- **User feedback**: "帮我发版"
- **Result**: Released via PR develop → main and `make release` signed by team 5KZD8GBF7G.

## perf(store): cover absence lookups with an index

`f82f2a8` | 2026-11-18

- **Changes**: `Store` schema adds `activity_kind_at ON activity(kind, at, value)`.
- **Reason**: After the model fixes, the largest main-thread cost was `RecentFigures` → `AppModel.report` → `Store.awayEnd`, blocked in `pread`. The query used `activity_lane (kind=?)` and fetched each of the ~930 `away` rows from the table to read `value`, mostly random page misses.
- **User feedback**: Same as `96be3df`.
- **Process**: Checked `EXPLAIN QUERY PLAN` on a `.backup` copy of the history DB (31k activity rows). The new plan is `SEARCH activity USING COVERING INDEX activity_kind_at (kind=? AND at<?)`.
- **Result**: `awayEnd` is answered from the index alone.
- **Notes**: Created by `IF NOT EXISTS` at open, so existing databases get it on the next launch.

## perf(panel): measure folded rail cards only after they change

`e48be31` | 2026-11-18

- **Changes**: `NarrowSessionCard` (`SidebarRail.swift`) keeps its hidden full-width `SessionCard` copy only for 500 ms after a `Measure` key change (session, its sub-agents, expanded, width), via `.task(id:)` and `measuring` state. Before, the copy was always present.
- **Reason**: Every folded card laid out a hidden full card on every rail redraw, including the card's 1 Hz clock. It was the largest single cost (about 557 samples) in the folded-panel profile.
- **User feedback**: Same as `96be3df`.
- **Process**: Part of the interleaved A/B in `96be3df`. The independent review checked first appearance (width 0, then set) and that removing the copy does not report height 0.
- **Result**: Idle folded cards no longer lay out a hidden copy.
- **Notes**: A session sending events faster than every 500 ms keeps its copy alive. Height inputs outside the key (`canDecide`, font or size category) wait for the next key change. If the panel is not laid out during the 500 ms window, the old height stays until the next change.

## perf(model): derive the boards once per change and skip no-op writes

`96be3df` | 2026-11-18

- **Changes**: `AppModel`: `activeSessions`, `workingParents`, `subagents(of:)`, `display(_:)` now read a memoized `Derived` (live set, working parents, active list, children by parent, `claudeWaiting`), rebuilt when `sessionsVersion` (bumped in `sessions.didSet`), pins or retention change, or once `expires` (earliest retention/linger limit that kept a session live) passes. `isLive` uses a per-pass `LiveIndex` (pinned set, top-level sessions by pid) instead of scanning all sessions. `board` cached on (active, manualOrder, pinned, placed). `update()` returns early when `new == old`. `tick()` bumps observed `boardClock` once `boardsExpire` passes, so retention still removes cards. `pendingReplies` is now observed (`canDecide`). `DetailView` re-renders every 10 s (`clock` task); `PickRow`'s relative time sits in a `TimelineView(.everySecond)`. `scanWaitingClaude` checks `derived.claudeWaiting`.
- **Reason**: High CPU (32.5 % of a core after 3 h with the main window open). `sample` showed the main thread redrawing about every 1.7 s even when idle, because the 10 s tick, the 5 s scan and the 1 Hz Claude poll rewrote every session and `@Observable` invalidates every reader on any write. Each redraw called `activeSessions`/`isLive` hundreds of times, and `isLive` scans all ~570 sessions for each recently ended one (about n²), copying large `SessionState` structs.
- **User feedback**: "目前yaakanbancpu占用似乎很高。分析并排查"; then "按照建议来修复".
- **Process**: Baseline from `sample` and per-process CPU-time deltas. Total CPU is too noisy under this machine's load (1-min load 4–40, agent activity varies), so the deciding measure was main-thread busy samples (30 s `sample`, excluding `mach_msg2_trap`), interleaved over 3 rounds of HEAD (`a592576`) vs this series. Base: 17.6 %, 8.9 %, 5.4 % busy (CPU 25.6 / 11.0 / 5.4 %). Fix: 3.3 %, 3.6 %, 4.0 % (CPU 3.2 / 6.7 / 4.1 %). An independent read-only review confirmed `isLive`/`board` equivalence and the early return, and flagged views computing from `Date()` that relied on the 10 s rewrite (`DetailView`, `PickRow`), fixed here.
- **Result**: Fewer redraws, and each is cheaper. With the next two commits, the fixed build is lower than base in every round.
- **Notes**: The 1 Hz clock alignment (`TimelineSchedule.everySecond` in `Theme.swift`, which cut panel layout passes from about 60/s to about 1–6/s) landed inside `a592576` without a devlog entry. `display(_:)` judges liveness by the stored session (fallback `isLive` for ids not in `sessions`). Time-only board changes reach views up to one tick (10 s) late, as before. Any view that computes from `Date()` without a `TimelineView` no longer refreshes on its own.

## fix(panel,claude): match leverage arrow to live slope and clear terminal-answered prompts

`a592576` | 2026-11-18

- **Changes**: `RecentFigures` (`DashboardView.swift`) changed `trendLookback` from `4` (10 min) to `1` (the terminal 2.5 min segment of the already 1-hour-smoothed rolling curve) with deadband `max(0.05, before * 0.02)`, and updated the tooltip across 9 `Localizable.strings`. Added `SessionState.inputRequestedAt` (`Models.swift`); `SessionReducer` now transitions hooked `.needsInput` sessions to `.running` (clearing `pendingPermission`) on a newer `.statusSnapshot(.running)` and ends the turn on a newer `.statusSnapshot(.idle)`, plus falls back to the sole running call of `(req.tool, e.subagentId)` when a `PreToolUse` hook rewrites `tool_input` before `PermissionRequest`. `AppModel` polls `scanner.scan()` at 1 Hz (and on app activation) while any Claude session is `.needsInput`, and `endReportedTools` skips the 10 s delay for transcript-failed `pendingPermission` calls. Added 3 tests in `ReducerTests.swift`.
- **Reason**: (1) Comparing `trend[-1]` against `trend[-5]` on a 1-hour moving average created ~6 min of phase lag after a trough, showing `↘` (`3.8×` vs `4.16×` 10 min ago) while the visible sparkline climbed continuously from `3.16×`. (2) Approving/denying/Esc-cancelling a prompt in Claude Code's TUI does not abort `yaak hook PermissionRequest` and fires no hook until `PostToolUse` (or ever, on TUI denial/Esc), while Claude Code immediately updates `~/.claude/sessions/<pid>.json` (`status: "busy"` or `"idle"`) — which `SessionReducer` previously ignored when `s.hooked == true`.
- **User feedback**: "明明在上涨 为啥显示下箭头？另外，claudecode里面，我自己已经approve没有经过yaak，但yaak仍然显示等待approve。"
- **Process**: Replayed `history.sqlite` around `16:04` (reproducing both `3.8×` `↘` on `RecentFigures` and `claude-code:e6a86061` / `565c795a` stuck in `needsInput` after terminal approval) and verified Claude Code `2.1.327`'s `$P.openAsk` + `Gat` (`PermissionRequest`) + `dgt` (`sessions/<pid>.json`) lifecycle. Ran `make build`, `make test`, `make l10n`, and `make install`.
- **Result**: Leverage arrow matches the visible terminal slope of the sparkline; terminal-answered Claude prompts clear `needsInput`, release the blocked hook process, and withdraw notifications within ≤1 s.
- **Notes**: `inputRequestedAt` prevents sibling sub-agent tool events (which bump `lastEventAt` while the main agent's dialog is open or right after terminal approval) from masking the approval timestamp in `sessions/<pid>.json`.

## fix(panel): clear stuck logo hover in the floating panel

`65085aa` | 2026-11-18

- **Changes**: Removed eager `.assumeInside`/`set(true)` on `PanelHover.Tracker.updateTrackingAreas` and added an 80 ms `.common`-mode verification timer while `inside == true` checking live `NSEvent.mouseLocation`, `NSWindow.windowNumber(at:)`, and `visibleRect` (`FloatingPanel.swift`). Extracted `HeaderBrand` (`Windows.swift`) with per-row `@State hover` and a static non-hit-testing hint overlay instead of a dynamically mounted second `.panelHover` tracker.
- **Reason**: Two paths left the logo hover permanently wedged when YaaKanban was inactive: (1) dynamically mounting `mainWindowHint` with `.assumeInside` under a moving cursor (or unfolding a right-docked rail for one frame before `fit()` shifted `host` left) set `inside = true` without WindowServer arming `mouseExited`; (2) any missed `mouseExited` across drags, focus switches, or `ViewThatFits` row transitions had no self-healing check.
- **User feedback**: "现在在侧边栏的 logo 的 Hover 这个位置，经常我已经 focus 在其他的地方了，但是现在这个位置的 Hover仍然不会掉"
- **Process**: Verified `NSWindow.windowNumber(at:belowWindowWithWindowNumber:0)` returns the borderless `NSPanel`'s `windowNumber` with `NSGlassEffectView` on macOS 26 via `swift -e`; ran `make build`, `make test`, `make l10n`, and `make install`.
- **Result**: Hover activates reliably when inactive and always clears within ≤80 ms once the pointer leaves or another window covers the point.
- **Notes**: Watch timer runs only while `inside == true` and invalidates immediately on exit or deallocation (`[weak self]`), keeping idle overhead at zero.

## feat(panel): open overview from leverage bar and main window from logo

`2714e81` | 2026-11-18

- **Changes**: `RecentFigures` (`DashboardView.swift`) is now a `Button` (`Pressable`, `PanelDragExempt`, `.panelHover`) whose plate brightens on hover (`Fill.controlHover`) and opens `AppWindows.open(.overview)`. `BoardHeader` (`Windows.swift`) makes the top-left `BrandGlyph` + `YaaKanban` lockup a `Button` opening `.main` and reveals a faint `Main window ›` hint in the spacer's overlay on hover (without affecting `ViewThatFits`). Removed the `macwindow` and `chevron.up`/`chevron.down` collapse buttons from `FloatingPanelView`, `Preferences.panelCollapsed`, and the `Expand`/`Collapse` strings across all 9 locales. Added `PanelHover` (`NSTrackingArea` `.activeAlways`) in `FloatingPanel.swift` so hover works when YaaKanban is inactive. Updated `docs/spec.md` and `CHANGELOG.md`.
- **Reason**: Streamline floating-panel chrome by turning the leverage bar and brand mark into direct navigation targets and dropping redundant header buttons.
- **User feedback**: 侧边栏杠杆 bar hover 效果并点击直接打开概览页面；顶栏左上角 logo hover 显示小箭头与淡淡的主界面文字标识，点击打开主界面，去掉原打开主界面按钮；去掉侧边栏顶栏向上箭头折叠整个侧边栏按钮。
- **Process**: Verified with `swift -e` that SwiftUI's `onHover` stays false in an inactive `.nonactivatingPanel`, whereas `NSTrackingArea` with `.activeAlways` (`PanelHover`) tracks reliably; `make build`, `make test` (251 passed), `make l10n` (0 problems), `make install`, and visual snapshot check.
- **Result**: Built, tested, localized, and installed.
- **Notes**: `mainWindowHint` sits in an `.overlay` on the flexible spacer (`minWidth: 4, maxWidth: .infinity`) with 0-gap hit area from the logo, so hovering never perturbs `ViewThatFits` or shifts count chips.

## fix(panel): show the leverage trend and keep notifications off main

`91f507a` | 2026-11-18

- **Changes**: `RecentFigures.direction` compares the latest 1-hour leverage point with the one 4 points (10 min) back; level when |Δ| < max(0.1, 5%). Help string + 9 translations updated. `applicationShouldHandleReopen` reads the reopen Apple Event's sender PID (`keySenderPIDAttr`) and ignores reopens sent by usernoted/NotificationCenter; the 0.3 s/1.5 s timing guard stays as fallback. Logs `reopen from <path>` (category `reopen`).
- **Reason**: The arrow compared with today's usual hour, not the momentary direction. The timing guard missed when the notification response arrived >0.3 s after the reopen, so the main window opened on a notification click.
- **User feedback**: "当前的侧边栏的杠杆箭头改为趋势。是指当前这一刻是在增加还是减少还是持平"; "打开发来的通知之后……还会打开主界面窗口……不要打开主界面窗口，只做跳转"
- **Result**: `make test` 251 passed; installed. Notification-sender match not yet observed live.
- **Notes**: If a click still opens the window, check `log show --predicate 'subsystem == "com.artrix.yaakanban" AND category == "reopen"' --last 10m` for the actual sender and add it to `notificationSenders`.

## chore(release): bump the version to 0.2.5

`99ac8da` | 2026-11-18

- **Changes**: `CHANGELOG.md` Unreleased → `[0.2.5] - 2026-11-18`; `Info.plist` 0.2.5 (build 9).
- **Reason**: Ship the leverage rework and Mark as to review.
- **User feedback**: "m=0.5h，开始实现，完成后发版。"
- **Result**: Released via PR develop → main and `make release` signed by team 5KZD8GBF7G.

## feat(overview): rework leverage for held work and away time

`c5b3228` | 2026-11-18

- **Changes**: `Activity.held`/`heldSince`, held lane rows (`value` = hold start, epoch s; legacy 1 = the row), `ActivityRow.heldSince`/`.held`, `Activity.laneRow`; one-time `HeldBackfill` migration (meta `heldSince`); `Store.held(before:)`, `awayEnd(across:)`; `ActivityReport` present/away work and buckets, `heldHalfLife` 15 min, `awayPrior` 30 min, `leverage(present:away:active:)`, departure-attributed `creditWork`, present-only rolling leverage; `SessionTimeline` merges same-lane rows; panel window 4 h → 1 h with an hourly-mean baseline; LeverageDays bars per slice; new strings in 9 locales; spec, changelog, precipitation doc `261118_leverage_metric_design.md`; `HeldWork` test suite.
- **Reason**: A background training run inflated leverage, low-presence days exploded, and the sidebar figure fell as the user started working.
- **User feedback**: 后台训练不应把杠杆推高；天与天、人与人可比（无标准工作日）；直接温和递减，不要全额宽限期；鼓励好的委托；不要 2h 下限；5 个并行训练应高于 1 个；浮窗改为最近 1h；"m=0.5h，开始实现，完成后发版。"
- **Process**: Anchor scenarios and replay of real history scored candidate models (shipped: day median 3.55, max 8.6; live figure falling while working 12.9 %). Adversarial review found 4 bugs, all fixed: the backfill discounted sessions with no turns (removed, or unhooked), discounted background agents' work after a Stop (turn ends now via `end(ofTurn:)`), a relaunch restarted a hold's decay at full weight (rows now carry the hold start), and the migration ran past a stale heartbeat (now cut there). `make test` 251 pass, `make l10n` clean.
- **Result**: Leverage = Ep/P + Ea/(P + m), held work weighted τ/(τ+h); sidebar shows today; panel shows the last hour.
- **Notes**: Historical background agents whose calls were trimmed from `tools` still read as held. `previousSoFar` includes absences that run past its cut, so the change against it leans slightly up. Telemetry's `leverage` changed meaning with no version marker beyond the app version.

## feat(review): let a reviewed card be marked to review again

`50d1574` | 2026-11-18

- **Changes**: `SessionState.markedUnreadAt`, `markUnread(at:)`, `heldUnread` (`Models.swift`); `AppModel.markUnread`; auto review (`checkFocus`) skips `heldUnread` sessions; "Mark as to review" in the panel card, rail card and main-window session menus for `.done`; 9 translations; spec, changelog; test `reviewedTurnCanBeMarkedToReviewAgain`.
- **Reason**: Users want to put a turn they glanced at back to 待验收 to come back to it.
- **User feedback**: 新增标为未读（待验收）功能。
- **Process**: `make test` (245 pass), `make l10n` clean.
- **Result**: 已验收 card → context menu → 待验收; flash clock restarts at the mark.
- **Notes**: Without the `heldUnread` guard, auto review would clear it on the next focus tick when the panel is non-activating and the pane stays in front. The guard is `markedUnreadAt == unreadSince`, so a click (nil) or a new finished turn (new date) ends it, and it survives relaunch. Pickup-time stats count the wait from the mark like any other 待验收.

## chore(release): bump the version to 0.2.4

`9062daf` | 2026-11-14

- **Changes**: `CHANGELOG.md` Unreleased → `[0.2.4] - 2026-11-14`; `Info.plist` 0.2.4 (build 8).
- **Reason**: Ship the pushback index, the interrupted-turn fixes, the card drag rework and the background-wait stuck fix.
- **User feedback**: "解决之后发版本、上线。"
- **Result**: Released via PR develop → main and `make release` signed by team 5KZD8GBF7G.

## fix(stuck): let a held turn wait on background work while alive

`ac1def5` | 2026-11-14

- **Changes**: `StuckDetector.heldByLiveAgent` (turn ended, `backgroundTasks` non-empty, `agentPid` known) skips the silence check; tool-duration and process-exit checks unchanged. Tests `heldTurnIsNotFinishedByTheStuckCheck`, `silenceAppliesWithAStartedBackgroundAgent` updated: silence still fires for a held turn with no known pid.
- **Reason**: LY-Analysis session `c327fd7e` ended its turn with a background Bash (`until ssh … pgrep run_v9.sh; do sleep 600; done`) waiting on an ~8 h training run; the silence rule flagged it 可能卡住 · 329 分钟无新事件.
- **User feedback**: "实际上是在等训练（有shell）。解决。" then "解决之后发版本、上线。"
- **Process**: Read the stored session JSON (status running, `backgroundTasks: [blh6vif86]`, last turn ended 334 min before the next prompt). Earlier design kept silence for held turns "in case a notification never comes"; with a live pid a lost notification is rare and process exit already ends the session.
- **Result**: `make test` 244 passed.
- **Notes**: A held session whose notification is truly lost now stays 运行中 until the process exits or the user prompts. Sessions without a pid keep the old silence fallback.

## feat(overview): add pushback index of turns the user cut short

`d1382ae` | 2026-11-14

- **Changes**: `Turn.interrupted`; `AgentEvent.Kind.interrupted(lastMessage:)` (hook: marks + ends the turn) and `.interruptSeen(at:)` (transcript: marks only, metadata before the stale guard, 5 s slack so an Esc-then-retype marker does not mark the new turn); `ActivityRow.Kind.interrupt` once per ended+marked turn; `ActivityReport.interrupts/interruptTurns/interruptRate`, base bounded by `interruptsSince` (meta set on first launch of this version) and `rebuiltUntil`. Overview top-row chip "Tool calls" → "Pushback"/杠精指数 (% only, count in tooltip). Sources: Claude transcript marker `[Request interrupted by user…]` (exact content, no tool_result/sidechain/shutdown), Codex rollout `turn_aborted`/`interrupted`, Cursor `stop.status=aborted`, Kimi `Interrupt`, Cline `TaskCancel`, Hermes `on_session_end.extra.interrupted`, pi `agent_settled.aborted`, omp last message `stopReason=aborted`, OpenCode `session.error MessageAbortedError` → `turn_end interrupted`. Generic: a prompt into an open turn ends it and marks it, except `<task-notification>` and answers while needsInput. Claude `StopFailure` hook installed → turnEnd. Done alert suppressed for interrupted turns.
- **Reason**: User wants to see how often they cut agents short; tool-call total was low-value.
- **User feedback**: "加入一个新的指标，杠精指数……可以替换掉当前在主界面显示的工具调用次数的总计数"; chose: hard stops + mid-run prompts count, permission denials do not; Codex via transcript; all agents incl. plugins; % only.
- **Process**: Research agent verified each agent's signal. Adversarial review found 8 issues, all fixed with tests: substring marker matched quotes/tool results; API errors read as interrupts (StopFailure); answers to questions counted; marker double-marking next turn; Kimi sub-agent Interrupt; out-of-order interrupt hook; pre-upgrade turns diluting the rate; OpenCode aborted set leak. `pluginSourcesParse` test transpiles the 3 plugin sources with bun.
- **Result**: `make test` 244 passed; `make l10n` clean.
- **Notes**: Claude install shows outdated until hooks are updated (StopFailure); pi/omp/OpenCode plugins need updating from Settings. Gemini/Copilot/Droid/Qwen/Kiro/Windsurf only get the generic prompt rule. Newer OpenCode (`session.execution.interrupted`) not handled. Claude queued-message UserPromptSubmit timing is medium confidence.

## fix(board): drag cards by themselves and let every card move

`5df155d` | 2026-11-09

- **Changes**: `BoardList` (SessionViews.swift) drops `.draggable`/`.dropDestination` and the blue insertion bar for a `DragGesture` (high priority, 4 pt): the lifted card follows the pointer (scale 1.025, shadow, closed-hand cursor), the cards it passes slide a slot, the drop commits through `AppModel.reorder`. Travel is limited to the card's group with a rubber band past its ends. `BoardPanel.sendEvent` turns `isMovableByWindowBackground` off for a press over a `PanelDragExempt` marker (behind each card), on again elsewhere. `Board.lane` (pinned cards, else the unpinned cards of one tier), `Board.Placement`/`freshness`/`placement(between:and:now:)`; `Preferences.placed` (`placedSessions`, latest 200). Context-menu Move up/down use `reorder` too; `AppModel.step`/`move` removed.
- **Reason**: Two causes of "拖动无效": (1) only waiting/running cards had a manual order, so a dragged 待验收/已验收 or pinned card snapped back, and most cards on the board are finished; (2) dropping a card on the next one inserted it before that card, i.e. in place, so a one-step move down did nothing.
- **User feedback**: "当前版本的 APP 的侧边栏的上下拖动无效。而且需要你把拖动的效果做得更好一些。需要直接拖动卡片，而不是直接显示一个蓝色的条子来替代卡片". Asked about the rule, chose "全部可拖": every card, within its group; finished cards keep the dragged place until active again.
- **Process**: Synthetic CGEvent drag on the installed folded rail (temporary os_log of frames/drag): the gesture got the events and the window stayed put (only the peek resized it); the card dragged was finished (empty lane), confirming cause (1). Later runs got no events: the screen had locked, so the full drop path was not exercised end to end. Independent review found and fixed: a cancelled gesture (card leaves the board, list replaced) left `drag` set and the cursor pushed → cleared on board change/disappear; slot used the card's middle so a tall card could not reach its lane's ends → leading edge; drop offsets and reorder used different curves → same `.snappy`; markers of cards scrolled under the header blocked moving the panel → `visibleRect`.
- **Result**: `make test` 230 passed (2 new: lanes, placement); installed.
- **Notes**: A finished card's placement is honoured while `quietSince <= at`; a click (reviewedAt) or event after the drag returns it to plain freshness. No auto-scroll while dragging past the list's visible edge. A drag starting on selectable text in an expanded card moves the card. Any change to the card's group mid-drag cancels the drop. The main window's sidebar has no drag.

## chore(release): bump the version to 0.2.3

`b930a35` | 2026-11-09

- **Changes**: `Info.plist` 0.2.3 (build 7); CHANGELOG `[Unreleased]` → `[0.2.3] - 2026-11-09`.
- **Reason**: Release the rail peek loop fix, the agent-launched stuck fix and the local signing fix.
- **User feedback**: "我自己测试问题已经解决 帮我发版。"
- **Notes**: The keychain also holds an expired `Apple Development: artrix@artrix.tech (7XZ34D8PVC)` cert (SHA-1 AA1FC361…, expired 2026-10-28); the valid one is 8802117065FFE2F2733A17C37CC6D072BB96B785, team 5KZD8GBF7G.

## fix(panel): stop the rail opening and shutting under a resting pointer

`043f1d5` | 2026-11-08

- **Changes**: `FloatingPanelController` keeps `peekStart`, the folded rail's hot zone when a peek begins; `checkPeek` ends the peek only when the pointer is outside both it and the open panel's hot zone; `endPeek` clears it.
- **Reason**: The folded rail can be taller than the open panel (few cards, "没有进行中的任务"), and both keep their bottom edge pinned to the screen. A pointer resting in the band between their tops: rail under it → peek opens → open panel's top drops below it → peek ends → rail grows back under it → opens again, about twice a second.
- **User feedback**: "朋友反馈，dock在侧面的时候，app反复抽搐。研究解决方案。" plus a 3.5 s phone video.
- **Process**: Toggling the Dock to the right (autohide on/off) with synthetic pointer moves did not reproduce it. The video showed the pointer still, the panel low on the screen beside a right-side Dock, alternating between a short open panel and a taller rail whose top reached the pointer. Not reproduced locally after the fix (this machine's panel fills the screen height either way).
- **Result**: `make test` 228 passed; installed.
- **Notes**: Open, still: during screen-parameter changes (Dock moved/resized) the panel is not re-snapped or re-docked (`didChangeScreenParameters` only runs `updateRoom`), so a rail can end up under a side Dock with a negative-width hot zone. Each unfold also first asks for a height over the usable area (939 > 907), which AppKit clamps before the next fit corrects it.

## fix(signing): sign local builds with the release team

`0593e4c` | 2026-11-06

- **Changes**: `scripts/bundle.sh` no longer signs with the first keychain identity. It reads each identity's certificate `OU` (`security find-certificate -c <CN> -p | openssl x509 -subject -nameopt RFC2253`) and signs with the SHA-1 whose team is `YAAK_RELEASE_TEAM` (default 5KZD8GBF7G), failing loudly when none matches. `YAAK_SIGN_IDENTITY` still overrides.
- **Reason**: The keychain holds two Apple Development certificates from different teams. "First identity" picked DAYOU INC (5JF32B7C33), so every local `make install` replaced the release build with an app carrying a different designated requirement, and macOS dropped the Accessibility grant. Sightings on 2026-11-04 and again today.
- **User feedback**: "之前就出现过一样的问题。因为你现在安装的似乎是开发版本的，然后这个证书和之前我安装的 Release 版本的不一样。有没有办法解决这个问题？这会导致现在的辅助功能用不了"
- **Process**: `codesign -d -r-` on the installed app showed `certificate leaf[subject.CN]` as a hex blob for 4D5TXM7349, while the v0.2.2 release uses `certificate leaf[subject.CN] = "Apple Development: … (7XZ34D8PVC)"` — different DR, so TCC does not match the old grant. Signing by that CN also raises `unknown exception`; signing by SHA-1 works.
- **Result**: `make install` signs with 8DBAAC4F… (team 5KZD8GBF7G); the installed app's DR is now byte-identical to v0.2.2's and `codesign --verify --deep --strict` passes.
- **Notes**: A SHA-1 names one certificate; on renewal the cert keeps its CN but changes its hash, and the team lookup then returns the new one automatically. The TCC grant itself could not be inspected (no per-user TCC.db, the system one needs sudo); if Accessibility is still off, `tccutil reset Accessibility com.artrix.yaakanban` and grant again.

## fix(stuck): end agent-launched sessions when their process exits

`710a372` | 2026-11-06

- **Changes**: `yaak hook` sets `HookEnvelope.calledByAgent` when `CLAUDECODE=1` (except for Claude Code's own hooks, which inherit it as well). `AppModel.ingest` copies it to `SessionState.calledByAgent`. `StuckDetector` turns a running/stuck session with a dead pid into idle when `parentId != nil || calledByAgent`, where it used to require `parentId` alone. New test `agentCalledProcessExitIsNotStuck`.
- **Reason**: 11 `artrix-finance` Cursor lanes showed 可能卡住 · 进程已退出 after finishing (drive.log `exit 0`, DONE written). `cursor-agent --print` sends no `stop` hook (only the 0.2.x `stop` entry is installed, and the CLI never fires it in -p), so the turn never ends. They were launched with `nohup drive.sh &` from Claude's Bash, so cursor-agent was reparented to launchd (PPID 1), the ancestor chain lost the claude pid, and `CallerLink` found no parent.
- **User feedback**: "这些 Cursor 都是由其他的 agent 的，比如说 cloud code 的调用的。在这个时候，即使已经任务完成了，还会显示可能卡住，解决这个问题"
- **Process**: history.sqlite: all 11 had `parentId = nil`, one open turn with no `endedAt`, and dead pids. Live `ps eww 81641`: PPID 1, `CLAUDECODE=1`, `--print`. The claude process itself has no `CLAUDECODE`.
- **Result**: `make test` 228 passed in 43 suites. The 11 old cards keep their state: their sessions predate the flag.
- **Notes**: Codex/other callers are not detected by env yet; they still depend on the ancestor link. A user-run top-level session whose process dies mid-turn still goes stuck (process exited).

## chore(release): bump the version to 0.2.2

`f7caeb5` | 2026-11-05

- **Changes**: `Info.plist` 0.2.2 (build 6); CHANGELOG `[Unreleased]` → `[0.2.2] - 2026-11-05`.
- **Reason**: Release the telemetry launch/quit counters, the Wave jump fix and the 1-minute away cooldown.
- **User feedback**: "pr到dev，devpr到main，release新版"
- **Notes**: Release signing identity (team 5KZD8GBF7G) signs fine; the 4D5TXM7349 local-install cert answers `unknown exception`.

## feat(telemetry): count installs, updates, quits and abnormal exits

`4431afb` | 2026-11-05

- **Changes**: New `TelemetryEvent`s `app_install`, `app_update`, `abnormal_exit`, `quit_user|update|relaunch|system`; report schema 2 with `updated_from` (ledger `updatedFrom` per day, Aptabase prop `updated_from`); `TelemetryLaunch.classify` in YaaCore. `TelemetryReporter` classifies the launch at init (before `Updater.start` rewrites `lastRunVersion`), keeps a `telemetryRunning` defaults flag, flushes launch events on the first tick with telemetry on; `noteQuit()` in `applicationWillTerminate`. Updater and `AppLanguage.relaunch` set `TelemetryReporter.quitReason`; `applicationShouldTerminate` reads `kAEQuitReason` for logout/restart/shutdown. Docs: telemetry.md, spec §6, CHANGELOG.
- **Reason**: No signal for installs, update uptake or why the app stops running.
- **User feedback**: "需要补充当前软件的一些遥测，例如在新安装、版本更新、用户主动退出等事件上也需要做一些埋点"; chose all four event groups, folded into the daily report, with the from-version.
- **Process**: `make test` 227 passed (4 new: classify, updatedFrom lifecycle, old-ledger decode, report/event props). `make install` failed: `codesign` answers `unknown exception` for any file (keychain/signing environment), so not run in the real app.
- **Result**: Code done and unit-tested; quit and abnormal-exit paths not yet observed in a running app.
- **Notes**: Install = no `lastRunVersion` and neither `history.sqlite` nor `telemetry.json` (older builds left data but no version). Install is counted only if telemetry is turned on in that first run. `make install`/`pkill` sends SIGTERM, which skips `applicationWillTerminate`, so dev reinstalls show up as `abnormal_exit` (debug-flagged builds only if built debug; release `make install` builds count too).

## fix(jump): bring Wave to the front even when YaaKanban is inactive

`836111f` | 2026-11-05

- **Changes**: `NSRunningApplication.bringForward()` in `TerminalJumper.swift` (yieldActivation + activate + AX `kAXFrontmostAttribute` when trusted); Wave jump and resume use it.
- **Reason**: Since macOS 14 `activate()` is cooperative; YaaKanban is an LSUIElement app with a `.nonactivatingPanel`, so it is rarely active and the system often ignores its request. The tab press goes through AX, so tabs switched while Wave stayed behind.
- **User feedback**: "目前经常无法点击打开wave，但能跳转tab"
- **Process**: A CLI probe from the terminal activated Wave with all three methods (the terminal parent is active, so not representative). A background LSUIElement test app could not be launched (`open` -10825) and the user's live desktop made front-app checks noisy; stopped and fixed per API semantics. `make test` passes (223 tests).
- **Result**: Not yet confirmed in daily use; needs the user to click Wave sessions from the panel with another app in front.
- **Notes**: Tabby, editors and plain terminals still call `activate()` and may show the same symptom; switch them to `bringForward()` if reported.

## docs(release): pin release signing to team 5KZD8GBF7G

`6efbb6b` | 2026-11-04

- **Changes**: AGENTS.md repo rule on release signing (team 5KZD8GBF7G, which cert is which, how to sign); `scripts/release.sh` comment; precipitation `261104_release_signing_team_mismatch_repair.md`; corrected the 0.2.1 devlog note. Outside git: re-signed the 0.2.1 zip and DMG with team 5KZD8GBF7G and replaced them on the GitHub release.
- **Reason**: 0.2.1 shipped signed by team 5JF32B7C33; `Updater.verify` rejects a different team, so 0.1.x/0.2.0 installs could not update.
- **User feedback**: "用户反馈无法更新……用户版本0.1.2"; "帮我走1，替换。"; "文档要明确未来签名。另外告诉我两个签名对应什么团队"
- **Process**: `codesign -dv` on the published zips: 0.1.2 and 0.2.0 are team 5KZD8GBF7G, 0.2.1 was 5JF32B7C33. Re-signed the 0.2.1 app (helper first, then the app), and every other file is byte-identical. Rebuilt the zip with `ditto` and the DMG with `scripts/dmg.sh`. `gh release upload --clobber` hit a 502 after deleting the DMG; the retry uploaded both. The downloaded release files `cmp`-match the local ones, and the zip's app shows team 5KZD8GBF7G.
- **Result**: 0.1.x/0.2.0 installs can update to 0.2.1 again; the cached bad copy is re-downloaded on the next check.
- **Notes**: Anyone who installed the 0.2.1 DMG before 2026-11-04 runs a team-5JF3 build and must install manually once. `bundle.sh` still signs with the first keychain identity unless `YAAK_SIGN_IDENTITY` is set.

## feat(away): shorten the away cooldown to 1 minute

`25398a5` | 2026-11-02

- **Changes**: `AppModel.awayAfter` 120 → 60 s; settings footer, 9 localizations, spec and CHANGELOG say 1 minute.
- **Reason**: Judge "at the computer" sooner.
- **User feedback**: "判定在不在电脑前的冷却时间改成1min"
- **Result**: make build passes.

## chore(release): bump the version to 0.2.1

`d8b89d1` | 2026-11-01

- **Changes**: `Resources/Info.plist` 0.2.0 (4) → 0.2.1 (5); CHANGELOG `[Unreleased]` entries now under `[0.2.1] - 2026-11-01`.
- **Reason**: Release the detail page, CPU, panel header and sidebar logo work.
- **User feedback**: "完成之后发新的版本，小版本号+1。"
- **Process**: make test 223 pass; make l10n 0 problems. Read "小版本号+1" as the last digit, as 0.1.1 → 0.1.2 was.
- **Notes**: Correction (2026-11-04): first published signed by team 5JF32B7C33, but 0.2.0 is team 5KZD8GBF7G, so the update was rejected. The release files were re-signed with 5KZD8GBF7G; see the docs(release) block above.

## style(main): lower the sidebar's Overview row by 2 pt

`cca29b8` | 2026-11-01

- **Changes**: `OverviewPill` in `MainSidebar` gets `.padding(.top, Space.xxs)`; the list head and list move down with it. Design `sidebar-v24`.
- **Reason**: User request.
- **User feedback**: "home/杠杆栏整体下移2pt"
- **Result**: make build; make install; snapshot at 2×: capsule top 38 → 40 pt, 活跃 96 → 98 pt; logo 12.5 pt from the top, 14.5 pt from the capsule (no longer equal, by request).

## style(main): bring the sidebar logo halfway back to its earlier size

`4eb1a67` | 2026-11-01

- **Changes**: `BrandLockup.logo`: name `.system(size: 11.5, weight: .semibold)` (was `.ui(.callout)`, 12; before fd0396b `.footnote`, 11), `BrandGlyph(size: 14)` (was 15; before 13). Spec clause, design `sidebar-v23`.
- **Reason**: User decision: the enlargement went too far; halfway between the two.
- **User feedback**: "Logo 整体小一点点。之前有一次让你放大，请你改到当前的大小和之前那个比较小的状态的中间的位置"
- **Process**: Snapshot measured at 2×: mark 12.5 pt from the window's top and from the capsule (the 38 pt row still centres it).
- **Result**: make build; make install.
- **Notes**: 11.5 pt has no `TextSize` token; it is a raw size for this lockup only.

## style(main): restore the Overview row's height and even the logo's gaps

`eaf2630` | 2026-11-01

- **Changes**: `OverviewPill.height` back to 40 pt; the logo row drops its `.padding(.bottom, Space.xs)` (from 90095e0); the list head's top padding `Space.l` → `Space.m + Space.xxs` (12 → 10 pt). Design `sidebar-v22`.
- **Reason**: The user wanted the slimmer row's spacing, not a shorter button; and the logo as far from the window's top as from the row below.
- **User feedback**: "按钮本身的高度请恢复到原来的高度，只是说希望上下的留白保留现在这个缩窄之后的版本。另外确保红绿灯这一行的 logo 的到顶上和到下面这一行的上下留白等距离"
- **Process**: Measured on `yaak snapshot` main.png (2×) at x 150 pt: v21 logo mark 12 pt from the top, 16 pt to the capsule; v22 12 and 12 pt, capsule 40 pt, 活跃 at the same y as v21.
- **Result**: make build; make install.
- **Notes**: The 38 pt logo row centres the 15 pt mark, so equal gaps follow from the row height alone; any padding under it unbalances them.

## style(main): slim the sidebar's Overview row

`4c816da` | 2026-11-01

- **Changes**: `OverviewPill.height` 40 → 34 pt (the house button's circle and the capsule beside it); content and the hover label's offset follow it. CHANGELOG, design `sidebar-v21`.
- **Reason**: User request.
- **User feedback**: "收窄一点侧边栏的home按钮这一行上下两端的留白"
- **Result**: make build; make install; before/after snapshots in `design/history/sidebar-v21`.

## fix(panel): keep the header row inside a narrow panel

`3b0cf69` | 2026-11-01

- **Changes**: `BoardHeader`'s `ViewThatFits` gains two rows after the unnamed one: `chips: .tight` (row spacing 6 → `Space.xs`, chip spacing 4 → `Space.xxs`, chip padding 7 → 4 pt) and `chips: .bare` (the same, chips without their capsule, 2 pt padding). `CountChip.Style` (new, `Theme.swift`; default `.regular`, so the sidebar capsule is unchanged). The fitted row sits in `.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)`. CHANGELOG Fixed, design `panel-v1`.
- **Reason**: Docked at 300 pt (the minimum) the header holds the fold button, three window buttons and ×; with four state chips even the unnamed row was ~20–30 pt too wide. `ViewThatFits` then lays out its last child at its ideal width and the panel centres it, so the logo was clipped on the left and × pushed out on the right.
- **User feedback**: "严重bug。悬浮窗在四色badge都出现的时候会导致布局变动" (screenshot), then on a test build "仍看到是这个问题" and "左侧没有边框宽度了 右侧很大".
- **Process**: Test build 1 (counts 12/3/15/8, one extra button) fit in the 300 pt snapshot, but the live docked panel adds the fold button: six buttons, still too wide for the tight row, and centred. Added the bare row and leading alignment; test build 2 (12/13/15/18, two extra buttons) fit with the logo at its inset. `.frame(maxWidth: .infinity, alignment: .leading)` alone does not stop the centring when the child overflows; `minWidth: 0` added. Reverted the test code and reinstalled.
- **Result**: make build; make install.
- **Notes**: Five buttons (docked) with four two-digit chips leave ~6 pt; past that the row now overflows on the right only.

## style(main): leave a little more room under the sidebar logo

`90095e0` | 2026-11-01

- **Changes**: `MainSidebar` logo row gets `.padding(.bottom, Space.xs)` (4 pt) under its 38 pt frame, so the logo stays level with the window buttons and the Overview row moves down 4 pt. Design `sidebar-v20`.
- **Reason**: User request.
- **User feedback**: "logo行到下一行的间距稍微大一点点"
- **Result**: make build; make install; before/after snapshots in `design/history/sidebar-v20`.

## fix(codex): ask before reopening a quit Codex app's thread

`pending` | 2026-11-01

- **Changes**: Dropped the no-dialog shortcut in `AppModel.jump`; `reopenAlert` gets a Codex app branch ("Open this conversation in the Codex app?", buttons Open in Codex / Copy Resume Command / Cancel). First button goes through `jumper.resume`, which opens `codex://threads/<id>`. Two new strings in all 9 tables.
- **Reason**: Relaunching Codex on a click with no question was unwanted.
- **User feedback**: "现在codex退出之后 点对应对话 没有提示就会重新开codex 需要有询问。"
- **Result**: make build; make l10n (0 problems); make install.

## fix(codex): open a quit Codex app's thread instead of a terminal dialog

`cce5856` | 2026-11-01

- **Changes**: `TerminalJumper.codexAppThread` (new): a Codex session with no `TERM_PROGRAM` and no Wave block is the app's; returns `codex://threads/<id>`. `AppModel.jump` opens it directly for a gone session (no reopen dialog); `resume`/`runsResume` use it instead of `s.terminal == nil`.
- **Reason**: The app's hooks carry no terminal env, but the envelope stores an empty `TerminalContext` (`{}`), never nil, so the old `terminal == nil` check never matched. Once the Codex app quit (pid dead → gone), the click showed "终端不接受外部输入命令… 切到终端并复制".
- **User feedback**: "目前codex无法打开桌面版…需要允许打开桌面版并跳转到对话"
- **Process**: Confirmed in history.sqlite: app sessions have `terminal = {}` and a dead `agentPid`; CLI sessions carry `termProgram`.
- **Result**: make build; make install.
- **Notes**: The URL scheme launches Codex if it has quit. A Codex CLI in a terminal that sets no TERM_PROGRAM would now open the app instead; that thread is in the app too, so it still lands on the conversation.

## feat(main): enlarge the sidebar logo and sweep light across it on hover

`fd0396b` | 2026-11-01

- **Changes**: `BrandLockup` (new, `MainWindow.swift`) replaces the inline name + mark on the window-button row: name `.callout` semibold (was `.footnote`), `BrandGlyph(size: 15)` (was 13). A lit copy (name in `.primary`, `BrandGlyph(lit: true)` columns at full ink, new parameter in `Windows.swift`) is masked by `Sweep`, an `Animatable` modifier whose band position is the fraction of an ever-growing phase, so each pass animates n → n+1 without a reset frame. While hovered: one 0.9 s easeInOut pass every 2.6 s (`task(id: hover)`, cancelled on exit); Reduce Motion fades the lit copy in instead. Spec, CHANGELOG, design `sidebar-v19`.
- **Reason**: User request.
- **User feedback**: "主页的logo稍微大一点点，hover要有流光效果。"
- **Process**: Hover can't be captured by `yaak snapshot`; a temporary build set the phase to 0.5 (band halfway), snapshotted dark and light, then reverted and reinstalled.
- **Result**: make build; make install; the halfway frame lights "Kanb" and the columns under the band in both appearances.
- **Notes**: Animates only while hovered (no idle cost). Release `make install` took ~10+ min this time.

## feat(main): redesign the session detail page around what the session came to

`b6c90bf` | 2026-11-01

- **Changes**: `DetailView.swift` rewritten, `DetailParts.swift` (new: `DetailCard`, `StatTile`, `PhaseStrip`, `ShareBar`, `TimeBar`, `MarkdownView` + `MarkdownCache`, `ReplyText`). YaaCore: `SessionInsight.swift` (new: `ToolKind` by tool name and command head, `Turn.byUser`/`reportsTask`, `TurnInsight`, `SessionState.end(ofTurn:)`, `SessionInsight`, `SessionTimeline`), `Markdown.swift` (new: block parser, fences, lists, folding), `Store.activity(session:)` (lane + reply rows of one session), `AppModel.sessionActivity`. Snapshot entry `main-detail` (1000×2000). L10n: detail keys in 9 tables (449 keys, 0 problems), 5 stale keys dropped. Spec §5 line, CHANGELOG, Architecture. Tests `SessionInsightTests` (223 total pass). Design `detail-v1`.
- **Reason**: The page showed raw text (unrendered Markdown, raw commands, four raw token numbers); the product analyses sessions rather than chatting with agents.
- **User feedback**: "需要优化当前主界面的每个任务内部的详情显示……提出一些适合呈现在主界面里面每一个对话的详情的信息" then "按照你的方案来做。1，选B 2，可以 3，折叠保留 4，资源要显示。最上面可以主要显示用户关心的数据，例如对话消耗的token、来回轮次、花在这个任务的时间、用户input数量等"
- **Process**: Scope agreed with the perf session (yaakanban-6a): it owned AppModel/Store save paths and animations, this change the detail page; `Store.activity` added after its commit. Adversarial review found open turns counted to now, overlapping rebuilt spans, double-counted input, `complete` false with sub-agents, negative durations, nested/4-backtick/one-line fences, a huge single block, deep indents, uncached inline parsing, non-web links, duplicate ForEach ids, TimeBar total, PhaseStrip overflow, verify words matched as substrings, no memoization; all fixed. Renders then showed task notifications as prompts (→ `byUser`), "you came back" after a background task (→ only before a user's prompt), and a 42-call turn as 34 s because Claude stopped before its background agents finished (→ a turn ends at its Stop or its last call's end, whichever is later, capped at the next prompt).
- **Result**: make test 223 pass; make install; snapshots in `design/history/detail-v1`.
- **Notes**: Not fixed: `ToolSummary` paths (str_replace_editor records "command", apply_patch only its first file, 120-char cap); the body still re-evaluates on any session's change (Memo keeps the derived data); the "In progress" clock moves only on re-render; one stale frame on session switch; huge sessions draw many TimeBar pieces; "answered" is 0 for sessions recorded before reply tracking; the tool log count includes sub-agent calls, the turns figure does not.

## perf(app): batch session saves and run status animations on layers

`9b0dd1f` | 2026-11-01

- **Changes**: `AppModel.update` marks sessions unsaved; `flushSaves` (2 s debounce) encodes them on `yaak.save` and writes one transaction (`Store.encode`, `Store.save(batch)`); `stop()` → `saveAllNow`; `remove` drops the pending save. `LoopLayer.swift` (new): CALayer + CABasicAnimation for the `StatusGlyph` spin and halo, the rail `StatusTrack` light, and the card `Flash`, replacing `keyframeAnimator`/`repeatForever`. `report` caches `Store.lanes(before:)` per range start, cleared when a lane row lands before a cached start. `scan` reads Claude transcripts on `yaak.peek` (`ClaudeSessionScanner.changedTranscript`) and drops a read when a hook arrived meanwhile (`forgetTranscript`, re-read next scan). Test `storeSavesEncodedBatch`.
- **Reason**: The app sat at ~48% of a core.
- **User feedback**: "对本软件进行性能观察和性能优化分析，目前观察到的比较大的问题是 CPU 占用率比较高" then "按照你的建议来优化，做1-2，后面3-5如果对功能没影响也可以做。"
- **Process**: `sample` of the live app: main thread ~65% in whole-window `NSHostingView.layout` per animation frame, ~13% `Store.save` (largest session JSON 939 KB, 6.8 ms encode, ~18 saves/s). Standalone harness: 20 SwiftUI spinners 3.1–3.6% CPU, CALayer ≈0%. Adversarial review: save path and lanes cache held; fixed a spinner ring 1 pt too small (`+1` inset) and stale background peeks; dropped a SIGTERM→terminate handler it showed blocks behind a main-queue `runModal` (make install could leave the old app running).
- **Result**: 60 s average 48.2% (7 running) → 17.9% (5 running); main thread idle 17% → 86% of samples; ingest/save/report no longer show in the main-thread profile.
- **Notes**: Item 3 (incremental `activeSessions`/board) not done; what is left is SwiftUI re-evaluating views on each `sessions` change plus the 1 s `TimelineView` clocks. A hard kill (pkill, crash) loses up to ~2 s of session snapshots; hooks re-report state. `yaak snapshot` freezes layer animations at rest (ring at 0°, light parked below the track).

## refactor(main): drop the trial sidebar heads

`f2ded66` | 2026-10-31

- **Changes**: Removed `SidebarHeadStyle`, the Settings › General trial picker, `Preferences.sidebarStyle` (and the user's `sidebarStyleTrial` default), `OverviewCard` (glass), `OverviewRow`, `OverviewTile`, `FootGlow` and the glow parts of `LeverageHeat` (only `ink` left); `MainSidebar` always shows the logo row and `OverviewPill`; `LeverageFigure` always in the text color. Spec drops the trial clause.
- **Reason**: The user settled on D: "收尾，可以release了。"
- **Result**: make test 203 pass; make install; snapshot unchanged from v18.

## feat(main): make the slim capsule the sidebar head

`5273947` | 2026-10-31

- **Changes**: Default trial style `pill` (`Preferences` fallback; the user's stored value set to pill). Pill: house button first, a `.regularMaterial` capsule label "Overview" under it while hovered (replaces `.help`; head gets `zIndex(1)` so it covers the list head); capsule holds `StateCounts` (new, shared with the other styles' top row) at the left and at the right a 3×14 bar in `LeverageHeat.ink`, "Leverage" (secondary, `layoutPriority(-1)` so it truncates first) and the figure in `.primary` (`LeverageFigure(tinted:)`). Window-button row: name then `BrandGlyph(size: 13)` for pill; counts + name for the others. CHANGELOG, spec, design `sidebar-v18`.
- **Reason**: User chose D and reshaped it.
- **User feedback**: "默认使用最后一个方案……红绿灯这一行的 logo 换成完整的……图形放在右边……胶囊部分的左边放……Badge……概览页面按钮和胶囊的左右位置互换……hover 的时候要显示对应语言的概览的文案" then "右侧胶囊要显示杠杆文案……文字颜色还是用白色，但旁边可以有色块点缀"
- **Process**: Hover can't be screenshotted here (no Screen Recording grant; `screencapture -l` failed), so one build forced `hover = true` for a snapshot, then reverted and reinstalled.
- **Result**: make install; snapshots dark, light, Overview selected, hover label.
- **Notes**: The trial picker and styles A–C are still in; remove them once the user confirms D.

## feat(main): try four sidebar heads behind a temporary setting

`8ac138f` | 2026-10-31

- **Changes**: `SidebarHeadStyle` (glass, row, card, pill) picked by `Preferences.sidebarStyle` (UserDefaults `sidebarStyleTrial`, default glass) from a non-localized row in Settings › General; `MainSidebar.head` switches. New `OverviewRow` (B), `OverviewTile` (C), `OverviewPill` (D), shared `LeverageFigure` and `LeverageHeat.ink` (the heat's hue, legible in both appearances). Floating panel `BoardHeader` mark gets 4 pt leading padding. Design `sidebar-v17`.
- **Reason**: The 66 pt magenta capsule read as huge and out of key with the gray sidebar; the user asked for several versions to switch between, the setting to be removed once one is chosen.
- **User feedback**: "展开状态的logo，左侧要和下面卡片左侧对齐，再往右收一点点。另外，侧边栏现在还是太丑……你可以做几个不同版本让我切换看看（设置里面添加一项，未来选定后删掉）"
- **Process**: Measured the panel: mark and the figures card both started at x 20 px (10 pt), so "a little right" = 4 pt. Snapshotted each style by quitting the app, `defaults write com.artrix.yaakanban sidebarStyleTrial <style>`, relaunching (Preferences reads at launch); restored the user's value after.
- **Result**: make install; all four render in dark, light and with Overview selected.
- **Notes**: No spec or CHANGELOG change until a style is chosen; then delete the losers, the setting and its key.

## feat(main): quiet the home button and name the app on the button row

`4fb7c37` | 2026-10-31

- **Changes**: Window-button row: `Text("YaaKanban")` (footnote semibold, `Ink.secondary`) after the counts. Capsule: rim overlay dropped, only FootGlow + veil + shadow, inlined (the `Pane` modifier removed). Home button: no fill; while Overview is open `Circle` filled black 0.22 (dark) / 0.08 (light), follows the sidebar's scheme instead of forced dark. Capsule `BrandGlyph` 20→16. `BoardHeader` (floating panel) `BrandMark(size: 20)` (tiled) → `BrandGlyph(size: 14)`; `RailHeader` 17→14. CHANGELOG, spec, design `sidebar-v16`.
- **Reason**: User feedback on v15.
- **User feedback**: "原来红绿灯logo位置，增加文字logo……胶囊去掉高光边缘……home按钮，不点的时候没有背景，点了之后稍微深一点即可……图形logo小一点" then "超窄模式的侧边栏的图形logo也小一点，同时展开模式侧边栏的logo换成和超窄一样的"
- **Process**: Read "展开模式侧边栏" as the unfolded floating panel (its header held the tiled `BrandMark`; the folded rail the bare `BrandGlyph`). The menu popover header still uses `BrandMark(size: 18)`.
- **Result**: make install; snapshots main (dark, light, overview), panel and rail checked.

## feat(main): split the Overview card into a leverage capsule and a home button

`3134e72` | 2026-10-31

- **Changes**: `OverviewCard` is an HStack of a `Capsule` (`BrandGlyph(size: 20)` left, today's leverage figure right; not clickable) and a 66 pt `Circle` `Button` with `HomeMark` that selects Overview. Both use the new `Pane` modifier (the old FootGlow, veil and gradient rim; lit = veil 0.07 and the brighter rim, on hover or while Overview is open). New `Resources/Brand/home.svg` (220 × 160 path), copied into the bundle by `scripts/bundle.sh`, loaded as a template `NSImage` (`house.fill` fallback). `BrandGlyph` removed from the window-button row; counts stay. CHANGELOG, spec, design `sidebar-v15`.
- **Reason**: User redesign of the sidebar head.
- **User feedback**: "左部分是一个比较长的圆角胶囊……右边这个圆形是一个按钮……点击之后可以进入概览页面……提取成 SVG 形态……红绿灯这一行位置的图形化 logo 应该去掉" (artwork: a low house leaning on a tall one, 699 px PNG)
- **Process**: Traced the PNG by scanning pixel runs per row: shapes span x 241–460, y 271–429; polygons small (0,102)(56,74)(56,160)(0,160), big (56,52)(138,0)(220,52)(220,160)(112,160)(112,102)(56,74) at offset (241,270). Rasterized back: 497 of 21,874 filled pixels differ, all edge antialiasing.
- **Result**: make install; snapshots show capsule + circle filling the old card's width.
- **Notes**: The capsule's tooltip is "Today's leverage", the button's "Overview" (existing strings, no new localizations). Selected vs. unselected on the button is subtle (veil and rim only).

## feat(main): show the logo over the name on an open Overview card

`9d00849` | 2026-10-31

- **Changes**: `OverviewCard`'s left side, while Overview is the selection, is `BrandGlyph(size: 18)` over "YaaKanban" (footnote semibold, 4 pt apart) in place of YaaKanban over 概览. CHANGELOG, spec, design `sidebar-v14`.
- **Reason**: On Overview the page itself says 概览; the card names the app instead.
- **User feedback**: "在点开概览之后，概览字样不再显示，左侧显示Yaakanbanlogo，分两行，第一行图形，第二行文字，高度靠近。"
- **Result**: Snapshot `main-overview` shows mark over name; other pages unchanged.

## fix(core): forget a previous process's background agents on resume

`bcbf50a` | 2026-10-31

- **Changes**: `SessionReducer.apply` clears `backgroundTasks` when an event's `agentPid` differs from the stored one. Test `resumedProcessForgetsTheOldOnesAgents` (fails without the fix: `backgroundTasks` stays `["a1"]`). CHANGELOG Fixed line.
- **Reason**: Claude session cc693b52 (自制银质方案, artrix-reach) showed 可能卡住 · 10 分钟无新事件 after a finished turn. Its record held `backgroundTasks` a560d731e1c60dcd4 and a2f384fc22a8f3ce3, async Agent launches never notified (no `<task-notification>` with those ids in 98 turns). The process was `claude --resume` started 11:05:31 (pid 3826); `endTurn` saw `awaitsBackground` and kept the 11:16:45 stop running, so the 5 min silence check flagged it.
- **User feedback**: "有bug，这个对话已经完成了但显示卡住" (screenshot of the card)
- **Process**: Read a copy of `history.sqlite` (the app's store) only; no agent config or transcript read. hookOwner's pid is the agent process, stable within a run.
- **Result**: make test 203 pass.
- **Notes**: The stored pid of that card is already 3826, so the fix does not heal it until its next new process; turning off Settings › Compatibility › Wait for background agents (then on) clears it now. Not proven which process launched the two agents (the launch tools are older than the 200 kept); a notification lost within one process would still end in silence-stuck by design.

## feat(main): show the state counts on the logo row

`682509e` | 2026-10-31

- **Changes**: The sidebar's logo row holds `statusCounts(model.activeSessions)` as `CountChip`s (needs input, stuck, review, running; animated like the menu's) left of `BrandGlyph`. CHANGELOG, spec, design `sidebar-v13`.
- **Reason**: The colored count badges of sidebar-v1/v2 were wanted back, on the window buttons' line.
- **User feedback**: "在运行的原来的那些不同颜色的badge放到红绿灯logo行去"
- **Result**: make test pass; installed; snapshot shows 1 stuck and 3 running chips beside the logo, clear of the window buttons.
- **Notes**: Release 0.2.0 held at the user's request (PR #8 open, not merged).

## fix(main): make the Overview card a little shorter and tighter

`7b67500` | 2026-10-31

- **Changes**: `OverviewCard` height 72 → 66 pt; YaaKanban line to 概览 spacing 10 → 8 pt (`Space.m`). Design `sidebar-v12`.
- **Reason**: Requested.
- **User feedback**: "block稍微矮一点点，降低yaakanban文字和概览文字的距离一点点"
- **Result**: make test pass; installed; checked in zoomed snapshots.

## docs(design): archive the dropped home icon on the Overview card

`bb6638f` | 2026-10-31

- **Changes**: `design/history/sidebar-v11` and its README row; no code change.
- **Reason**: A house icon before 概览 was tried (filled, then outline and closer) and dropped.
- **User feedback**: "概览左边加上home的图标"; "图标和文字距离近一点，然后换一个简洁一点的图标"; "去掉home图标。"
- **Result**: Code back to `cd03eaf` (v10); reinstalled.

## fix(main): centre the logo between the window top and the card

`cd03eaf` | 2026-10-31

- **Changes**: The logo row is 38 pt tall (was 28 plus a 10 pt gap to the card), so the mark sits 19 pt down, midway between the window's top edge and the card; card top unchanged at 38 pt. CHANGELOG and spec wording follow; design `sidebar-v10`.
- **Reason**: On the window buttons' line (14 pt down) it sat too high.
- **User feedback**: "logo位置太上了，需要在窗体边缘和block上边缘中间"
- **Result**: make test 202 pass; installed; zoomed snapshot shows the mark midway.

## feat(main): put the logo mark on the window buttons' line

`9386d0e` | 2026-10-31

- **Changes**: `MainSidebar` gets a 28 pt top row with `BrandGlyph(size: 14)` (was 12) at its right edge; the card drops the glyph and keeps "YaaKanban" over 概览, its top still 38 pt (28 + 10). CHANGELOG, spec and design README (`sidebar-v9`) follow.
- **Reason**: Requested placement.
- **User feedback**: "帮我把概览block的yaakanban logo的图形logo移到红绿灯同一行、居右侧，比现在稍微大一点点"
- **Process**: System Events: window top -1142, close button at -1136 with height 16, so the buttons are centred 14 pt down, the centre of the 28 pt row. Snapshots don't draw the window buttons; checked the glyph in zoomed `main`/`main-overview`.
- **Result**: make test 202 pass; installed.

## fix(main): soften the Overview card's hover light

`0aeddb2` | 2026-10-31

- **Changes**: Hover lifts the 15% base veil to 7% instead of removing it, and the hovered rim tops out at 0.6 of the core hue instead of 0.8.
- **Reason**: The hover highlight read as too bright.
- **User feedback**: "现在hover高光太亮了。"
- **Result**: make test pass; installed.
- **Notes**: Hover can't be snapshotted; judged by the numbers (about half the previous lift), not seen.

## fix(main): more room between the logo and Overview on the card

`ae95377` | 2026-10-31

- **Changes**: `OverviewCard` logo line to 概览 spacing `Space.s` (6) → `Space.m + Space.xxs` (10 pt); card stays 72 pt.
- **Reason**: Still read as tight.
- **User feedback**: "另外 logo和"概览"再上下分开一点。"
- **Process**: Zoomed app snapshots, a session selected and 概览 (`design/history/sidebar-v8`).
- **Result**: make test 202 pass; installed.

## chore(release): bump the version to 0.2.0

`d6e965f` | 2026-10-31

- **Changes**: `Resources/Info.plist` 0.1.2 (3) → 0.2.0 (4); CHANGELOG `[Unreleased]` entries now under `[0.2.0] - 2026-10-31`.
- **Reason**: Release the design-system work as 0.2.0.
- **User feedback**: "完成之后，发新的版本，0.2.0，发release。"
- **Notes**: The only valid signing identity here is team 5JF32B7C33; 0.1.2 was signed by 5KZD8GBF7G (expired cert AA1FC361…), and `Updater.verify` only accepts an update from the running app's team.

## fix(main): fade the Overview card's rim light in gradually

`eec8dcd` | 2026-10-31

- **Changes**: Rim gradient stops white 0.2 @0 → white 0.08 @0.3 → hue ×0.15 @0.5 → ×0.55 @0.78 → full @1 (foot 0.45, hovered 0.8 as a second stroke faded in) instead of white 0.05 @0.45 straight to the hue at the foot. Hover no longer switches the canvas's opacity (Canvas can't animate it); `FootGlow.bright` gone, a 15% base-color veil over the light fades out on hover instead.
- **Reason**: The rim lit up abruptly low on the sides, and the hover brightening jumped.
- **User feedback**: "卡片高光要有渐变，现在突变。"
- **Process**: Zoomed app snapshots before (v6) and after, a session selected and 概览.
- **Result**: make test 202 pass; installed.
- **Notes**: Hover easing not seen live (snapshots can't hover).

## fix(main): roomier logo line and an arrow on the Overview card

`407a015` | 2026-10-31

- **Changes**: `OverviewCard`: logo line to 概览 spacing 3 → `Space.s` (6 pt); while 概览 is selected the right side shows `arrow.up.right` (footnote semibold, 0.45 / 0.75 on hover) instead of nothing.
- **Reason**: The logo sat too tight on 概览, and the card's right side was empty on 概览.
- **User feedback**: "卡片里面logo和概览俩字的距离有点小，做调整确保间距合适。另外，在不显示杠杆数字的时候右侧要有箭头"
- **Process**: App snapshots: a session selected (figure, 4.4×) and 概览 (arrow), dark; light.
- **Result**: make test 202 pass; installed.
- **Notes**: Card stays 72 pt; the taller text block still fits with room.

## feat(main): leverage-lit glass card carrying the logo

`3152266` | 2026-10-31

- **Changes**: The sidebar's separate logo row is gone; `OverviewCard` (72 pt, top 38 pt under the window buttons) carries `BrandGlyph` 12 + "YaaKanban" as a caption over 概览 (17 semibold), and today's leverage (figure 20 + "Today's leverage") on the right unless 概览 is selected (`onOverview`). Dark in both appearances (forced `.dark`). `GlassLight` replaced by `FootGlow`: near-black base in the hue, three screen-blended blurred lobes rising from the foot (19/23/29 s, drift ±0.12w, size morph), a pale core sliding along the edge (17 s); rim faint at the top, the core hue at the foot (brighter on hover). `LeverageHeat` back (hue 0.6→1.0 over log2(leverage)/3; dim gray without a figure). "Today's leverage" restored in 9 languages; help tooltip back off 概览.
- **Reason**: The user wants the figure visible off the 概览 page, the logo inside the card, and the old leverage-linked colors as a gradient, after a dark-glass reference lit from below.
- **User feedback**: "没在概览页还是要显示杠杆数据。另外，把logo合到卡片来，高度不合适的话可以做细微调整。" / "视觉风格参考。颜色还是老样子，需要有渐变，且与杠杆关联" (reference: dark glass card with a blue glow rising from its foot)
- **Process**: Layout specimen A (one row, 64 pt) vs B (name caption over 概览, 72 pt); took B to keep the name. Heat specimen at 1/2/3/5/8.5×/none, normal/hovered/on 概览, light and dark sidebars; the no-figure gray core read too white and was dimmed (glow 0.4, core 0.5). App snapshots dark and light (both on 概览, 4.5× → magenta).
- **Result**: make test 202 pass; l10n 408, 0 problems; installed.
- **Notes**: In the app only the 概览-selected state was rendered (snapshots follow the live selection); the figure-on-the-right state is seen in the specimen only. Motion judged from stills. The card reports today's leverage on every activity change even while hidden, for its color.

## feat(main): glass Overview card with morphing acid light

`97a7616` | 2026-10-31

- **Changes**: `OverviewCard` replaced by a 62 pt glass pane (55% of the 112 pt split card): only "Overview" (15 semibold) and an `arrow.up.right`, no figures; follows the appearance (no forced dark). Background: base fill (white 0.1 dark / 0.97 light), `GlassLight` (Canvas layer blurred at h×0.32, screen blend in dark; four ellipses lime/cyan/violet/pink on 17/23/29/37 s loops, each drifting ±0.14w/±0.3h and stretching rx 0.9±0.35h, ry 0.55±0.2h), a white frost veil fading to the foot, a top-left-lit gradient rim. Only `GlassLight` sits in the 30 fps `TimelineView` (paused when not key or reduce motion). Hover brightens light ×1.25 and the arrow; no selected fill. `LeverageHeat`, `HeatField`, `SeamGlow`, the help tooltip and the "Today's leverage" string (9 languages) removed.
- **Reason**: The split card read as ugly and too busy; the user wanted only the name and a calmer, glassy look.
- **User feedback**: "卡片高度降低到现在的55%，另外去掉一些元素，也不要再做左右分割的设计，太丑了。主要显示"概览"这俩字就行了，不在概览页面再显示杠杆数据。少一点内容。风格优化成：现代、玻璃感、科技光渐变（有一点酸感），动态效果比较柔和、光影的morphing。"
- **Process**: Offline specimen at t=0/5/10/15/20 s, normal and hovered, light and dark (`design/history/sidebar-v4`); app snapshots dark and light.
- **Result**: make test 202 pass; l10n 0 problems; installed.
- **Notes**: Motion judged from stills, not watched live; hover not rendered in the app (only in the specimen). In dark mode lime over pink can mix toward olive at some moments.

## feat(main): split Overview card with leverage heat and moving light

`f1ae97b` | 2026-10-31

- **Changes**: `OverviewCard` rebuilt after a red/black split reference: left 104 pt panel (figure + "Today's leverage") on `HeatField`, right black side with 概览, a ↑/↓ change chip vs yesterday so far (`Periods(.day).previousSoFar`, hidden without a base or at 0.0), "Agents … ÷ you …", state dots and a chart pill, `SeamGlow` bleeding the hue in. `LeverageHeat`: hue 0.6→1.0 over log2(leverage)/3 (1× blue, ~2.8× violet, 8× red), dim gray without a figure. `HeatField`: base gradient, three screen-blended radial lights on 13/19/29 s loops, a 12 s sheen, a top shade. Only the two backgrounds sit in `TimelineView(.animation(minimumInterval: 1/30, paused: reduceMotion || !key))`. `StateDiscs` removed. Card 112 pt.
- **Reason**: v2 discs still read as ugly; user wanted a cool, moving but quiet background and leverage colored low blue → high red.
- **User feedback**: "风格可以延续，但现在实现的卡片还是丑，里面的背景我希望是炫酷的动态的内容，但不要太抓眼。希望做成这种感觉。另外对杠杆做颜色分级，低是蓝，高是红，图上参考风格之外混叠一些动态效果。" (reference: a split card, red gradient figure panel left, black detail side right)
- **Process**: Offline specimen at 1.1/2/3/4.4/8×/none × t=0/4/8 s (`design/history/sidebar-v3/card-heat.png`); the no-data gray came out too bright and was dimmed. App snapshots dark and light. CPU: the installed app sat at 30–50% with the main window key; a build with the animation forced paused measured the same (40–50%), so the animation is not the cost. `sample` put most main-thread time in SwiftUI graph updates, NSWindow layout and `FloatingPanelController.fit/startSlide/place`.
- **Result**: make test 202 pass; l10n 0 problems; installed.
- **Notes**: The ~45% baseline predates this card by the measurement above; not investigated further (floating panel slide/fit and window layout are the leads). Motion itself was judged from stills at three moments, not watched live.

## feat(main): dark Overview card and on-demand search in the sidebar

`aea6e43` | 2026-10-31

- **Changes**: MainSidebar: logo back under the window buttons (top 34 pt); `OverviewCard` replaces `OverviewBlock`: dark (forced `.dark` scheme) 132 pt card, title + CountChips in the top row, "Today's leverage" and the figure at the foot, `StateDiscs` canvas (one nested glowing disc per counted state, most urgent innermost, tops evenly spaced; a gray disc when none); hover brightens, no selected fill. Search field no longer always shown: `listHead` (first section title + count + magnifier, ⌘F) is pinned above the list and becomes the search field + agent filter; Esc/cross clears query and filter. List gets a short top fade under the head. `yaak snapshot` adds `main-light` (aqua appearance). Strings: "Today's leverage", "Search" in 9 languages.
- **Reason**: The v1 block, logo beside the buttons and the permanent search read as ugly and out of tune with the rest.
- **User feedback**: "左边整个侧边栏现在被改的太丑了，非常的不协调……logo 还是要放到红绿灯下面去……概览区域整个的用户入口变得更大一些……比较炫酷的表达。用卡片的形式……内容又不要和右侧的有冲突，不要没有内容硬放内容……搜索栏不要常驻，放到活跃 agents……并排，放到右边有一个搜索的按钮"; "选中概览之后卡片不要有高亮。hover的时候还是要有。" References: glowing nested arcs (solar system), blue glass tiles, credit-score cards with a gradient art panel.
- **Process**: First pass drew one thin arc per session over the whole card: read as a Wi-Fi mark and crossed the figures. Second pass: one disc per state confined to the lower right, counts moved to the title row, agent hours dropped (the 概览 top bar has them). Rendered 1/2/4/0-state variants offline (`design/history/sidebar-v2/card-specimen.swift`); spaced disc tops so the fourth shows. Snapshots dark, light and with 概览 open, in `design/history/sidebar-v2`.
- **Result**: make test 202 pass; l10n 0 problems; installed.
- **Notes**: The search state and the hover look were not rendered (both @State); the logo's place under the real traffic lights is only seen in snapshots, which have a normal title bar. Leverage repeats the 概览 leverage card's figure by design (the one headline).

## feat(main): overview block in the sidebar, Dock icon while open

`d099684` | 2026-10-30

- **Changes**: MainSidebar: logo + name in the window-button row (leading 78 pt); `OverviewBlock` (today's agent hours, leverage, mean reply, CountChips; tap opens 概览) replaces the Overview nav row and BoardHeader; search under the block, pinned above the list; list masked to fade over its last 40 pt above 设置. `statusCounts` shared with BoardHeader. `Dock` (Windows.swift) holds the Dock icon while the main window or setup guide is open. `applicationShouldHandleReopen` returns false and opens guide/main itself after 0.3 s unless a notification was acted on within 1.5 s (`AppModel.notificationActedAt`). Spec revised (sidebar, Dock).
- **Reason**: User asked for the sidebar changes and the Dock icon; notification clicks opened the main window instead of going to the agent.
- **User feedback**: "1，左侧侧边栏，下方过渡到设置的位置需要有渐变遮罩 2，侧边栏顶上，概览区域整个需要改成一个更大的block，里面显示关键数据，点击就是打开概览显示 3，侧边栏搜索放到列表区域去 4，app主界面如果打开了要允许dock栏显示 5，logo放到红绿灯同一行，不同颜色badge统计放到概览block里面去"; "通知栏通知的内容点了之后是应该跳转到对应agent的，现在只是打开主界面"
- **Process**: `yaak snapshot` before/after (main-overview). `osascript reopen` on the installed app: type went UIElement → Foreground and the main window opened.
- **Result**: make test 202 pass; installed.
- **Notes**: Notification fix rests on the inference that a banner click sends a reopen, which SwiftUI answered by opening the main Window; not verified with a real click. Logo vs traffic lights not checked in the real window (screen capture denied); snapshot windows have a normal title bar. The popover's QuickFigures still shows the median reply.

## fix(reducer): end a sub-agent's calls when an unknown stop removes it

`351bb12` | 2026-10-30

- **Changes**: SubagentStop with an id not in `subagents` still removes the oldest, and now also ends that one's running calls (before, only calls under the event's id). Test `unknownSubagentStopEndsTheOnesCalls`.
- **Reason**: 自制银质方案 (claude-code:cc693b52) showed 可能卡住 "Bash 已运行 12 分钟" while waiting on two live sub-agents. The open call was Bash 11:05:40 by sub-agent a560d731, already gone from `subagents`; its call stayed `isRunning`, so StuckDetector's tool-duration check fired.
- **User feedback**: "这个地方显示卡住，但实际上对话正在等待subagent"
- **Process**: Read the stored session (read-only). Only path that removes a sub-agent without ending its calls is the fallback in `.subagentStop`; inferred, no event log to confirm which stop. Test fails before (b1, b2 running), passes after.
- **Result**: make test 202 pass; installed.
- **Notes**: The already-stored session keeps its open call until its turn ends (endTurn closes all calls). A live sub-agent's own foreground tool running >5 min still flags stuck, by design.

## fix(overview): show the mean response time instead of the median

`f2df4f9` | 2026-10-30

- **Changes**: ActivityReport gains `replyMean`/`pickupMean` (`pickupMedian` dropped, `replyMedian` kept for the popover). ResponseCard's figure, comparison and arc knob use the mean; P90 note unchanged. Info text and its 9 translations say average. Spec revised; CHANGELOG line; test `replyMeanCountsEveryReply`.
- **Reason**: 回复 read 0 秒: 42 of today's 64 replies fell wholly in away spans (01:38–09:31, 13:09–14:39, no input or focus rows), so net latency 0 and median 0. Mean today ≈ 12 s.
- **User feedback**: "所以我这个为啥现在显示0秒？" then "给平均吧。"
- **Process**: Recomputed from history.sqlite (read-only): median 0, P90 50 s, matching the card. Alternatives offered (drop wholly-away replies → median 6 s; also drop raw <1 s → 18 s); user chose the mean.
- **Result**: make test 201 pass; installed.
- **Notes**: Zero-latency replies still count. Many are likely not the user at the Mac (loop wakeups, agent-to-agent prompts, remote answers); sub-second raw waits (e.g. 0.04 s) also look automatic. The popover's Reply figure is still the median.

## fix(overview): cap last week's leverage only where this week beat it

`3d2956d` | 2026-10-30

- **Changes**: LeverageBars draws the cap only when the period before is lower than this one (`b < v`), always in the darkened hue; a tie, a down day, a day without a bar or a day to come shows the pale ghost alone. The `ramp.mid` cap off the bar is gone. CHANGELOG line reworded.
- **Reason**: The user wants the mark only where this week is ahead; on the ghost the height is already visible.
- **User feedback**: "对于上周同比高于当期的，不要显示bar。只在上周数据低于本周数据的时候才显示这个板"
- **Process**: `yaak snapshot` week view: caps on Wed, Thu, today (up); none on Tue (down) or Sat/Sun (to come); Mon has no week before.
- **Result**: make test 200 pass; installed.
- **Notes**: A tie draws no cap, so it looks the same as no comparison when the ghost is hidden behind an equal bar.

## fix(reducer): keep a session's tty when its agent exits

`d00fdbd` | 2026-10-30

- **Changes**: SessionReducer: an event whose terminal has no tty keeps the recorded one when it comes from the same agent pid (or names none). Test `endKeepsTheTtyOfTheSameProcess`.
- **Reason**: In-place Wave resume needs the agent's tty, but SessionEnd usually runs after the agent exited, so `ProcessUtil.tty(of:)` finds nothing and the event's terminal replaced the recorded one. Last 2 days: 23 of 33 ended Wave sessions had no tty.
- **User feedback**: "对于这个任务，我点击了仍然在新的terminal打开。" (artrix-reach card, session 0fc0ae34)
- **Process**: Installed app had the eb9e687 code (WaveRPC symbols). The session had no tty; its block (8d32114f) is no longer in its tab (`wsh blocks list`, Wave DB), so this click would have fallen back regardless. Ablation: the new test fails without the reducer change.
- **Result**: make test 200 pass.
- **Notes**: Sessions already ended without a tty still open a new block. Another process (different pid) never inherits the tty.

## feat(wave): resume a stopped agent in the block it ran in

`eb9e687` | 2026-10-30

- **Changes**: `YaaCore/WaveRPC.swift` (new): Wave RPC client on the socket named in the block JWT (`sock` claim): `authenticate` (route `$control`), `getrtinfo` → `shell:state`, `controllerinput` (base64 input); buffered line reader skips unrelated lines, one deadline (2 s) per connection. a reply that never comes after the request was written counts as typed (no second resume in a new block). `ProcessUtil.shellAtPrompt(tty:)`: sysctl KERN_PROC_TTY, a shell session leader whose pgid is the tty's foreground pgid. `WaveResume.typedLine`: Ctrl-E Ctrl-U + `cd <cwd> && <cmd>` + CR. `WaveAdapter.resume`: first tries `typeAtPrompt` on the session's own block (needs its recorded tty at the shell prompt, then the first runner whose token Wave accepts answers: `ready` → type, then `focusblock` after the tab press), else the old `createblock` path. Tests `WaveRPCTests` (fake Wave socket, shellAtPrompt). Spec resume line, CHANGELOG, Architecture.
- **Reason**: Reopening opened a new block next to the old one; the user wants to continue in the original terminal.
- **User feedback**: "现在在原来的 agent 进程已经停止的时候，重新恢复的方式是在对应的 Wave term 的里面打开一个新的 terminal 然后进行重新加载。但是我们是不是可以在原原来这个 agent 所在的原始的 terminal 里面直接 resume 而不需要开一个新的 terminal"
- **Process**: `wsh` v0.14.5 has no input command; Wave source (v0.14.5, `wshserver.ControllerInputCommand`, `wstore_rtinfo`, `osc-handlers.ts`) shows the RPCs. `shell:state` comes from shell integration OSC 16162 (A → ready, C → running-command); rtinfo is deleted when the controller stops or the block is deleted. `shell:inputempty` is unusable (`omitempty` drops false), hence Ctrl-E Ctrl-U. Live on Wave 0.14.5: own block (agent running) `running-command`; scratch block `ready` → typed over leftover text with the cursor mid-line (cleared) → `running-command` → `ready` → deleted → nil; `shellAtPrompt` agreed with `ps` on every tty (true only for `Ss+` shells) and tracked the scratch block (true/false/true). Adversarial review (subagent) found: flaky test (dict key order in the fake JWT; fixed with sortedKeys, computed once), double resume on a late `controllerinput` reply (fixed: `.noReply` counts as typed), Ctrl-U alone keeping text after the cursor (Ctrl-E added), stale `ready` in tabs Wave unloaded (frontend ignores OSC when not loaded; `MaxCacheSize` 10) letting a second resume type into an agent the first started (fixed by the tty check).
- **Result**: make test 199 pass (3 runs).
- **Notes**: Authenticate checks only the JWT signature, so a closed block's token still connects; `getrtinfo` then has no state and the new-block fallback runs. The block's tab must have been shown since its shell started (the frontend reports the state). Without shell integration (e.g. custom shells) or a recorded tty, always new block. vi-mode line editing: Ctrl-U clears only before the cursor. A probe holding one `WaveRPC` past its 2 s deadline sees nil state (not a Wave bug).

## fix(panel): run alerts after the click so the rail folds under them

`6f0c914` | 2026-10-30

- **Changes**: `NSAlert.runLater` (Windows.swift): brings the app forward and runs the alert on the next common-mode run-loop turn, handing the answer to a closure. Used by the reopen alert (`askReopen` → `reopenAlert`, which returns the alert), rename, `FeedbackPrompt.present`/`show`, and `TerminalJumper.explainAccessibility` (was a `DispatchQueue.main.async` block; now takes `then`).
- **Reason**: An alert run inside a SwiftUI action (card tap, context menu, button) holds back `onGeometryChange` actions in every window until it closes. The peek ended under the alert and the rail redrew folded, but `onSize` never reached `fit`, so the window stayed 300 wide around 28-wide content.
- **User feedback**: "抓到bug了：之前说的，窗体的宽度仍然是宽的，但是显示的内容已经是窄模式的内容。那目前发现会在有任何系统自带的 model 模态选择窗打开的时候触发这个问题"
- **Process**: Probe app (/tmp) with a copy of `FloatingPanel.swift` and a stub panel view, docked right, peeked, folded 0.5 s into a modal. Modal from a timer, a GCD block, a Task, `NSOpenPanel` or another process's dialog: the rail folds at once. Modal from a SwiftUI `onTapGesture` (posted click): body redraws folded at the fold, geometry action and `fit` only once the modal returns (window 300 wide for 2.5 s). Through `runLater`: slide done 150 ms after the fold, alert still up. `make build` ok; `make test` 197/198, the failure is the other session's uncommitted `WaveRPCTests.readsShellStateAndTypes` (JWT claim order).
- **Result**: Fixed in the probe; installed. Not yet checked in the real app with the user's trigger.
- **Notes**: bef18a9 (`fit` via `RunLoop.perform(.common)`) fixed a different stall: there the callback ran but the main queue did not drain. Its probe opened the modal from a timer, so this one did not show. `tellResumeFailed` (GCD block) and `askIfNeeded` (timer) are not inside a SwiftUI action and were left alone; SetupGuide's SwiftUI `.alert` is not a nested modal loop.

## fix(overview): mark last week's leverage with a cap on a same-width bar

`6e4edc2` | 2026-10-30

- **Changes**: LeverageBars: the period before is a `ramp.dim` bar of the bar's own width on the same centre (the wider ghost is gone); a cap at its height, 60% of the bar's width, 3 pt (2 pt in a month), round ends. Where this period's bar covers it (`b <= v`) the cap is `ramp.hue` under `black 0.55`; on the ghost alone (lower bar, no bar, days to come) it is `ramp.mid`. `design/history/leverage-v2/` (study + renders), README rows; CHANGELOG line reworded.
- **Reason**: The user picked B from leverage-v1 and asked for a narrower cap with round ends, darker and grayer than the bar, not white.
- **User feedback**: "选择 B 方案，然后这个 indicate 的 bar 窄一点，两端要有圆角。然后颜色变得灰一点，变成一种比当前这个 bar 的颜色更深的感觉，而不是用纯白色。"
- **Process**: v2 study compared 40% black, 55% black, 60% dark gray. A darkened cap vanished on the dark ghost in the dark appearance (Sat/Sun, down days), so the cap switches to the mid hue off the bar. Built and installed from a worktree at this commit: another session had uncommitted Wave edits (TerminalJumper, WaveResume, WaveRPC) that broke `make install` mid-build.
- **Result**: Build, test (195) pass; checked in `yaak snapshot` (day 1000 pt, month).
- **Notes**: `.black.opacity` over the hue stands in for `Color.mix`, which needs macOS 15 (target 14).

## docs(design): study same-width ways to show last week's leverage

`99e937a` | 2026-10-30

- **Changes**: `design/history/leverage-v1/`: `main.swift` (a standalone study compiled with `DesignSystem.swift`) and its dark and light renders; a row in `design/README.md`. No app change.
- **Reason**: The user rejected the wider ghost: last week and this week must be the same width, on the same centre.
- **User feedback**: "不希望杠杆部分的柱状图显示，上周和本周的宽度有区别。需要你研究在不变化宽度的前提下在各种情况下显示好本周和上周对比的方案。"
- **Process**: Four variants against the current one, over the cases: up, down, tie, below 1×, a big rise, no last week, no this week, days to come, 31 thin bars, lit and mid bars, light and dark. A notch: a gap in the bar at last week's level when the bar covers it. B cap: a primary-ink line at last week's level. C gain: the part up to last week faded. D hatch: last week diagonal stripes, also across the bar.
- **Result**: C makes a lit bar on a down or tied day look unlit; B adds a second ink and is noisy in a month; D is busy in a month. A keeps the bar's colour and reads in all cases. Awaiting the user's choice.
- **Notes**: In the month view the ghosts of days without data are as strong as the mid bars in every variant, a separate issue. Build: `swiftc -o /tmp/lev-study Sources/YaaKanban/DesignSystem.swift design/history/leverage-v1/main.swift && /tmp/lev-study <dir>`.

## fix(wave): press the tab bar Wave shows, not a stale cached one

`86052e8` | 2026-10-30

- **Changes**: TerminalJumper `WaveTabBar`: `bars(in:)` collects every `tabs-wrapper` in a window (was the first one found); `press` keeps the bars whose names equal the workspace's and prefers the one whose `active` tab is the workspace's `activetabid`. `WaveDB.place` also returns the active tab's index (`WaveTabBar.Place`). CHANGELOG Fixed line.
- **Reason**: Wave keeps a web view, each with its own tab bar, for every recently shown tab. Hidden ones stop updating, so after a tab is added they still list the old tabs. The first bar in the AX tree was such a stale view: its names never equalled the DB's, and the loose fallback (same count) failed too, so no tab was pressed.
- **User feedback**: "修bug：waveterm，我新增了一个tab之后，原有的窗体对应都失效了，不会跳转到正确tab"
- **Process**: Dumped the live AX tree (Wave 0.14.5): 5 tab bars in one window; the ones whose view showed Auxillary and LY had 10 tabs without the new XAgent, the others 11. DB `db_workspace` had 11 tabs. Dry-run of the new choice (no press): old code's first bar mismatched; new pick is the bar with OLo-Site (DB active) active, and index 5 resolves to XAgent.
- **Result**: Build and test (195) pass; installed.
- **Notes**: No unit test: the choice depends on live AX elements. A stale bar can still be pressed if the DB's active tab is not in any up-to-date bar; it is only chosen when its names equal the DB's, so the index still points at the right tab.

## fix(overview): ghost last week's leverage behind each bar

`5a7f0a8` | 2026-10-30

- **Changes**: DashboardView `cards`: a middle layout (min/ideal 830) keeps LeverageCard at 330 beside ResponseCard, with Agents and Projects sharing their row evenly; the full-width leverage stack starts below 830. LeverageBars: the previous period's bar is a ghost `min(pitch × 0.7, 36)` wide (0.8 in a month) on the same centre as the current bar, which is 0.64 of it; the value label sits above the taller of the two; the future stub is centred. Month view: a date beside "Today" is dropped, and labels are clamped inside the chart. CHANGELOG Changed line reworded.
- **Reason**: Between 830 and 980 the leverage card ran the full width, so seven bars were spread across ~900 pt next to a full-width response card. The last-week bar sat offset to the right, so the two bars of a day didn't line up.
- **User feedback**: "这两种宽度下，后者的杠杆部分的宽度太宽了，显示起来看起来非常不协调。另外，杠杆的上周数据用背景虚影显示，x轴方向不要错位。"
- **Process**: Checked through `yaak snapshot` (dashboard 1000 pt, now the middle layout; dashboard-wide 1320; week; month). The narrower card exposed "29" running into "今天" and "1日" clipped at the left edge in the month view; both fixed.
- **Result**: Build and test (195) pass; installed. The ghosts line up on each bar's centre in day, week and month.
- **Notes**: Below 830 (window ~894 pt with the sidebar) leverage still runs full width; the window's minimum is 760.

## feat(settings): let the overview's weeks start on Monday

`a0a31aa` | 2026-10-30

- **Changes**: Preferences: `firstWeekday` (UserDefaults `firstWeekday`, default 2 = Monday; a stored value outside `weekStarts` [2, 1, 7] falls back to Monday) and `calendar` (`Calendar.current` with that first weekday). SettingsPage: a 每周第一天 picker under 通用, after Language, labelled with `standaloneWeekdaySymbols`. DashboardView passes `model.settings.calendar` to `Periods`; LeverageCard passes it to `LeverageDays`. 2 strings in 9 tables. Spec bullet "First day of the week (2026-10-30)"; CHANGELOG Added line.
- **Reason**: Weeks followed the system calendar, which starts on Sunday here.
- **User feedback**: "1，是 2，设置可调，默认Monday是第一天 3，可以" (keep bars in week and month views; week start configurable, Monday by default; floating panel unchanged).
- **Process**: Staged only these hunks over HEAD (other sessions have uncommitted edits in AppModel, DashboardView and the strings); built and tested HEAD+mine in a separate worktree. `make l10n` run with `L10N_BUILD=.build/l10n-59`: the shared `.build/l10n` could not be removed while in use.
- **Result**: Build, test, `make l10n` (0 problems) pass; installed; the week render starts on Monday (10-26 to 11-01). The settings row itself was not rendered: `yaak snapshot` shows only the Agent and Alerts tabs.
- **Notes**: `axisTicks` and `RhythmCard` don't depend on the first weekday (they count days from the range start, or the last 7 days).

## fix(panel): compare the panel's leverage with today's usual 4 hours

`6b40f1f` | 2026-10-30

- **Changes**: DashboardView `RecentFigures.typicalLeverage(at:)`: one report over hourly `edges` from 4 h before the first whole hour to the current whole hour, `rollingLeverage(window: 4)`, mean of the non-nil points; it replaces `today.leverage` as the arrow's and the dashed line's baseline. Nil before 01:00. Both help texts reworded (9 tables). Test `rollingLeverageOverHourEdgesMatchesEachWindowsReport`. Spec 2026-10-30 clause; CHANGELOG Fixed line.
- **Reason**: The hero is a 4-hour window but was compared with the leverage of the whole day so far, a different window: a quiet morning made any later stretch look up.
- **User feedback**: "悬浮窗里面的杠杆的趋势的显示，应该是基于同样的4个小时窗口，在每一个小时下的一个平均表现来去做对比，而不是基于整天的累计窗口"
- **Process**: Read as: baseline = mean over today's whole hours h of leverage(h−4h, h). Windows reach before midnight for the early hours. The range moves only on the hour, so the report cache keeps it (10 min refresh for a past range).
- **Result**: Build, test (195), `make l10n` (406 keys, 0 problems) pass.
- **Notes**: Hours with under a minute present are skipped, not counted as 0. The current, unfinished hour is not in the mean.

## fix(board): keep a caller running while an agent it started still runs

`1ab46c6` | 2026-10-30

- **Changes**: AppModel: `workingParents` (parents of non-dismissed running sessions). `activeSessions` shows an idle parent in it as `.running` (after the existing needs-input fold); `display(_:)`, `reviewCount` and `pendingCount` (menu-bar icon) agree. Spec 2026-10-30 clause under the caller rule; CHANGELOG Fixed line.
- **Reason**: A Claude card showed 待验收 while the `codex exec` it started (linked by `CallerLink`) was still running under it, shown with a spinner; only a child's needs input was carried up to the caller.
- **User feedback**: "现在这个任务你明显可以看到还有一个sub agent在跑，但是又显示等待验收的状态，这是预期外的" (screenshot: Claude card 待验收 with a running "You are workin…" row, Bash rg).
- **Process**: The parent's turn had ended (Stop → idle + `unreadSince`) while the child kept running, e.g. a backgrounded or detached Bash call. Fixed on the display side; the parent's `unreadSince` is kept, so it turns 待验收 once the child stops.
- **Result**: Build and test (195) pass. Not reproduced live.
- **Notes**: Only `.idle` parents are promoted: an ended (exited) caller stays as it is. The terminal badge (`wantsUser` per session) and the Stop notification are unchanged, so a "done" notification can still arrive while the child runs.

## fix(panel): go to a session picked from the search, not only restore it

`1bfbe8a` | 2026-10-30

- **Changes**: Windows `PickRow.pick`: a session not on the panel is restored (`model.restore`) and then `model.jump`ed, as on the panel; before, it was only restored. Help and the first context-menu item reuse the card's wording (resume when the agent is gone); "Restore to floating panel" stays in the menu for sessions off the panel, restoring only. "Put back on the floating panel" dropped from 9 tables. Spec Search clause revised; CHANGELOG Fixed line.
- **Reason**: Picking a session from the search only put it back on the panel; the user expected what clicking its card does.
- **User feedback**: "现在悬浮窗历史记录里面点击对应的对话只会刷新它的活动情况（重新出现在悬浮窗里面）但不会执行正常点击卡片的效果（跳转到窗口）。"
- **Process**: The old behavior was the 2026-10-26 spec ("else puts it back"); revised on this request. `jump` on a gone session shows the reopen dialog after the restore, the same as a gone card.
- **Result**: Build, test (194), `make l10n` (406 keys with another session's uncommitted first-weekday strings, 0 problems) pass; installed. Not clicked through live.
- **Notes**: `restore` sets `reviewedAt`, so the restored card shows as reviewed, not 待验收; `jump` also marks it read and records a `.focus` row.

## feat(overview): replace away and waiting cards with response time; needs input in purple

`f4064f8` | 2026-10-30

- **Changes**: OverviewCards: `AwayCard`/`Absences`/`AwayStrip` and `WaitingCard`/`Waits`/`WaitDial` removed; `RepliesCard`/`ReplyArc` → `ResponseCard` with two `ResponseHalf`s (回复 = `replies`, 验收 = `pickups`; median vs previous, "90% within P90", count) over `ResponseArc` with a per-half log `Scale` (10 s–5 min; 30 s–2 h). The halves sit side by side and stack via `ViewThatFits` when narrow. DashboardView: chips 全部停工, 当前积压 and 验收时间 removed; layouts: wide `row { Leverage(330); Response }`, Running, `row { Agents(520); Projects }`, Rhythm; at 2 columns Leverage, Response and Running each full width. AppModel: unused `backlog` removed (`YaaCore.Backlog` and its test kept). Status color: `Ramp.wait` red → purple, `DisplayStatus.needsInput` tint = `Ramp.wait.hue`, symbol `questionmark.bubble.fill`, menu-bar dot `.systemPurple`, the two needs-input settings rows purple. MainWindow `SidebarCard`: glyph in the title row, agent/project row from the card's edge (as `SessionCard`), pin after the title. 25 obsolete strings dropped from 9 tables, 7 added. Spec: Design system line revised and status colors defined. Archived `design/history/overview-v11`.
- **Reason**: The away and waiting cards read as filler ("你不在时 100%" didn't say what waiting is); response speed measures the user's efficiency; red read as an error.
- **User feedback**: "概览页面的统计我感觉还是有点没话找话……除了杠杆，其他数据都有点奇怪、生硬……等你处理，似乎是一个优先级比较低的内容。反倒是回复速度是可以衡量工作效率的一个点……" / "左侧侧边栏ui有问题，agent icon+项目名称的部分需要和左上角状态图标一样左对齐。pinned的也要表明是pinned" / "有提问应该用紫色，要有配套图标". Chose 合并成「响应速度」 and removing 全部停工 and 当前积压.
- **Process**: `Activity.replyWait` records a reply from needsInput *and* from review (a prompt after a finished turn), so the half is named 回复, not 回答提问, and its info says so. A prompt on an unreviewed turn therefore counts in both halves. `yaak snapshot --help` wrote renders into the tracked `--help/` directory (committed by 8bd3683); I restored it and removed the new files. An uninvolved review was started but stalled without reporting; I checked myself that the removed code's helpers are all still used. Rebased in the working tree over 6515b07 (another session's leverage bars), which touched the same files; built and tested on top.
- **Result**: Build, test (194), `make l10n` (405 keys, 0 problems) pass; installed. Checked in the `dashboard`, `main-overview` and `main` renders (response halves, sidebar alignment and pins).
- **Notes**: Today's reply median is 0 s, probably asks answered right on return from away (the away time is taken out); not verified. The purple needs-input card wasn't seen live (nothing was asking during the renders). Splitting 回复 into answers only would need the lane recorded on `.reply` rows. `--help/` in the repo is left for the user to decide.

## feat(overview): show leverage as a bar per day against the period before

`6515b07` | 2026-10-30

- **Changes**: OverviewCards: `LeverageCurve` and `Wash` replaced by `LeverageDays` (per-day report of the week around the period, the month in the month view, plus the one before, day edges from `Periods.edges(.month, …)`; a day counts from 60 s present, same as the headline) and `LeverageBars` (bar per day, previous period's same day pale beside it, viewed day lit in the day view, future days a hollow stub, 1× hairline, values over bars in week layouts, weekday or every-7th-day labels). Card gains a key row (本周/前一周, 本月/前一月). Info text reworded in 9 tables; spec bullet "Leverage card (2026-10-30)"; CHANGELOG clause reworded.
- **Reason**: Cumulative leverage plateaus overnight: agents run on after the user leaves (01:38–03:18 on 10-30, d6df6ca7 last), then neither part grows until 09:31, so the curve held 9.7× for six hours and read as a level being held.
- **User feedback**: "为啥昨晚凌晨的时候杠杆一直在高位？" then "杠杆在日视图里面显示为柱状图，对比本周/上周的杠杆。累积杠杆值不应该显示为一个curve。"
- **Process**: Recomputed from `history.sqlite` (read-only) with `sweep`'s rules per minute: today cumulative 4.53 h ÷ 28 min = 9.7× from 03:18 to 09:31; panel 4 h rolling 10–24× at 04:00–05:20 (present time sliding out of the window), nil after 05:40. Week and month views switched to bars too, for one chart form per card. Staged only these hunks over HEAD (another session has uncommitted overview work in the same files) and built and tested that tree in a separate worktree.
- **Result**: Build, test (194), `make l10n` (0 problems) pass; installed; checked in the `dashboard` render.
- **Notes**: The floating panel's 4-hour leverage and its sparkline are unchanged. Weeks start on the calendar's first weekday (Sunday here), as the week view does.

## feat(overview): explain each card and figure behind an info icon

`068f454` | 2026-10-30

- **Changes**: DesignSystem: `InfoTip` (ⓘ in tertiary ink; after 250 ms of hover a popover with the title and meaning, 260 pt wide; hides on exit), `WidgetHead.info` (ⓘ beside the title), `StatChip.info` (ⓘ at the chip's trailing edge). OverviewCards: info text for the 8 cards. DashboardView: `Chip` gains `info`, text for the 10 figure chips (not the 会话明细 button). 18 strings translated into all 9 tables under `/* Overview info tips */`.
- **Reason**: The figures' meanings (what counts as away, what leverage divides, what utilization leaves out) weren't stated anywhere in the UI.
- **User feedback**: "每个卡片找个地方加info icon，hover显示指标意义"
- **Process**: Texts written from the definitions in `ActivityReport` (leverage = agentTime ÷ activeTime; utilization = running ÷ (running + needsInput/stuck), review excluded; bottleneck; pickups; replies minus away), `AppModel.awayAfter` = 120 s, `Backlog` (any non-running lane), `.focus` rows from `jump`. A popover rather than `.help`: it renders in its own window so the card's clip can't cut it, and shows sooner than the system tooltip.
- **Result**: Build, test (194), `make l10n` (423 keys, 0 problems) pass; installed. Icon placement checked in the `dashboard` and `dashboard-wide` renders; the hover popover itself can't be rendered by `yaak snapshot` and was not exercised.
- **Notes**: The top-bar totals (会话/轮次/Agent 总工时/你在场) have no ⓘ.

## refactor(overview): tighten the cards and fill their empty space

`c74e730` | 2026-10-30

- **Changes**: DesignSystem: `Space.widget` 16 (card padding), `Radius.widget` 20→16, `Widget` drops its unused `art` (content clipped to the card so charts bleed), `FigureSize` 34/46/15→28/38/14, tighter `FigureLine`, `StatChip` 46 pt high (title shrinks to 0.85 before truncating). OverviewCards: `LeverageCurve` (agent ÷ active time accumulated per slice from 5 min active, scaled to the 90th percentile and clamped, previous period dotted, 1× hairline over the fill); `AwayCard` → `Absences` + `AwayStrip` (away stretches, running/blocked parts clipped inside, blocked drawn last) with a key row and longest stretch; `Wave`/`Rise`/`Wash.run` removed; smaller dial, arc, rows and bubbles; tick labels skip within 44 pt of Now. DashboardView: `row {}` = top-aligned HStack + `fixedSize(vertical)`, new pairings for 3/2/1 columns, each layout with an `idealWidth` so a long name can't drop it to fewer columns. MainWindow: smaller sidebar cards. Snapshots `dashboard` 1000×1500 and `dashboard-wide` 1320×1200.
- **Reason**: The v9 cards in the app had large blank areas: fixed-height rows and art-only accents.
- **User feedback**: "新版ui挺不错的，问题就是信息密度有点低，很多组件有大量空白/无信息的地方，需要优化，更紧凑、精致、设计考究"
- **Process**: Iterated on `yaak snapshot` renders (day 2-col, 3-col wide, week, month, main). Tried growing a lone agent's sparkline to the row's height: early in the day it is mostly empty, so reverted to centring the row. An uninvolved review found the leverage scale flattened by an early spike (agents ran overnight), the fill hiding the 1× and previous lines, a lone point with no line, runs hiding waits in the strip, and the idealWidth risk; all fixed. Archived as `design/history/overview-v10`.
- **Result**: Build, test (194) pass; installed.
- **Notes**: Not changed: the month 等你处理 dial shows a large red blot around the 22nd–24th (also in the v9 render; many overlapping away waits; merging their glow into one layer did not remove it, cause not found). The leverage figure shows from 60 s active, the curve from 300 s.

## fix(panel): snap with the panel's own slide; sub-agent exit is not stuck

`83812fe` | 2026-10-29

- **Changes**: FloatingPanel.swift: slide setup moved from `fit` into `startSlide(to:)`; `snap()` uses it instead of `setFrame(animate: true)`; `updateDock` reads `slide?.to ?? panel.frame`; `place()` offsets the panel from the window's actual frame and logs when it differs from the request; `windowShouldZoom` returns false. StuckDetector: a running/stuck session with a `parentId` whose process is gone becomes idle, not stuck "Process exited". Test `subagentProcessExitIsNotStuck`.
- **Reason**: `setFrame(animate:)` runs a nested run loop (NSMoveHelper, seen in /tmp/snaprace/sample-1793282439.txt under `snapLater`), so a fold's frame writes can interleave with the snap animation: two writers on one window. The sub-agent row was a `codex exec` run by Claude that failed to connect and exited without a Stop hook.
- **User feedback**: "你让codex（gpt 6 astra/med…）来找找问题看。上次触发是在手动托到屏幕右边然后触发系统的窗体最大化动作之后出现的。" / "这个地方其实是subagent自然退出 不应该提示异常。"
- **Process**: Codex (auto/gpt-6-astra, medium, read-only) analyzed the code, panel log, watch log and samples; it pointed at the nested animate run loop and `place()` trusting the requested frame. First Codex run failed (no route to chatgpt.com); retried. Watcher's "wide for 1 s" captures were all normal hover-peeks.
- **Result**: Build, test (194) pass. Root cause not reproduced on demand; this removes the one demonstrated competing frame writer.
- **Notes**: No public API opts a window out of macOS desktop edge tiling; if the state recurs, check the `panel` log for "window went to … not …" (the system overriding a frame) or "refitting".

## chore(panel): log the panel's slides, peeks and docking

`de5e4db` | 2026-10-29

- **Changes**: FloatingPanel.swift logs (category `panel`) each slide (from → to), its end, frames more than 100 ms late, peek / peek ends, dock changes; a `.common` timer at 5× `slideDuration` calls `finishStaleSlide()` in case the display link stops.
- **Reason**: The wide-window-around-the-rail state recurs; f05488b only repairs it on the next resize or settled move.
- **User feedback**: "再找找看，就是我发消息的时候触发的，1min内的样子"
- **Process**: Disproved by /tmp probes: `RunLoop.main.perform` of a geometry change waiting for the next wake (runs within 1 ms); `setFrame(animate:)` overriding a later frame; display link dying when hidden. Sampled the app for 5 s during tool events: main thread idle, panel 28 wide throughout. Tool events (Pre/PostToolUse) alone do not change the panel frame (CGWindowList polled every 30 ms).
- **Result**: Build, test (193) pass. Diagnostic only.
- **Notes**: `log show --last 1h --predicate 'subsystem == "com.artrix.yaakanban" AND category == "panel"'`. A probe at /tmp/snaprace/watch polls the window frame and pointer and samples the app once if the window stays wide over 1 s.

## fix(panel): put the window right when it outgrows the folded rail

`f05488b` | 2026-10-29

- **Changes**: FloatingPanel.swift: `reconcile()` (outside a slide, the glass must fill the window and the window must be the size the content last reported; otherwise re-place and `fit`), run on `windowDidResize` and after each `snapLater`; `finishStaleSlide()` finishes a slide still in flight 4× past `slideDuration` (from `windowDidMove` / `snapLater`, re-entry guarded); both log to `Logger(subsystem: com.artrix.yaakanban, category: panel)`.
- **Reason**: User saw, after dragging to an edge, the folded rail's cards at the right of a full-width (300 pt) glass window.
- **User feedback**: "最近偶尔出现，窗口拉到边缘的时候，显示为超窄模式但窗体宽度仍然大。" (screenshot 19:58, 1m43s after an install launch)
- **Process**: Root cause not reproduced. Ruled out with throwaway AppKit probes in /tmp: `setFrame(animate:)` blocks and a later direct `setFrame` wins (snap animation does not override the fold); an NSView display link pauses while ordered out or never shown and resumes on show (a hidden panel only delays a slide). Code paths for drag/snap/peek/dock traced without finding a width that `fit` misses. By then the live window was 28×991 again (CGWindowList), same process.
- **Result**: `make build`, `make test` (193) pass. Self-healing, not a proven root-cause fix.
- **Notes**: If it recurs: `log show --last 1h --predicate 'subsystem == "com.artrix.yaakanban" AND category == "panel"'`. "slide stalled" means the display link stopped; "off window" means the glass and window disagreed; "refitting" means something other than `fit` resized the window (or `fit` never ran for the last size).

## fix(claude): end sessions moved to /bg jobs and drop their stray terminal

`3f51705` | 2026-10-29

- **Changes**: ClaudeSessionScanner: a session file with `parkedJobId` yields `.parked(jobId:)` instead of its stale "busy" snapshot. Reducer: `.parked` ends the session once per job (`parkedIn`), ending tools/subagents/attention. AppModel.isLive: an ended parked session leaves the boards once a session whose id starts with the job id exists. yaak hook: `CLAUDE_CODE_SESSION_KIND=bg` sends an empty TerminalContext. Test `parkedSessionEndsOnce`.
- **Reason**: `/bg` moves the conversation into a daemon job (new session id, `kind: "bg"`), leaving the original with no Stop/SessionEnd, so silence detection called it stuck next to the job's card of the same title. The job inherits WAVETERM_*/TERM_PROGRAM of the pane that started the daemon (here a `claude attach 7c953bcf` pane), so its card jumped to an unrelated session.
- **User feedback**: "看到有两个同名，且一个显示为卡住。实际上是正常的。" / "另外一个bug：图上这个，点开实际上对应的是 7c953bcf-…"
- **Process**: Old transcript ends with `{"type":"continued-in","continuedInSessionId":…}`; `~/.claude/sessions/<pid>.json` stays `"status":"busy"` with `"parkedJobId":"e708264f"`; job session file has `"kind":"bg","jobId":"e708264f"`; job process tree: `claude daemon run` ← spawned by pid 16835 `claude attach 7c953bcf` (ttys021, Wave block 46524dca).
- **Result**: `make test` (193) passes; installed.
- **Notes**: Job id = session id prefix in the one sample seen; if that ever differs the parked card just lingers as ended. A bg job card now has no terminal: clicking copies context. The stored job session keeps its wrong terminal until its next hook event replaces it. Reopening a parked session in the foreground is not modelled; its next hook revives it, and repeated parked snapshots for the same job are ignored.

## feat(panel): reset the floating panel to the right edge of the main screen

`650a860` | 2026-10-29

- **Changes**: FloatingPanel.swift: `home(size:)` = against the right edge of `NSScreen.screens.first`'s visible frame (less `margin`), vertically centered; used for a first launch (no saved frame) instead of top right on `NSScreen.main`; `resetPosition()` moves there keeping the current size, updates room/dock, saves the frame, shows the panel if hidden. Menu row "Reset floating panel position" (9 languages). Spec line on the panel's home position.
- **Reason**: Lost or awkwardly placed panel had no way back; new installs should start at the same place.
- **User feedback**: "新增一个功能，重置悬浮窗位置（菜单栏选项里面要有），重置到初始化的位置。初始化的位置应该是在电脑主屏右侧中央悬浮。这个对于刚安装软件之后的初始化位置是一致的要求。"
- **Result**: `make build`, `make test` (192), `make l10n` (405 keys, 0 problems) pass. Not checked visually.
- **Notes**: Home is within `snapDistance` of the right edge, so it docks right: with `sidebarExpanded` off (the default) it folds into the rail, as the old top-right default also did. Reset keeps width, list height and fold. Ignored while a fold/unfold slide is in flight. After the frame is set, cards laying out grow it about the middle (`fit`, not pinned top or bottom).

## fix(panel): keep the floating panel no taller than its list

`833f16a` | 2026-10-29

- **Changes**: Windows.swift `FloatingPanelView.shownList` = `min(listHeight, panelListHeight ?? maxList, fits)`; the height grip clamps the hand-set height to `max(minList, min(maxList, listHeight))` while dragging.
- **Reason**: A hand-set list height (`settings.panelListHeight`) was used as is, so a short list (few sessions, a short search result) left empty space under the cards.
- **User feedback**: "不应该允许悬浮窗高度大于内容高度。"
- **Result**: The hand-set height is now a ceiling; the list still scrolls when it is longer. `make build` and `make test` (192 tests) pass. Not checked visually.
- **Notes**: The behavior predates the design-system branch (same `shownList` on main). Lists shorter than `minList` (120) are shown at their own height; releasing the grip at the minimum still clears the hand-set height. The accessibility grant lost after 9938dc5's install came from the expired 7XZ34D8PVC certificate the TCC entry's csreq names; the build is now signed by 4D5TXM7349, so the entry must be removed and granted again (`tccutil reset Accessibility com.artrix.yaakanban`).

## fix(ui): address the design-system migration review

`9938dc5` | 2026-10-28

- **Changes**: MainWindow: History rows use `model.display(s)` (ended once off the boards); ↑/↓ from outside the list (Settings, hidden by search) enter at the near end instead of jumping from index 0; sidebar cards/rows are combined accessibility elements with button + selected traits and a default action; nav rows, `PageTabs`, `Segmented` expose `.isSelected`. DesignSystem: `SettingRow` passes its title down as `\.settingTitle`; `Switch`, `Stepped`, steppers and the language picker carry real labels (hidden). Settings tab moved from `MainWindow` state to `AppModel.settingsTab`; the menu's "hooks need approval" row opens Agent integrations. Overview: Projects card's empty note is "No agents ran." (it sizes by agent time); reply beads sampled evenly over all replies instead of the 200 slowest. l10n: "Busiest %@" retranslated in de/es/fr/ko/pt-BR/ru (value is a 3-hour stretch, not a day), de "You here" → "Anwesend", unused key dropped.
- **Reason**: Adversarial review of dfc5011..20ea53f by an uninvolved agent.
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"
- **Process**: `@Entry` failed (no SwiftUIMacros plugin with Command Line Tools) → plain `EnvironmentKey`. `accessibilityAction(perform:)` doesn't exist → `.accessibilityAction(.default, _:)`.
- **Result**: `make build`, `make l10n` (404 keys, 0 problems ×9), `make test` (192 passed).
- **Notes**: Not fixed, by decision or pending the user: opening Settings replaces the main window's selection (inherent to the merged page); hour ticks are 24-h "h:00" and `%.1f×` uses a point in every locale (pre-existing pattern); ~54 `.system(size:)` and raw `.primary.opacity` wells left in SessionViews/DetailView/QuickFigures/SessionLanes, to move with a visual check; in-progress 7-day report recomputed per 30 s tick (unprofiled); metrics dropped from the old overview (P90s, throughput, hardest worker, longest run, oldest backlog age, hover readout) await the user's call.

## feat(overview): rebuild the overview as the v9 widget wall

`20ea53f` | 2026-10-28

- **Changes**: DesignSystem.swift: `Measure`/old `Widget` → `// MARK: Overview` (`Ramp` work/run/wait/reply, `Ink`, `Fill.widget`, `WidgetSurface`, `Widget(content:art:)`, `WidgetHead`, `FigureSize` 34/46/15, `figure()` with half-size units, `FigureLine`, `ChartKey`, `StatChip`/`.statChip()`). New OverviewCards.swift: `OverviewData` (report, previous same-point report, `vs`, `comparesWaits`), `change()`, cards Leverage (Wave), Away (Rise), RunningCard (RunCurve with previous period dotted and presence strip), WaitingCard (WaitDial, 5 longest waits, away/here split), Replies (log arc 10 s–5 min, q1–q3 band), Agents (sparks), Projects (packed bubbles), Rhythm (7 days from one cached report, WeekGrid). DashboardView.swift: top bar with totals strip + controls, count chips, cards in a 3/2/1-column `ViewThatFits`, attention chips with a lanes toggle, `SessionLanes` on `WidgetSurface`; summary sentence, Tiles, Headline, Highlights, AgentMix, ActivityChart, ProjectBreakdown removed. l10n: 57 unused keys dropped, 32 added ×9.
- **Reason**: UI migration step 6; brings the overview to the approved v9 specimen (`design/specimen/overview.swift`).
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"; v9 feedback: white cards in light mode, smaller big figures, small chips up top, use the top bar; earlier "开头这个一句话总结有点丑陋".
- **Process**: `Rise` points closure hit "unable to type-check in reasonable time"; typed `(i: Int) -> CGPoint` and split `phase`. Curves skip the running slice so lines do not dip at now.
- **Result**: `make build`, `make l10n` (405 keys, 0 problems ×9), `make test` (192 passed). Not yet seen in the running app.
- **Notes**: Layout breakpoints 980/640 pt of content width (window min 760 − 280 sidebar). Waits count as away when more than half overlaps away time. `Radius.widget` stays 20 (specimen 22).

## refactor(ui): restyle the menu and panel parts

`282001b` | 2026-10-28

- **Changes**: Windows.swift: menu `Divider`s → 6-pt gaps; `MenuRow` hover is `Fill.selected` with neutral text (was accent fill, white text), height 26, `Radius.small`; `MenuHeader` hover `Fill.selected`, `Pressable`; `UpdateNotice` → compact `Banner` with a ghost blue action; `EmptyBoard` button `.action(.primary, size: .small)`; `PickRow` hover `Fill.selected`; `SearchField` `Fill.control`; type via `.ui`. DashboardView `RecentFigures`/`TodayFigures`: rounded face → `.figure`, plate stroke and gradient → flat `Fill.control`.
- **Reason**: UI migration step 5; "尽量去线、留白", neutral selection, SF Pro figures.
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"
- **Result**: `make build`, `make l10n` ok. Card context-menu dividers stay (native menus).

## feat(ui): settings page and card sidebar in the main window

`eaa26b3` | 2026-10-28

- **Changes**: New `MainWindow.swift`: hidden title bar, drawn 280-pt sidebar (BoardHeader counts, search + agent filter menu, Overview nav, Active cards via `.card(status)` + neutral `Fill.selected` overlay, History lazy single-line rows, Settings nav with a badge for agents awaiting approval + a ready update), ↑/↓ via `.focusable().onKeyPress`, same context menu and `matches()`; content on `Fill.canvas`. New `SettingsPage.swift`: `SettingsView(tab:)` as a page (`PageHeader`, `PageTabs` in a horizontal scroll, `GroupSection`s of `SettingRow`s, value pill + stepper, switches), `AboutHeader`, `AuthorizationSteps` (`Segmented`, no built-in indent), `StatusBadge` → `Badge` (needs approval orange). Windows.swift: old `MainWindow`, `SettingsView`, `SettingLabel` removed; `WindowOpener` `.settings` selects `AppModel.settingsPage` and opens main. App: `Settings` scene removed, ⌘, via `CommandGroup(replacing: .appSettings)`, `WindowOpener` now below `.environment`; snapshots `main-overview`, `settings`, `settings-alerts` via `MainWindow(page:tab:)`. `AutomationAccessRows` restyled. 3 new strings ×9 (stuck/approval details, Compatibility).
- **Reason**: UI migration step 4; agreed: settings merged into the main window, only 设置 in the sidebar foot, tabs inside the page, custom card sidebar.
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"; earlier "并入主界面", "自绘卡片侧栏", "设置在外面只能看到设置，点进去才看得到更多选项。"
- **Result**: `make build`, `make l10n` (430 keys, 0 problems), `make test` (192 passed). Not yet seen running: the live app serves this session's hooks, so no install/screenshot yet.
- **Notes**: `MainWindow(page:)` renders a page without touching `model.selection`. The settings tab lives in `MainWindow` state (resets per window). `.ignoresSafeArea(.container, edges: .top)` puts the sidebar header 34 pt down, under the traffic lights.

## refactor(setup): build the setup guide from design-system parts

`32c6aef` | 2026-10-28

- **Changes**: SetupGuide.swift: title `.ui(.display,.bold)`, connect button on `Plate`, `Banner`, agent rows with `LogoTile` and `Badge` and no dividers, Install/Update `.action(.secondary, tint: accent)`, finish step as `GroupCard` of `SettingRow`s with `.action(.primary)` and `switchStyle()` toggles, footer `.action(.primary/.secondary, size: .large)` and ghost Back/Skip. Private `GuideBadge`, `PillButton`, `row`, `card`, `banner` removed. DesignSystem: `Toggle.switchStyle()`.
- **Reason**: UI migration step 3.
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"
- **Result**: `make build` ok; same strings, same behavior (alert, default actions, rechecks).

## refactor(ui): draw cards, badges and buttons from the design system

`ebace2d` | 2026-10-28

- **Changes**: Theme.swift: `StatusPill` wraps `Badge` (compact by default), `CountChip` uses `.figure`/`.soft()`, `.card` becomes `CardSurface` (loud → `tinted` deep-top wash, else `surface` with `Fill.card`/`cardHover`; no stroke), `Flash`/`Stale` lose their strokes (fills 0.34 / 0.2 to compensate), `PillButtonStyle` removed for `.action`, `AgentLogo(ink:)` defaults to `.secondary`, new `LogoTile`. SessionViews: permission buttons `.action`, wells `Fill.control`, title `.ui(.body,.semibold)`. DetailView: page margins, `Fill.canvas`, group-radius sections, `.action` buttons.
- **Reason**: UI migration step 2 (shared primitives every surface uses).
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"; earlier "尽量去线、留白".
- **Result**: `make build` ok.
- **Notes**: logos were white everywhere; on light cards they would vanish, hence secondary ink (spec revised in the previous commit).

## refactor(ui): move the design system into the app

`dfc5011` | 2026-10-28

- **Changes**: `design/specimen/DesignSystem.swift` → `Sources/YaaKanban/DesignSystem.swift` (git mv); Theme.swift's `IconButton` and SetupGuide.swift's private `Pressable` removed (the design-system ones replace them); `design/specimen/build.sh` compiles the app's copy. Spec §5: design-system line (2026-10-28) and logo revision. design/README v9 feedback, devlog 7a99439 hash, Architecture.
- **Reason**: v9 approved; first step of the full UI migration.
- **User feedback**: "先按照当前设计系统来完整迁移整个ui。"
- **Process**: `make build` failed once on the duplicate `Pressable` (SetupGuide), fixed by deleting the private copy; specimen still renders.
- **Result**: builds; no visible change yet beyond `IconButton`'s hover fill (`Fill.controlHover`, primary 0.13 vs 0.12).
- **Notes**: the spec line records all the agreed design decisions at once; later commits implement them.

## fix(stuck): ignore a tool the agent has moved on from

`7a99439` | 2026-10-28

- **Changes**: `StuckDetector.leftBehind`: a running, non-waiting tool counts as left behind when the same agent (same `subagentId`) started another call after it; such tools are dropped from both the long-tool rule and the "no running tools" condition of the silence rule. Tests `toolLeftBehindIsNotStuck`, `subagentToolDoesNotLeaveMainToolBehind`. Spec stuck line revised; CHANGELOG Fixed.
- **Reason**: a Codex card showed 可能卡住 "Bash 已运行 21 分钟" while the session was clearly working.
- **User feedback**: "看起来是正常在跑的。。为啥显示卡住了。" → "需要改。"
- **Process**: session `codex:01a17e46…`: `exec_command(identify.py auto 2400, yield_time_ms 1000)` at 13:44:10 returned after 1 s with an exec session; the process exited 13:44:29 (rollout `item_completed`, exit 0), but Codex fires PostToolUse only when the agent polls that session with `write_stdin` (earlier identify runs' endedAt match their write_stdin times exactly). The agent read the log with `tail` instead, so the call stayed open until Stop's `endRunningTools` (14:07:00, 1370 s); activity shows running↔stuck flapping every few seconds. A start-gap threshold to tell parallel calls apart was rejected: history has parallel starts 1–2.5 s apart in Claude Code (WebFetch) and Codex. Baseline: new test failed with 3 issues on the old detector; after: 192/192, `make build` ok.
- **Result**: such calls no longer trip the long-tool rule; a parallel call that really hangs is still caught by the 5 min silence rule (reason "No new events" instead of "X has been running").
- **Notes**: waiting tools (Monitor, sleep, …) are never left behind, so they keep holding off silence. The tool still shows as running on the card until it ends or the turn ends.

## docs(design): overview v9 with light cards, a totals bar and chips

`ffb2f0f` | 2026-10-28

- **Changes**: `design/specimen/overview.swift` v9: `Surface` (white + soft shadow light, white 0.165 dark) replaces the always-black slab; `Tint` hues adapt (deeper in light); `ink1-3` follow `.primary`; figures semibold in primary ink at 34 (accents 46) with the unit in the hue; `TopBar` (title + date, 会话/轮次/Agent 工时/你在场, range controls); `Chips` rows (5 counts under the bar, 4 + 会话明细 at the foot); 杠杆 / 你不在时 keep a colour fill at the card's foot (`Wash`, deep crest → light foot in both appearances) instead of the giant cropped figure; knob = hue disc with white core; glow 0.3 light / 0.7 dark; 谁在干 leads with 64% (hours moved to the top bar). Render 1300×1300. Archived as `design/history/overview-v9`.
- **Reason**: v8 feedback.
- **User feedback**: "1，只有黑色卡片，浅色模式不协调 2，大字的部分文字太大了。需要更规整的文字展示。3，小圆角卡片可以放一些到上面来。4，顶栏需要用好，顶上可以放一些关键信息。"
- **Process**: rendered light/dark, checked full peeks and a dark crop of the accent and running cards; fixed the dark 3.2h circle label (white on light green → card fill) and lifted the leverage wave.
- **Result**: approved ("先按照当前设计系统来完整迁移整个ui。"), migrated into the app from the next commit on.
- **Notes**: specimen only; nothing in the app changed.

## docs(design): archive design specimens and overview v1-v8

`a67c9a2` | 2026-10-28

- **Changes**: new `design/`: `specimen/` (the proposed `DesignSystem.swift`, moved out of `Sources/YaaKanban/` where its `IconButton` clashed with Theme.swift and broke `make build`; `main.swift` and `overview.swift` with repo-relative Resources and an out-dir argument; `build.sh`), `directions/` (boards A–D + sources), `history/` (before, ds-1..3, overview-v1..v8 with sources), `README.md` (version → feedback table). `design/references/` (Pinterest pins, pasted widgets) git-ignored. Architecture.md entry. Local tag `design-v8`.
- **Reason**: everything lived in /tmp/yaak-ds; the user asked to save all versions and mark v8 as a milestone.
- **User feedback**: "本版本记录一下做一个里程碑。另外之前的所有版本都需要保存避免tmp被清空。"
- **Process**: overview v3–v7 sources from the `.bak` copies; v1/v2 rebuilt by replaying the session's Write/Edit calls plus its python edits (v2 rerender matches its saved preview layout). Images of v2–v7 and ds-1/2 decoded from the previews read during the session (downscaled); ds-3, boards and v8 are the full renders. `build.sh` reproduces v8 byte for byte.
- **Result**: all versions in the repo; `make build` passes again.
- **Notes**: v1 has no saved image; `rerender-*.png` uses today's DesignSystem (later fonts). History images are the previews the user reviewed, not full-res.

## feat(review): mark a turn reviewed when its terminal pane is in front

`004ed24` | 2026-10-27

- **Changes**: Hook records more pane ids in `TerminalContext` (`itermSession` from ITERM_SESSION_ID's UUID, agent `tty` via `ProcessUtil.tty(of:)`, `weztermPane`, `tmuxPane` + `tmuxSocket` from TMUX), each only when TERM_PROGRAM names that terminal. `YaaCore/TerminalFocus` (what is in front + `shows(_:)` matching + parsers for Wave layout, `wezterm cli list-clients`, `tmux list-clients`). `YaaKanban/FocusWatcher`: probes the frontmost terminal off the main thread: Wave DB (window→workspace.activetabid→tab.layoutstate→focusednodeid→leaforder blockid; only with one window row), iTerm2/Terminal AppleScript (only if `AEDeterminePermissionToAutomateTarget` already allows; `AutomationAccessRows` in Settings has Allow…), WezTerm bundled CLI, tmux clients with each client's own env read via `KERN_PROCARGS2`. `AppModel.checkFocus` on app activation + 1 s timer: present (not away, screen not locked, input < 2 min), `display == .review`, pane shown → `markRead`. tty-only panes require the agent alive and still on that tty. Pref `autoReviewOnFocus` (default on, beta toggle in Session reminders). `WaveDB.query` made internal. NSAppleEventsUsageDescription updated ×10; 3 strings ×9.
- **Reason**: a turn the user already read in its terminal kept showing 待验收 until its card was clicked.
- **User feedback**: "如果用户主动查看了某个terminal/对话，则自动标记已经验收。调研各个harness/terminal怎么实现。" → "1,打开就算 2，按照上面你推荐、认为效果比较好、主流的terminal做。3，默认开，作为实验功能。"
- **Process**: research agent on each host's API (iTerm2/Terminal AppleScript, WezTerm list-clients, kitty/zellij/ghostty skipped; no agent harness has a focus hook). Wave DB join run live: `focusednodeid` followed the focused block within seconds. `environment(of:)` probe: claude process returned 52 vars incl. WAVETERM_BLOCKID, tty `/dev/ttys002`; unreadable pids return nil (fixed a crash when the second sysctl returned ≤4 bytes). Adversarial review found: inherited ids under another TERM_PROGRAM, tty reuse after a crashed agent, background Wave windows, lock screen within 2 min, iTerm `tab` resolving to its class (now `"\t"`), tmux in non-probed terminals never matching (list trimmed to 4), null WezTerm focused pane; all fixed. `make test` 190 pass, `make l10n` 0 problems.
- **Result**: built and unit-tested; not exercised in the running app on any terminal. iTerm2 and WezTerm are not installed here (paths untested live).
- **Notes**: sessions started before this build lack the new ids until their next hook through the new `yaak`. tmux pane match needs the client process env readable (same user). Several Wave windows → no auto review at all. Auto review equals 标记为已验收 (no `acknowledged`/jump row).

## fix(jump): refresh transcript usage and switch to the Tabby tab

`07527f4` | 2026-10-27

- **Changes**: `URL.currentModificationDate` (YaaCore/Usage.swift) drops the URL's cached resource values before reading the mtime; used by `UsageTracker.refresh`, `ClaudeSessionScanner.peek` and the Codex index reload. Tabby: `TerminalContext.isTabby` (TERM_PROGRAM=Tabby), `titleSequence` (OSC 0), `ProcessUtil.tty(of:)` (sysctl `e_tdev` → devname); `TabbyAdapter` writes a `yaak-<uuid8>` title to the agent's tty, finds it among `.tabs` children via AX, presses that tab-header and raises its window, then restores the tab's previous name (or the session title if the marker never showed). Gated by the existing `waveTabSwitching` setting + Accessibility; section header "Wave Terminal · Tabby"; `Tabby` → `org.tabby` in `termProgramIds`.
- **Reason**: cards showed 0 for every token count while the agent ran; only Wave switched tabs.
- **User feedback**: "这里没数据但任务正常运行。另外，需要对tabby进行支持，支持自动切换" / "目前只有wave支持切换tab。tabby也要支持。"
- **Process**: app DB showed live Claude sessions with correct transcriptPath and all-zero usage; the same transcript tallied correctly from scratch and in random growing chunks, so the parser was fine. A probe showed `resourceValues` on a kept URL returns the first mtime forever (fresh URL / `removeAllCachedResourceValues` sees the new one). New test fails without the flush, passes with it. Tabby 1.0.238: no tab id env or select-tab CLI; tab names are shell/agent titles (duplicates). Marker on ttys025 appeared in the AX tab bar after ~0.2 s; AXPress selected it (`current-tab-indicator` moved). `make test` 186 pass on the staged tree in a separate worktree.
- **Result**: tokens update live (after reinstalling the app); Tabby jumps select the agent's tab. Not verified: a real card click in the rebuilt app.
- **Notes**: Tabby shows `customTitle` over the terminal title, so renamed tabs, unfocused split panes and tmux never show the marker → app only activated. Another session was editing Models.swift / yaak main.swift / TerminalJumper.swift (terminal focus tracking) at the same time; only this change's hunks were committed.

## fix(onboarding): tidy agent states, ask before leaving unapproved

`c546e60` | 2026-10-27

- **Changes**: Guide agent rows: one capsule style (`GuideBadge`, icon + text) for 已连接 (green), 等待首次使用 (gray clock; was the green 已安装 badge), 待授权 (orange); per-row "ticked next time" subtitles and the "All installed" banner replaced by one footnote under the list while any row waits; success messages after Install / Connect All dropped (failures still shown); Codex `postInstallNote` removed (its trust state is already the status + steps). Rows needing approval sort first. Continue on the agents step with any `needsAuthorization` opens an alert naming them (暂不 / 仍然继续); Skip Setup does not. Accessibility pre-prompt: shorter text, and shown on the next main-queue turn instead of inside the card's tap (then the jump runs), at most once a launch. Panel opacity setting removed: the panel is always fully opaque (`panelOpacity` pref, slider, `applyOpacity`, and the now-unused `SettingsView.panel` gone). 8 strings added, 7 removed ×9 languages.
- **Reason**: the guide mixed a plain green label, a green capsule meaning "not yet" and a yellow capsule, with the same explanation repeated per row and again below; the pre-prompt alert was a paragraph.
- **User feedback**: "已完成/已安装/待验证状态看起来非常不协调" → "都用胶囊" / "点击下一步需要提醒xx仍需授权，除非用户明确跳过" / alert "文字太多了，看不明白。同时右侧侧边栏内容已经是超窄版本但窗口宽度还是宽的" / "不再允许调整透明度，一律100%不透明度。选项去掉。"
- **Process**: `make build`, `make l10n` 0 problems, `make test` 183 pass. Snapshot (temp HOME, zh-Hans; codex needsAuthorization, claude installed, cursor not installed): Codex first with 待授权, Claude 等待首次使用, Cursor 安装, footnote once. A probe app showed a common-mode display link keeps firing under `NSAlert.runModal` (57 vs 47 ticks/s), so the slide itself is not stopped by the modal.
- **Result**: done for the guide, alert text and opacity. The wide-window-with-slim-rail state was not reproduced (live panel frame read 28×907 via CGWindowList); moving the alert out of the tap is a likely but unverified fix.
- **Notes**: stale `panelOpacity` stays in users' defaults, unread. Accessibility was reset by `tccutil` during onboarding testing and is not in the backup, so the user has to allow it again.

## fix(onboarding): keep the guide reachable and ask for access in place

`ea13764` | 2026-10-27

- **Changes**: SetupGuide sets `.regular` activation policy while live and open (back to `.accessory` on disappear); `applicationShouldHandleReopen` reopens the guide when in the Dock. The 2 s poll is replaced by `View.onComeBack` (app didBecomeActive / window didBecomeKey), used by the guide and Settings; Settings' Recheck button and all "click “Recheck”" wording are gone ("then come back here"). `ApprovalPlace` + `pendingSteps(home:in:)` / `approvesInEitherPlace`: Codex defaults to the desktop app ("Settings → Hooks"), `AuthorizationSteps` (now takes the integration) shows an app/terminal switch; `yaak status/install` print the terminal steps. Guide's Accessibility row is an Allow… button that prompts at once (no apply-on-Done toggle). `TerminalJumper.accessibility()` shows an explanatory alert (Continue / Not Now, `accessibilityDeclined` pref) before `AXIsProcessTrustedWithOptions` for Wave tab switching and editor window raising; `WaveAdapter` no longer prompts itself. 6 new/changed strings ×9 languages, 13 obsolete removed.
- **Reason**: onboarding testing after a reset to defaults.
- **User feedback**: "onboarding窗口无法切换回去，也不出现在dock栏，失去focus后无法再次看到它" / "codex应该显示桌面端操作方式（默认桌面，可切换cli）" / "应该自动检查钩子是否授权完成，至少在回到窗口的时候可以检查（不要持续轮询）" / "点击agent item跳转的时候，弹出了…权限提醒。…首先要在onboard要求授权，其次如果没有授权也要先告诉用户接下来将请求授权"
- **Process**: Codex desktop app is `/Applications/ChatGPT.app` (`com.openai.codex`, 26.1016); its bundle (read-only string search) has a Settings section `hooks-settings` titled "Hooks" with per-hook Trust, and a composer "Review hooks → Allow all". `make build`, `make l10n` 0 problems, `make test` 183 pass (codexTrustStates extended for app/terminal steps). Snapshots from a second instance with temporary HOME/YAAK_HOME (zh-Hans): Codex row shows "Codex App | 终端" with the app steps; rail renders 28 pt.
- **Result**: done. Dock presence, reopen and the pre-prompt alert were not exercised live (only built); the user is to run onboarding.
- **Notes**: the system prompt the user saw came from `WaveAdapter.jump` calling `AXIsProcessTrustedWithOptions(prompt: true)` on a card click (Accessibility had been reset with `tccutil`). The 60 s `checkIntegrations` timer in AppModel stays for card warnings while the app is in the background. No deep link to Codex's Hooks page was found (`codex://settings` routes only mcp-app/plugins), so the step is text.

## fix(panel): hide sub-agents whose parent is not on the board

`eb02be6` | 2026-10-27

- **Changes**: `AppModel.activeSessions` drops a session with `parentId` set unless its parent is on the board or it needs input (was: only when the parent was on the board). Spec and CHANGELOG updated.
- **Reason**: pi-subagents async-workflow scouts (`…/<parent>/<run>/run-0/session.jsonl`, header `parentSession`) were linked to their parent but showed as top-level cards because the parent pi session (pid 85048, started 10:28:20, one minute before the app was reinstalled at 10:29:22) never reached YaaKanban, so it was not on the board to fold into.
- **User feedback**: "这种scout是明显的async workflow，看看怎么处理避免直接显示。应该被判定为subagent。"
- **Process**: read history.sqlite (read-only): both scouts had `parentId` = the parent transcript key; no row or activity for that key. `make build`, `make test` 183 pass.
- **Result**: orphaned sub-agents stay off the board; one waiting on the user still gets a card and alert.
- **Notes**: why that pi process never reported is unverified (its extension file is identical to the current one); restarting that pi session brings the parent card back, and the scouts fold into it. Hidden orphans also skip the peek/usage refresh, which is keyed to `activeSessions`.

## feat(panel): make the slim rail the only folded rail

`9f07ebf` | 2026-10-27

- **Changes**: removed the 120 pt folded rail and the `slimRail` preference/Settings toggle; `Rail.width/inset` are the old slim values; `railSlim` environment, `RailHeader`'s unfold button, the wide `NarrowSessionCard` body (and `FitStack`, `NarrowSubagents`, `UsageBadge.toolCalls`, used only there), `RecentFigures`' wide folded variant and the `rail-slim` snapshot are gone. Telemetry drops the `slim_rail` setting (docs/telemetry.md). Spec and Architecture updated; 3 unused strings removed from all tables.
- **Reason**: user decision.
- **User feedback**: "超窄模式不再是实验性功能，直接成为默认。原来的宽侧边栏模式去掉"
- **Process**: `make build`, `make l10n` (0 problems), `make test` 183 pass.
- **Result**: done.
- **Notes**: card measuring width kept as before (`panelWidth - 16 - (Rail.width - 2·inset)` extra), so folded heights don't change. The stale `slimRail` UserDefaults key is left alone (unread).

## fix(core): fix reply waits, oversized lines, spool and pi links

`9caac1d` | 2026-10-27

- **Changes**: `Store.activity` also returns away rows reaching into the wait of any reply in the range; `TranscriptTally.update` skips a line longer than its 8 MiB chunk instead of stopping; `Wire.drainSpool` takes a handler and deletes each file after it is ingested (unreadable files stay); `SubagentLink.header` tells "header not written yet" (nil) from "no parent", and `linkParent` caches only the former; MainWindow's History builds the active-id set once. Tests for each.
- **Reason**: fixes chosen from a Codex (gpt-6-astra, medium, read-only) review, each re-checked against the code.
- **User feedback**: "让codex分析并评估当前项目可能的性能优化、代码实现质量问题。" then "按照你认为关键的来修。"
- **Process**: with Usage.swift/Store.swift reverted, the new tests fail (reply 110 s instead of 30; tally offset stuck at 0); with the fixes, 183/183 pass.
- **Result**: done.
- **Notes**: findings left open on purpose: unchecked SQLite results, hook end-to-end deadline, toolEnd name fallback, lane correlated subquery, installer stale plan / read errors, OpenCode permission ordering, full-history loadAll and main-actor scans, and retention vs. spec (`toolHistoryLimit` 200 drops metadata that spec says is kept forever — a spec decision for the user). Spool is still replayed only at launch: replaying mid-run could apply stale events after newer live ones.

## fix(onboarding): open the app's own notification settings page

`e44e218` | 2026-10-27

- **Changes**: the guide's "Open System Settings" (notifications denied) opens `x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=<bundle id>` instead of the Notifications list.
- **Reason**: user found searching for YaaKanban in Settings too much friction and expected an allow/deny prompt.
- **User feedback**: "消息提醒，不是应该会有一个窗口让用户选择是否允许吗？现在似乎只有强制进入设置找yaakanban，阻力很大。"
- **Process**: tried the URL with `open`: System Settings lands on YaaKanban's page (window "YaaKanban", "允许通知" switch). usernoted log showed settings changes for the app at 00:40, and its plist entry has `auth` 7.
- **Result**: done; a new user still gets the system prompt automatically on step 2 (status notDetermined).
- **Notes**: macOS shows the permission prompt once per bundle id; after a denial `requestAuthorization` returns false with no UI and no API can bring it back, so the deep link is the shortest path. Resetting it means deleting the app's entry from usernoted's plist, which only a developer should do.

## style(onboarding): draw the guide's footer buttons by hand

`a2b071f` | 2026-10-27

- **Changes**: Continue/Done use a new `PillButton` style (40 pt capsule, min width 120, semibold 14, accent gradient + white text when prominent, faint fill otherwise, press scale) instead of `.borderedProminent` + `.extraLarge`.
- **Reason**: system prominent buttons turn grey when the window is not key, so both Done and Continue looked grey.
- **User feedback**: "完成按钮和继续按钮都是。"
- **Process**: `make build`, `make test` 180 pass; `yaak snapshot` (non-key windows) now shows both buttons blue.
- **Result**: done.
- **Notes**: the connect step's non-default Continue (agents still pending) keeps the faint style on purpose so the Connect All button stays the main action.

## style(onboarding): unframe the guide's agent list and enlarge its button

`d821001` | 2026-10-27

- **Changes**: SetupGuide's agent list loses its rounded card (fill, clip, stroke); rows align to the page margins (row inset 0, divider inset 44), list padded 8 pt top and bottom and masked with an 18 pt fade at the top and 24 pt at the bottom. Footer primary buttons (Continue/Done) use `.controlSize(.extraLarge)`.
- **Reason**: user asked for no frame around the list, fades at both edges, and a taller Continue button.
- **User feedback**: "onboarding页面的列表去掉圆角外框。上下要有渐变遮罩。继续按钮高一点。"
- **Process**: `make build`, `make test` 180 pass, `yaak snapshot` checked the layout.
- **Result**: done.
- **Notes**: the 8 pt list padding keeps the first and last rows clear of the fades when the list is not scrolled.

## fix(onboarding): drop the empty band under the guide's footer

`f31e914` | 2026-10-27

- **Changes**: SetupGuide reads the hidden title bar's height from its window (`frame − contentLayoutRect`, scene windows only: `identifier != nil`) and gives the content that much less height; the content still draws under the bar via `ignoresSafeArea`. Bottom padding 24 (was 18) to match the sides; the agent list fades out over 18 pt at its bottom edge instead of cutting a row.
- **Reason**: user screenshot showed a band of empty space below the footer.
- **User feedback**: "ui底下有问题。帮我优化排版细节"
- **Process**: CGWindowList: the window was 632 pt for 600 pt of content, since `.hiddenTitleBar` still sizes the window as content + 32 pt bar; after the fix it is 600. `make test` 180 pass; `yaak snapshot` checked the fade.
- **Result**: done; window size verified, the on-screen look not (screen recording is not allowed for this shell).
- **Notes**: snapshot windows are fixed-size and keep a title-bar inset, so they still show a gap at the bottom; it isn't in the real window.

## feat(onboarding): merge the guide's connect and check steps

`0fafe2c` | 2026-10-27

- **Changes**: SetupGuide down to 2 steps (`Step.verify` and its view removed); each agent row goes Install → Installed ("Ticked by itself the next time you use X. Sessions already running need a restart.") → Connected (`model.connectedAgents`), approvals inline; banner "All installed…" / "Every agent below is connected." when nothing is pending. Layout: page fixed at 560×600, no outer ScrollView, only the agent list scrolls inside its card; header = logo + title, progress dots and ✕ at the top right, lead below; `.ignoresSafeArea()` drops the top gap. `setup-verify` snapshot removed. Spec, README, CHANGELOG; 2 new / 8 removed strings × 9 languages.
- **Reason**: user: page cut off and scrolled as a whole, wasted top space; installing all then waiting on a separate verify page felt bad, and asking to send an OpenCode message to verify was confusing.
- **User feedback**: "ui超长了，被截断。让列表仅限harness，页面不要整体滑动…进度放右上角去"; "能不能点了安装之后一个个提醒验证？另外为啥opencode需要发一条消息验证？"
- **Process**: OpenCode's plugin only sends on `session.created`/`chat.message`, and OpenCode creates the session at the first message, so opening it sends nothing; verification is now passive instead of a task. `make l10n` 0 problems, `make test`, `yaak snapshot` of both steps checked (list scrolls inside the card).
- **Result**: done.
- **Notes**: a load-time ping from plugins (connected without any session) would need a new hook event and makes every installed plugin outdated; not done. Hermes' approval text says to press 重新检查, which exists in Settings; the guide rechecks every 2 s by itself.

## feat(onboarding): restyle the setup guide and default its choices on

`306717e` | 2026-10-27

- **Changes**: SetupGuide frameless (`.hiddenTitleBar`, a probe hides traffic lights, transparent title bar, movable by background; own ✕ and Esc = skip), translucent `.sidebar` backdrop with an accent glow, hero header (step n of 3, 26 pt title, lead), cards with 32 pt icons; step 1 a full-width gradient "Connect All Agents" button (Return) while anything is not installed, a green banner when all are; step 2 each waiting agent says "No events yet. Open a new X session and send a message." with "Listening…", or "approve the hook first"; step 3 launch at login, Accessibility, CLI, statistics all toggles starting on, applied only on Done (reopened guide shows current login item / statistics; a statistics no given before stands via new `TelemetryReporter.asked`); notifications requested automatically on reaching step 3, denied shows a warning and a prominent Open System Settings. Spec, CHANGELOG; 13 new / 9 removed strings × 9 languages.
- **Reason**: user review of the first version.
- **User feedback**: "界面太丑了 不够现代。不要有mac标准顶栏，无边框设计"; "等待对话是啥意思？看不明白"; "hook全部允许的按钮不够明显…引导用户点全部"; "最后一页的选项…帮我默认打开，用户明确关闭再说"; "没有看到请求通知权限".
- **Process**: log stream showed `Requested authorization [ didGrant: 0 hasError: 1 ]` and the usernoted entry for com.artrix.yaakanban exists: notifications were already denied on this Mac, so macOS shows no prompt again; the old guide showed only a small button for that. `make l10n` 0 problems, `make test`; `yaak snapshot` of the 3 steps checked.
- **Result**: done; the frameless window on a real screen (dragging, focus) seen only by the user.
- **Notes**: snapshot renders draw toggles/buttons as inactive (grey) since the offscreen window is not key. Skip/✕/Esc apply nothing from step 3 but still ask for notifications (finishSetup).

## feat(onboarding): add a first-run setup guide

`6be9985` | 2026-10-27

- **Changes**: new `SetupGuide.swift` window (scene id `setup`): step 1 detected agents with Install / Install All, approval steps, 2 s recheck; step 2 ticks each installed agent once `AppModel.connectedAgents` (agents of `hooked` sessions) has it, waiting hints otherwise; step 3 notifications (status via `Notifier.isAuthorized`), launch at login, Accessibility, link `~/.local/bin/yaak` → stable yaak link (only when missing; replaces only a symlink), statistics toggle applied on Done. `Preferences.setupDone`; `AppModel.start` sets `showSetupAtLaunch` when not done and nothing installed (else marks done), and then skips the launch notification request; AppDelegate opens the guide after 1 s instead of the telemetry alert. `Notifier.requestAuthorization` split into `setUp()` (delegate, categories) and the request. Install logic moved from SettingsView to `AppModel.applyIntegration`. Connect agents… (panel, menu) and Settings › General › Setup guide open it. Spec, CHANGELOG, README, Architecture; 33 strings × 9 languages.
- **Reason**: the earlier hints still left a new user to find Settings, with no way to see that an agent reports and permission prompts arriving unexplained at launch.
- **User feedback**: "onboarding做了吗？没做的话用什么方案做？目标是让新用户能顺利完成初始化设置"; chose the guide ("按照建议做"); "开新分支，完成后pr".
- **Process**: `make test` 180 pass, `make l10n` 0 problems; temp HOME (with `.claude`, `.codex`) + DO_NOT_TRACK run: the guide window (540 pt) opened by itself; `yaak snapshot` rendered all three steps. Adversarial review agent: found reopening + Done turned statistics off (toggle started false; turning off also clears counts) → toggle now starts from `telemetry.isOn`; snapshot renders could finish setup → `live: false` for them.
- **Result**: done on `feature/onboarding-wizard`; clicking through on a real screen (install, first-event tick, permission prompts) not done.
- **Notes**: quitting with the guide open leaves setupDone false, so it opens again next launch if still nothing is installed (intended). Unverified: whether SwiftUI restores the open guide window on relaunch. Snapshot runs with a temp HOME still write the real defaults domain; export/import around them and `defaults delete` keys the backup lacked.

## feat(onboarding): point a new user to connecting their agents

`13846ce` | 2026-10-27

- **Changes**: `AppModel.checkIntegrations` also tracks `unhookedAgents` (detected, not installed) and `noIntegrations`; `EmptyBoard` shows "No agents connected yet" with 连接 Agent… (opens Settings) while nothing is installed, and the menu has the same row; a card of an unhooked agent shows a plug mark (status approximate, no approvals or done alerts); the install message says only sessions started afterwards report; README gains a DMG install section, a first-run walkthrough and how to link `yaak` without `make install`; spec §Integrations and CHANGELOG updated; 9 translations.
- **Reason**: an onboarding review found no first-run guidance: a new user saw "No active tasks" and had to discover Settings; Claude sessions found by the scan looked connected without hooks; running sessions don't pick up new hooks; README covered only building from source and its CLI commands assumed `make install`.
- **User feedback**: "看下当前onboarding做的如何，是否满足让一个新用户完整搞定初始化配置的流程的要求", then "按照你的方案来。"
- **Process**: `make test` 180 pass, `make l10n` 0 problems; ran the built app with a temp HOME/YAAK_HOME and DO_NOT_TRACK, `yaak snapshot`: empty panel and menu show the connect prompt.
- **Result**: done; the plug mark on a card and the Settings message were not seen on screen (need a live unhooked session / a real install).
- **Notes**: running the app with a temp HOME still writes the real `com.artrix.yaakanban` defaults (it saved `floatingPanelFrame`); export the domain before and `defaults import` it after. No multi-step wizard by choice; the agents list stays in Settings.

## feat(session): fold agents called by another agent under the caller

`e96fbe5` | 2026-10-26

- **Changes**: `yaak hook` records the agent process's ancestor pids (`ProcessUtil.ancestors`, `HookEnvelope.ancestorPids`, optional so old spool files decode); `CallerLink.caller` (Models.swift) picks the nearest ancestor that is a live top-level session's `agentPid` (latest session of that pid; Cursor/Windsurf excluded as hosts); `AppModel.ingest` sets `parentId` from it while the session has no turns yet, so the existing sub-agent folding, notification and stats rules apply; `activeSessions` shows a parent as needs input (with the child's message) while a linked child needs input.
- **Reason**: Codex/other agents run by Claude as tools appeared as user-started cards on the board.
- **User feedback**: "现在还没有办法识别一个Agent是用户主动调用的，还是从其他的Agent里面作为外部的工具调用的……先看看有没有办法解决这个问题"; chose "折叠进调用者卡片" and "冒泡到调用者卡片".
- **Process**: checked the process tree (Bash tool command → zsh → claude) and hook env; unit tests for CallerLink and ancestors; e2e with a temp YAAK_HOME: a stand-in agent under this Claude spooled `ancestorPids` containing Claude's pid; hook 8–26 ms warm.
- **Result**: `make test` 180 tests pass.
- **Notes**: linking happens once, before the first turn; a session already seen with turns is never re-parented. Callers must be known to YaaKanban (hooked or scanned). Env vars like `CLAUDE_CODE_SESSION_ID` are inherited by children and were not used. A linked child's long run does not count as activity for the caller's stuck check (Bash tool > 5 min still flags it, as before).

## chore(release): bump the version to 0.1.2

`fcd6881` | 2026-10-26

- **Changes**: `Info.plist` 0.1.1 (2) → 0.1.2 (3); CHANGELOG Unreleased → `[0.1.2]`.
- **Reason**: ship the DMG and app icon; 0.1.1 (zip only, no icon) stays as published.
- **User feedback**: chose "A" (new 0.1.2 rather than re-cutting 0.1.1).
- **Process**: `make test`, then PR develop → main and `make release` on main.
- **Result**: see the release.
- **Notes**: installed 0.1.1 builds should pick up 0.1.2 through the in-app updater, the first real update.

## feat(release): ship a drag-to-install DMG and an app icon

`19e5236` | 2026-10-26

- **Changes**: `scripts/icon.swift` renders `logo.svg` into an iconset on Apple's grid → `AppIcon.icns` in the bundle (`bundle.sh`, `CFBundleIconFile`); `scripts/dmg.sh` + `make dmg` build `YaaKanban.dmg` (app left, Applications link right, 640×400 window laid out by Finder via AppleScript, hidden `.background/background.tiff` @1x+@2x, app icon as volume icon, UDZO); `scripts/dmg-background.swift` draws the light backdrop, brand mark + name, green arrow and a grey chip under each label; `release.sh` uploads DMG + zip and the install footer now describes the DMG and Open Anyway.
- **Reason**: unzip + `xattr` was unfriendly; a DMG is the usual Mac install.
- **User feedback**: "这个逻辑不太友好了。有没有办法做安装器？那种，打开之后直接拖动并安装的。"; "先做1。"; "这个DMG的UI要好看一点"
- **Process**: preview mode of the background script renders icons with white and black labels to check both appearances (no screen recording permission for Finder screenshots). Built the DMG, checked `.DS_Store` has the icon-view/background records, inner app passes `codesign --verify --deep --strict`.
- **Result**: `make dmg` works; the updater still uses only the zip asset.
- **Notes**: Finder deletes a `.VolumeIcon.icns` present while it lays out the window, so it is copied afterwards. Finder labels follow the system appearance (white in dark mode), hence the mid-grey chips. Not notarized: the DMG does not remove the first-launch Gatekeeper prompt; that needs a Developer ID certificate + notarytool.

## feat(update): update from GitHub Releases with an in-app message

`61a42af` | 2026-10-26

- **Changes**: `YaaCore/Update.swift` (`AppVersion`, `GitHubRelease.offer`, `ReleaseNotes` section/excerpt) + tests; `YaaKanban/Updater.swift` (check at launch and every 6 h, background download to `~/Library/Caches/com.artrix.yaakanban/Updates/<v>/`, bundle id/version/team-signature check, sh helper swaps the app after quit with rollback and relaunches, `lastRunVersion` detects a finished update); `UpdateNotice` line on the floating panel, menu item, Settings › Updates, About › What's New; strings in 9 tables; `CHANGELOG.md`; `scripts/release.sh` + `make release`; spec §6, Architecture, AGENTS repo rule.
- **Reason**: releases must reach users without a manual download; 0.1.1 is the first release, so it has to ship the updater.
- **User feedback**: "等一下。需要先做自动更新机制"; "有更新自动下载最新release并问用户是否要更新。每次release做好更新条目管理。"; "更新提醒不要做这么明显的弹窗，app内一条消息就够了。"
- **Process**: first version used NSAlerts, replaced by the panel line on feedback. E2E with a fake team-signed 0.1.2 served via `updateFeedURL` (file://): downloaded and verified, line "新版本 0.1.2 已下载 · 重启以更新" shown, click swapped and relaunched (new PID, 0.1.2, cache cleared), then "已更新到 0.1.2 · 新功能". An ad-hoc-signed build was not offered. `make test` (173), `make l10n` clean.
- **Result**: works end to end; environment restored to the real 0.1.1.
- **Notes**: `updateFeedURL` default overrides the feed for testing. Translocated or read-only installs open the release page instead. Builds without a team id (from source) never update. Release notes are cut at `---` (install footer). The panel's SwiftUI controls are not exposed to AX; tests clicked by coordinates with CGEvent.

## chore(release): bump the version to 0.1.1

`14a1476` | 2026-10-26

- **Changes**: `Info.plist` `CFBundleShortVersionString` 0.1.0 → 0.1.1, `CFBundleVersion` 1 → 2.
- **Reason**: first tagged release; develop goes to main through a PR, tagged `v0.1.1` with the built app attached.
- **User feedback**: "帮我pr到main，并开新的release V0.1.1"
- **Process**: `make test`, `make app`.
- **Result**: see the PR and the release.
- **Notes**: no earlier tag or GitHub release exists (0.1.0 was never tagged). The app is signed with an Apple Development identity, not notarized; downloaders have to clear quarantine.

## fix(panel): restore the floating panel where and as big as it was left

`b797da8` | 2026-10-26

- **Changes**: `FloatingPanelController` saves `panel.frame` itself (`floatingPanelFrame`, `NSStringFromRect`) on move, resize and the end of a slide (never mid-slide, when the window is the union of both shapes), and restores it at launch if it still meets a screen; AppKit's `setFrameAutosaveName` dropped, its old "NSWindow Frame YaaFloatingPanel" value read once as a fallback and removed. At launch the top is held 3 s (was not held).
- **Reason**: two drifts. (1) AppKit's autosave restores only the top-left corner of a non-resizable window: the docked 28 pt rail came back 340 × 120, off the right edge, so undocked and clamped. (2) The cards lay out ~0.7 s after launch; the list growing from short to full height grew the panel about its middle, so it moved up by half the growth and hit the top of the screen. Measured: saved y 1124 came back 1288 (the top).
- **User feedback**: "还有悬浮位置要记忆，下次启动按照上次悬浮位置/尺寸来"
- **Process**: logged `fit` with timestamps around a relaunch (temporary, removed) to find both steps. After: relaunching twice from `{{2143, 1124}, {28, 1070}}` (docked rail, mid-height) and `{{1200, 1500}, {300, 600}}` (free) keeps the top and the side; `make test` 170 pass, `make install`.
- **Result**: position (top edge, docked side) and width come back; height follows the list height the user set with the grip (already saved), as before.
- **Notes**: the 3 s launch hold is a margin on the ~0.7 s measured; a slower first layout would grow about the middle again. A saved frame on a screen no longer attached falls back to the default top-right spot.

## feat(panel): scroll the list back to the top when the rail folds

`137d908` | 2026-10-26

- **Changes**: `FloatingPanelView.scrolling` wraps its `ScrollView` in a `ScrollViewReader`; the content carries a fixed id, and `folded` turning true scrolls it to the top. Spec board bullet.
- **Reason**: a rail folded while scrolled down kept the offset, so the folded rail and the next peek started mid-list instead of at the pinned / waiting cards.
- **User feedback**: "收起悬浮窗的时候，要自动回到顶部。"
- **Process**: `make build`, `make test` 170 pass, `make install`.
- **Result**: folding (peek ending, or the fold button) resets the scroll.
- **Notes**: read "收起" as folding into the side rail; collapsing (header chevron) or hiding already rebuilds the list at the top. Not checked on a real screen (snapshots can't scroll).

## refactor(panel): drop the ended list in favour of the search

`db71d3a` | 2026-10-26

- **Changes**: removed `EndedButton`, `EndedList`, `AppModel.endedSessions` and the panel's `endedOpen`; `holdOpen` now only follows the search. Bottom bar: an empty flexible slot on the left keeps the grip centred, magnifier right. 3 strings × 9 tables removed; spec board bullet (search replaces the ended list).
- **Reason**: the search with an empty query already lists every session of the last 14 days, ended ones included, and restores them on click.
- **User feedback**: "你这个搜索已经起到了已结束归档的作用，把左下角归档列表干掉吧。"
- **Process**: `make build`, `make test` 170 pass, `make l10n` 0 problems, `make install`.
- **Result**: one way back for ended sessions instead of two.
- **Notes**: sessions ended more than 14 days ago are no longer reachable from the panel; the main window's History still has them.

## feat(panel): search two weeks of history and keep the rail open for popovers

`8bd3683` | 2026-10-26

- **Changes**: `PanelRoom.holdOpen` (ended popover open, or searching while the panel is key) stops `checkPeek` from folding a peeking rail; `isKey` from window delegate, `makeKey` set by the controller. `EndedButton` takes its `open` binding from the panel. Bottom bar: 已结束 left, grip (80 pt) centred, magnifier right (`IconButton`), replacing the hidden twin. Search: the bottom row becomes `SearchField` (focused on appear, Esc/× close), the list area shows `SearchResults` (`AppModel.search`: top-level, started, `quietSince` within `searchDays` = 14, `SessionState.matches`: name/title, cwd, projectDir, id, agent, peek prompt/reply, turns' prompts/replies, case-insensitive). `EndedRow` → `PickRow` (on the board: status glyph, click = jump; else click = restore). List scroll area factored into `scrolling`, fading the top edge too while scrolled. Recent figures trend: `trendStep` 24, `trendPoints` 25 → the curve spans the 4 h window (was 36 points × 20 min ≈ 12 h); help text uses the window. 3 strings × 9 tables; spec board + efficiency bullets; test `Search.matchesNamePathPromptsAndReplies`.
- **Reason**: the user's panel sits folded at the right edge (slim, 28 pt); opening 已结束 while peeking put the pointer on the popover, outside the hot zone, so the rail folded and took the popover (its anchor) away: the "crash and reappear / auto-collapse". No crash report exists for the app.
- **User feedback**: "目前点击已结束菜单大概率会导致悬浮窗崩溃重新出现。（也可能是自动收起）另外：1，悬浮窗顶上也要和底下有渐变遮罩 2，杠杆在悬浮窗的曲线范围依然是最近4h，现在显示的太长了看不清楚趋势 3，右下角增加搜索按钮，能搜索近14天的所有历史"
- **Process**: saved panel frame `… 2143 1288 28 1070 …` (28 pt wide at the right edge) supported the fold hypothesis. `make build`, `make test` 170 pass, `make l10n` 0 problems, `make install`, `yaak snapshot`: trend axis now ~4 h ending at 现在.
- **Result**: see Changes.
- **Notes**: popover hold, search focus in the non-activating panel and the top fade were not checked on a real screen (snapshots can't click or scroll). Searching hides the height grip; folding back closes the search. A search result already on the board jumps (may ask to reopen a gone session).

## perf(store): skip saving sessions that did not change

`f35774f` | 2026-10-26

- **Changes**: `AppModel.update` saves to the store only when the new state differs from the old (`SessionState` is Equatable); everything else in it runs as before.
- **Reason**: the 10 s tick (stuck detection) and the 5 s scan pass every session through `update`, which rewrote each one's full JSON: 145 sessions, 28 MB, every 10 s, on the main thread. macOS logged "disk writes" reports for YaaKanban daily (2.1 GB in 10–40 min; 137 GB over 15 h on 10-23), heaviest stack `scan → update → Store.save → sqlite WAL write/checkpoint`.
- **User feedback**: none directly; found while looking into the panel "crash" report (no crash log exists, only these diagnostics).
- **Process**: `proc_pid_rusage` logical writes over 60 s: 136 MB before, 10 MB after (`make install`). Diffing rows over 30 s afterwards: only the two running sessions change (hook events).
- **Result**: about 13× less disk writing; the main thread no longer encodes 28 MB every tick.
- **Notes**: what is left is real changes, but each rewrites the session's whole JSON blob (a busy session is ~800 KB because it keeps every tool's input/output); cutting that further needs a different storage layout (not done).

## fix(telemetry): wait for a network and record each send's outcome

`c2d098f` | 2026-10-26

- **Changes**: `TelemetryReporter`: session `waitsForConnectivity`, resource timeout 1 h; the data task's completion writes `TelemetryLedger.lastResult` (`SendResult`: time, days, HTTP status, error domain+code; kept only while on, cleared by off). `yaak telemetry status` prints `last send: <time>, <days>: accepted | HTTP n | <error>`. docs/telemetry.md. Test `sendResult` (old ledger without the key decodes; 200 ok, 401 / -1009 not).
- **Reason**: the day was marked sent before a fire-and-forget POST whose response was never read, so any failure vanished without trace; the first tick of a new day typically runs right after wake, when the default session fails at once with no network.
- **User feedback**: "看一下telemetry，最近几天后台啥也没看到，修一下问题。"
- **Process**: ledger: on, lastSent 2026-10-24 (then 2026-10-25 after midnight) → the app did attempt the sends. Captured the release app's exact request via a local server (temp HOME/YAAK_HOME, `-YaakTelemetryIngestURL`): well-formed, 42 props, all keys ≤40, isDebug false. Replayed it (isDebug true, day `curl-test`) to us.aptabase.com `/events` and `/event` (which returns validation errors) → 200 both. Aptabase source (EventsController): the batch endpoint returns 200 even when it drops invalid events; validation = timestamp within 1 day, session ≤7 days, key ≤40. No proxy; direct reach OK. pmset: Mac was awake at both midnights here, so the wake race is not proven to be what lost this user's events; unified log kept nothing for the app. End to end with the new build: capture server up → `last send …: accepted`; nothing listening → no result within 10 s (waiting for connectivity, as intended). `make test` 169 pass.
- **Result**: sends survive a not-yet-connected wake, and a failed send is now visible in `yaak telemetry status`.
- **Notes**: requests from this machine are valid and accepted, so if the dashboard is still empty check its Release/Debug switch (the first test event was Debug; app events are Release) and date range; events for day 2026-10-23/24/25 should be there. A 200 from the batch endpoint does not prove storage. Waiting for a network is not a retry; spec §6 unchanged.

## feat(overview): count away work in leverage and split blocked from review

`7861509` | 2026-10-25

- **Changes**: `ActivityReport`: leverage = agentTime (away included) ÷ activeTime; `presentAgentBuckets` → `agentBuckets` (all running). Sweep splits waiting into blocked (needsInput/stuck) and review; `bottleneck` and `utilization` count only blocked. New `blockedAway`, `utilizationAway`, `pickups`/`pickupMedian`/`pickupP90` (closed review segments that started inside the measured range, away taken out), `interventions` (finished turns + needsInput→running) and `agentTimePerIntervention`. Overview: 4th headline 完成轮数 → 离开时被卡住; 你不在时 highlight shows away utilization with both durations; new tiles 接手速度 and 每次介入; the summary says how much of the agent time was away and how long agents were blocked then. Floating panel: leverage window fixed at 4 h (setting `recentMinutes` and its picker removed); the arrow and the trend's dashed line compare with today's leverage instead of the last window / 1×. Strings in all 9 tables; spec §5 efficiency bullet.
- **Reason**: the old leverage left out everything agents did while the user was away, which is where most of the leverage comes from; it was really just parallelism while present. Waits mixed blocked-on-you with finished-and-unreviewed, and the most costly waste (blocked while away) was hidden.
- **User feedback**: "我感觉你现在这个杠杆的计算不符合道理，只评估了我在的时候的效率，我不在的时候不是其实更重要？…现在的数据有什么要调整" → "关于杠杆，时间窗口的问题，直接做成4小时，悬浮窗显示的趋势也是相对于今日基线是更高还是相似还是更低。对于后面：全部执行。"
- **Process**: new test `blockedReviewAndInterventions` caught that an ask carried in from before the range was not counted as an intervention (only pickup needs a known start); fixed. `make test` 168 pass, `make l10n` 0 problems, `make install`, `yaak snapshot`: today 2.3× (away 4.2 h of 9.4 h), blocked while away 3m26s, away utilization 99%, pickup 2m21s, 8m50s per intervention; two over-long captions shortened after the first snapshot.
- **Result**: leverage rewards leaving agents running; the overview shows where agents were blocked by you vs only waiting for review.
- **Notes**: with a 4 h window, a return after long away can still spike the panel figure (little present time); no floor added by choice. Running still includes waiting on background agents/shells, so agent hours run slightly high there. A needsInput answered by a new prompt can count twice (answer + turn). Telemetry `leverage` bucket now uses the new definition (no schema bump).

## style(panel): merge the ended button and height grip into one bar

`ae39f7b` | 2026-10-25

- **Changes**: `EndedFooter` → `EndedButton` (no resting fill, tertiary text, hover capsule, popover arrow on top). The height grip moved out of `list` into `bottomBar`: one 22 pt row, button left, grip centred between it and a hidden twin; no grip when the list is hidden. Panel bottom padding 8 → 4.
- **Reason**: the grip floated alone under the list with the capsule button a separate row below it, which looked disjointed.
- **User feedback**: "这个ui太诡异了，要重新改。让底部协调。" (screenshot: grip, empty gap, then 已结束 · 74 capsule).
- **Process**: `make build`, `make install`; `yaak snapshot` with the list height and recent stats temporarily changed so the bottom fits the 300 pt snapshot (both restored after).
- **Result**: one bottom row: 已结束 · 74 on the left, grip in the middle.
- **Notes**: popover still only verifiable on a real screen.

## feat(panel): keep pinned cards and add an ended list

`c239a3a` | 2026-10-25

- **Changes**: `AppModel.isLive`: a top-level pinned session (not dismissed, started) is always live. New `SessionState.restoredAt` (optional, old rows decode); the "replaced by a later session of the same pid" check counts only sessions started after `max(lastEventAt, restoredAt)`. `AppModel.endedSessions` (top-level, started, not live; newest first) and `restore(_:)` (clears dismissed/unread, sets reviewedAt + restoredAt = now). Floating panel (unfolded) gets `EndedFooter` under the list: 已结束 · N capsule opening a popover `EndedList` (320 pt, max 420 pt, scrolls); click a row = restore; context menu restore / copy resume command / delete. Panel bottom padding fixed at 8. 4 strings × 9 tables. Spec board bullet.
- **Reason**: pinned cards still timed out after the retention like any reviewed card; ended (retention over or ended on the panel) cards could only be found in the main window's History, whose restore only undid an explicit end.
- **User feedback**: "1.置顶任务不会自动消失 2.需要在悬浮窗底部添加按钮，点击可以浏览已经结束（归档）的任务来找回。"
- **Process**: `make build`, `make l10n` 0 problems, `make test` 167 pass, `make install`; `yaak snapshot`: two pinned cards 13 h 43 m old are back on the panel; with the panel collapsed (setting flipped and restored) the footer shows 已结束 · 74.
- **Result**: pins stay until unpinned or ended; ended sessions are one click away from the panel.
- **Notes**: popover not checked on a real screen (snapshots can't open it); it is a SwiftUI popover from a non-activating NSPanel. Not in the folded rail. A restored session uses the normal retention again, so it leaves after 24 h (default) unless pinned. Restoring a session past the 24 h Wave token TTL doesn't bring its JWT back; resume falls back to other tab tokens / copy.

## fix(wave): resume in an ordinary terminal block

`6cbfffb` | 2026-10-25

- **Changes**: new `YaaCore/WaveResume.swift` builds `wsh createblock term controller=shell cmd:cwd=… cmd:initscript.{zsh,bash,fish}=…`; `WaveAdapter.resume` uses it instead of `wsh run -c '<swap>; "$SHELL" -ilc <cmd>; exec "$SHELL" -il'` (the swap-token workaround is gone, Wave's own rc now trades it). Init script arms a one-shot hook: zsh `add-zle-hook-widget line-init` puts the command in `BUFFER` and `.accept-line`; bash a `precmd_functions` entry (echo + `history -s` + eval); fish an `--on-event fish_prompt` function. Each first runs `wsh setmeta -b $WAVETERM_BLOCKID cmd:initscript.*=null` in the background. Tests `WaveResumeTests` (meta decoding, `-n` syntax, bash hook runs once with a fake wsh). Spec resume bullet, Architecture.
- **Reason**: a `wsh run` block is a `cmd` controller block: its header shows the raw command (`[ -n "$WAVETERM_SWAPTOKEN" ] &&…`) instead of the host, and it isn't a normal shell; a user-opened terminal + paste looks different.
- **User feedback**: "你在waveterm恢复的terminal和看起来用户自己打开粘贴恢复的不一样。请解决。" (screenshot: resumed block header with the swap-token command, next to a normal `artrix@…` terminal header).
- **Process**: read Wave source (`wshcmd-term.go`, `wshcmd-createblock.go`, `shellcontroller.go`, `makeSwapToken`, `zsh_zshrc.sh`, `bash_bashrc.sh`): a shell block's `cmd:initscript.<shell>` comes back from `wsh token` and is sourced before `~/.zshrc`/`~/.bash_profile`, so running the agent there would miss PATH; hence the first-prompt hook. Live in Wave 0.14.5: zsh and bash (`term:localshellpath=/bin/bash`) blocks showed the command at a normal prompt, got their own `WAVETERM_BLOCKID`, found `claude` on PATH, and the init-script meta was gone afterwards; then the exact args from `createBlockArgs` gave the same. Test blocks deleted. `make test` 167 pass.
- **Result**: resumed sessions open in a block indistinguishable from a user-opened terminal with the command pasted.
- **Notes**: fish path untested (fish not installed). Shells other than zsh/bash/fish (sh, pwsh, nu) get no init script: the block opens but nothing runs; the command is still on the clipboard. zsh: a `.zshrc` that replaces `zle-line-init` without `add-zle-hook-widget` (old oh-my-zsh key-bindings) would drop the hook. `wsh createblock` is a hidden command (present in 0.14.5); it needs `WAVETERM_TABID` in the runner env, which `process(_:as:)` sets when known.

## feat(settings): list only detected agents

`6e14b56` | 2026-10-24

- **Changes**: Settings › Agent integrations shows only integrations whose status is not `notDetected` (status checks installed first, so a row with our hooks left behind stays visible to uninstall); empty state "No supported agents found…" (+9 translations, 356 keys); dropped the now-dead `notDetected` note guard; spec §3 bullet.
- **Reason**: all 17 supported agents were listed, mostly "Not detected" noise.
- **User feedback**: "目前agent管理部分，所有支持的都显示出来了。需要只显示发现了的。同时审查是否能正常发现agents"
- **Process**: audited detection on this Mac (existence checks only, no config reads): dirs found for claude, codex, cursor, opencode, pi, hermes, copilot, kiro; each matches a binary on PATH or app except copilot, whose `~/.copilot/logs` show the CLI running in stdio server mode (launched by a host app, not on PATH), so detection is right. The other 9 have neither dir nor binary. `yaak status` agrees. `make l10n` 0 problems, `make test` 165 pass, installed.
- **Result**: 8 rows instead of 17 on this Mac.
- **Notes**: detection is directory existence only (`isDetected`), HOME-relative; no env overrides (CLAUDE_CONFIG_DIR, CODEX_HOME, XDG_CONFIG_HOME) are honored, and an agent installed but never run (no dir yet) stays hidden; a leftover dir after uninstalling an agent still shows it. Rows re-evaluate on each Settings render.

## feat(i18n): add 8 languages and a language setting

`1fcb531` | 2026-10-24

- **Changes**: translations for zh-Hant, ja, ko, es, fr, de, pt-BR, ru (`Resources/<code>.lproj/Localizable.strings` 355 keys + `InfoPlist.strings`); Info.plist `CFBundleLocalizations` lists all 10. New `AppLanguage.swift`: language list (endonyms), override written as this app's `AppleLanguages` (read from the app's persistent domain only), relaunch via `sh` waiting on the pid then `open`. Settings › General › Language picker (Follow system + 10), "Restart Now" row when the choice differs from the language at launch (`atLaunch` pinned in `applicationDidFinishLaunching`). `l10n-check.py` takes several tables; `make l10n` checks `Resources/*.lproj`. Spec §5 language bullet extended.
- **Reason**: user asked for common world languages, selectable in Settings.
- **User feedback**: "需要支持更多语言（世界常用语言，你和我确认列表）。需要在设置可选。" Chose tier 1 (8 languages) and restart-to-apply.
- **Process**: one translator agent per language from a shared brief (keys copied from zh-Hans, Apple terminology, placeholders positional only when reordered). `make l10n` 355 keys × 9 tables, 0 problems; `make test` 165 pass; built bundle resolves each language to its own table; codesign ok.
- **Result**: 10 UI languages, follow-system by default.
- **Notes**: translations are machine-made, not native-reviewed; agents flagged uncertain terms (e.g. ja 終了済み to avoid 終了=Quit, ru counts as "label: N" to dodge plural agreement, fr gendered "terminés"). Dashboard summary is built from fragments, so ja/ko/ru reworded with positional placeholders; worth a native read. Longer languages (de, ru, fr) not yet checked on screen for truncation.

## feat(i18n): localize the app UI with English source and zh-Hans

`131087a` | 2026-10-24

- **Changes**: every user-visible UI string is now an English key (SwiftUI literals, `String(localized:)` elsewhere) with zh-Hans in `Resources/zh-Hans.lproj/Localizable.strings` (351 keys) + `InfoPlist.strings`; `en.lproj`; Info.plist `CFBundleDevelopmentRegion` en, `CFBundleLocalizations` en/zh-Hans; `bundle.sh` copies `*.lproj`. `make l10n` + `scripts/l10n-check.py`: clean build with `-emit-localized-strings`, fails on missing/unused keys and placeholder mismatches. Consent prompt drops the sentence on Aptabase's IP-based country/region. Fragment-built sentences (install message, 前一/后一 天/周/月, durations, summary) rewritten whole; lists via `.formatted(.list(type: .and))`. Tests now expect English. Spec §5 records the language decision.
- **Reason**: user asked for i18n; follows the macOS language (per-app language works).
- **User feedback**: "Aptabase 会按 IP 记下国家和地区，但不保存 IP。这句话去掉。另外，项目做好i18n。"
- **Process**: 4 forked agents converted file groups, parts merged (one conflict: "Turns" → 轮次). Adversarial review: added 3 missed English fallbacks (SessionReducer/Normalizer). Verified: `make l10n` 351/351, `make test` 165 pass, built bundle resolves zh-Hans / en tables, `yaak` (Contents/Helpers) still prints English.
- **Result**: app shows Chinese on a zh system, English elsewhere.
- **Notes**: `String(localized: c ? "a" : "b")` is not extracted (write the ternary outside); keys never have positional specifiers, only translations. Without Xcode there is no xcstrings compiler, hence `.strings`. Stored `stuckReason`/`needsInputMessage` keep the language they were made in; switching language while a session is stuck re-sends one stuck alert. zh list join is "A、B和C".

## fix(claude): keep a turn running while a background shell is out

`5339742` | 2026-10-24

- **Changes**: `Normalizer.backgroundLaunch` also returns a main-agent tool response's `backgroundTaskId` (Bash run in / moved to the background), skipped when `backgroundEndsWithFinalResponse` is set; `backgroundStop` turns a successful TaskStop/KillShell (`task_id`, `shell_id`) into `.backgroundEnd`. Reuses the existing hold (`backgroundTasks`, setting 等待背景 agent（测试）). 3 tests in `ClaudeBackgroundAgents`. Spec line extended.
- **Reason**: a background shell's Stop ended the turn as 待验收 while the main agent was still waiting for it.
- **User feedback**: "目前claude在运行背景shell、等待结束的时候目前yaak也提示待验收。这是预期外的。请解决。"
- **Process**: fields read from the Claude Code 2.1.309 binary: Bash output schema keeps `backgroundTaskId` (`backgroundEndsWithFinalResponse` = killed at final response, "no notification can follow"); completion is the same `<task-notification>` with `<task-id>` = that id (seen live this session); TaskStop input `task_id`/`shell_id`, output `task_id`. Hook payload not captured raw (no raw spool). `make test` 165 pass; ablation (Normalizer change removed) fails `stopWaitsForABackgroundShell`.
- **Result**: held until the shell's notification turn stops.
- **Notes**: a long-lived shell (dev server) keeps the session running, then 卡住 after the silence threshold instead of 待验收; stop it with TaskStop or turn the setting off. Settings label/footer still say background agents (Windows.swift left as is: concurrent l10n edits there).

## chore: merge feature/telemetry-feedback (#3) into develop

`158f919` | 2026-10-24

- **Changes**: PR #3 (telemetry and feedback) merged with the 4 hook batches. Conflicts: `Windows.swift` install message keeps develop's 待授权 hint (the post-install note now shows in the row itself) plus the PR's install/uninstall counter; devlog blocks interleaved by commit time. Follow-ups: `needsAuthorization` listed as an `integrations` value (docs/telemetry.md, `TelemetryReport` doc); docs/telemetry.md and spec §6 said EU region, now US (the user chose US with the key).
- **Reason**: make develop carry both lines of work.
- **User feedback**: "帮我把#3合入dev，让dev成为最新。确保问题被解决。"
- **Process**: `make test` 162 pass (146 + the PR's tests), including prop keys ≤40 chars over all 22 agents; `make build` ok. Aptabase `EventBody.IsValid` checked: no limit on prop count, so more agents only add props.
- **Result**: develop has telemetry and every harness integration.
- **Notes**: telemetry now reports `needsAuthorization` for integrations waiting on approval (sent as the status rawValue, no code change).

## feat(telemetry): ship the Aptabase App Key in Info.plist

`b2f026a` | 2026-10-23

- **Changes**: `Resources/Info.plist` `YaakAptabaseAppKey` = `A-US-6250643896` (US region, us.aptabase.com). Plist test now requires the shipped key to resolve to the US host. docs/telemetry.md names the region.
- **Reason**: release builds sent nothing while the key was empty.
- **User feedback**: "为啥选eu" → chose US and sent the key.
- **Process**: curl of a `daily` event (isDebug true, `day` = `curl-test`) to us.aptabase.com with the key → 200 `{}` (an unknown key returns `{"error":"Application not found…"}`), so the key is live. `make test` passes.
- **Result**: telemetry is fully configured; opted-in release builds report to Aptabase US. The user confirmed the test event arrived in the dashboard ("收到数据了").
- **Notes**: the App Key is public by design (shipped in every client). The curl test event shows under Debug in the dashboard, not Release. Changing region likely means a new app and key (not verified).

## feat(integrations): add Cline, omp and Windsurf hooks

`706afa8` | 2026-10-23

- **Changes**: AgentKinds `cline` (`cline --id`), `omp` (`omp --resume <session file>`), `windsurf` (no resume). `Cline.swift`: one owned `#!/bin/sh` script per event in `~/Documents/Cline/Hooks` (no extension, 0755 via new `FileChange.executable`), prints `{}` and exits 0; a foreign file of the same name refuses. `OmpIntegration` (`Plugins.swift`): `~/.omp/agent/extensions/yaakanban.ts` sending the yaak plugin schema; sub-agent contexts skipped; turn ends at `agent_end` without `willContinue`; `tool_approval_requested/resolved` → needs_input / input_answered; the `ask` tool → needs_input. `WindsurfIntegration` (`JSONHooks.swift`): `~/.codeium/windsurf/hooks.json` entries `{command … || true, show_output:false}`, found by command (no marker field); non-object/non-list layouts refused. Normalizer: `clineSchema` (CLI `tool_call`/`tool_result` with ids and `sessionContext.rootSessionId`, VS Code `preToolUse`/`postToolUse` with synthetic ids and `taskId`; sub-agent tool calls kept, its task events dropped), `windsurfSchema` (actions → read/edit/bash/mcp tools, `trajectory_id` session). README, spec §3, Architecture.
- **Reason**: batch 4 (last) of the harness rollout agreed with the user.
- **User feedback**: "1-6都做。还要做deepseek harness/zcode/kimi code/omp（ohmypi）" / "完整实现。" / "继续"
- **Process**: Cline and omp read from source (clones of cline 1619168b, oh-my-pi); Windsurf from docs. Adversarial review found: VS Code ts-proto `toJSON` omits `success:false` → now `failed` unless `success == true`; the SDK ask tool is `ask_question` → added to `askTools`; CLI Esc runs TaskCancel then SessionShutdown, which ended the card → SessionShutdown no longer installed or mapped. Test covers each. `make test` (146 pass).
- **Result**: Cline, omp and Windsurf installable; the 4-batch rollout is complete.
- **Notes**: No permission hook in any of the three (omp approvals only show as needs input, and only when an approval handler is registered). Cline VS Code: hooks gated by the in-app 「Enable Hooks」 switch (global state, not readable); TaskResume/TaskError/SessionShutdown not wired there, so an errored VS Code run waits for the stuck detector (said in the install note). Cline completion reminders fire UserPromptSubmit mid-run, splitting one run into turns (no fix on our side). Windsurf: no session start/end, hooks skipped in Restricted Mode, schema unverified against a running app. Windsurf post hooks fire only on success and `post_cascade_response` is async, so a late one could end the next turn. omp: `PI_CODING_AGENT_DIR`/profiles not followed, no auto-title, session file is written lazily so resume fails before the first reply, `plan_review_requested` unhandled.

## feat(telemetry): send daily reports to Aptabase instead of TelemetryDeck

`0c2e3a2` | 2026-10-23

- **Changes**: `YaaCore/TelemetryDeck.swift` → `YaaCore/Aptabase.swift`: `AptabaseEvent` maps a `TelemetryReport` to one `daily` event (ingest `/api/v0/events`, header `App-Key`, body = array, dates `yyyy-MM-dd'T'HH:mm:ss'Z'` UTC, session id = start second × 10⁸ + random, one per report); system props carry version/build/macOS major/language/debug; props are strings without a prefix (`day`, `schema`, `arch`, `install` = SHA-256 of the install id, `integration.*`, `setting.*`, `count.*` bucketed, `figure.*`). Host from the key's region (`A-EU-…` → eu, `A-US-…` → us; others need `YaakTelemetryIngestURL`). Info.plist key `YaakAptabaseAppKey` (empty until the key is in), `bundle.sh` reads `YAAK_APTABASE_APP_KEY`. Reporter sends at most 25 events, sets a User-Agent like the SDK. Consent/settings text, `yaak telemetry status`, spec §6, Architecture, docs/telemetry.md say Aptabase.
- **Reason**: TelemetryDeck's free plan indexes "between once an hour and once a day"; after ~6 h nothing had shown up and its namespace status endpoint answered 404. Aptabase's dashboard is real time, has an EU region and is open source (server AGPL, SDKs MIT); free tier 20k events/month.
- **User feedback**: "还有没有别的平台 tmtdeck感觉很草台班子 你搜一下" → "先换aptabase".
- **Process**: request format from aptabase-swift (EventDispatcher/Event.swift) and server validation from aptabase/aptabase (`EventBody.IsValid`: timestamp within the last day, ≤10 min ahead; numeric session id started ≤7 days ago; prop keys ≤40 chars; ≤25 events per request; invalid events dropped with 200). Tests: event shape and props, key lengths over every agent/setting/event, regions, shipped plist key usable if set. `make test` 131 pass. curl of the event shape to eu/us with an unknown key → 200 `{"error":"Application not found…"}`, so path and headers are accepted.
- **Result**: telemetry needs only an Aptabase App Key in Info.plist.
- **Notes**: not yet sent with a real key. Aptabase's daily user is a salted hash of IP and User-Agent (session id only caches it), so same-day reports from one network and macOS/locale count as one user; retention comes from the `install` prop. It stores country/region from the IP (now in the docs and consent text). Backlog days carry the send time (server rejects events > 1 day old); `day` is the covered day. Release builds send nothing until the App Key is in Info.plist.
- **Review**: adversarial review: no drop/misattribution found; fixed the IP/country wording, the devlog hash note, and the footer/`yaak telemetry status` saying configured for a key with no known region. The TelemetryDeck version is in history at d6f4d4a.

## feat(integrations): add ZCode, Kiro and Kimi hooks

`c89b57c` | 2026-10-23

- **Changes**: AgentKinds `zcode` (no resume), `kiro` (`kiro-cli chat --resume-id`), `kimi` (`kimi --session`). `ZCodeIntegration` (in `ClaudeCompatible.swift`): `hooks.events` of `~/.zcode/cli/config.json` edited through `ClaudeShapedHooks`, groups get `matcher: "*"`, `timeout` (s) plus `timeoutMs`, `hooks.enabled` set true only when unset and no foreign hooks exist (uninstall drops an `enabled: true` left beside no hooks), a hook of ours switched off stays off, non-object `hooks`/non-array event values refused; pending on `hooks.enabled != true` or a disabled hook of ours; PermissionRequest awaited (Claude decision format). `Kiro.swift`: owned `~/.kiro/hooks/yaak.json` (`version: v1`, named triggers), pending when `chat.agentEngine` (flat or nested) in `~/.kiro/settings/cli.json` is set and not v3, workspace-trust note. `Kimi.swift`: `[[hooks]]` tables (event/command/timeout only) removed and appended as text in `~/.kimi-code/config.toml`, keys the user added to our tables (matcher) carried to the new ones; any other form of `hooks` (inline, dotted, quoted, `[hooks]`, `[[hooks.x]]`) refused after normalising keys. Normalizer: kiro → `claudeSchema`; zcode drops its temporary `transcript_path`; `kimiSchema` maps `tool_call_id`/`tool_output`/error object, PermissionRequest never awaiting, PermissionResult → inputAnswered, Interrupt/StopFailure → Stop, ContentPart[] prompt joined, SubagentStart/Stop keyed by agent name. Reducer: a Kimi Stop while an `Agent` tool call runs is the sub-agent's and does not end the turn. README, spec §3, Architecture.
- **Reason**: batch 3 of the harness rollout agreed with the user.
- **User feedback**: "1-6都做。还要做deepseek harness/zcode/kimi code/omp（ohmypi）" / "完整实现。" / "继续"
- **Process**: Kimi Code read from source (agent-core-v2 externalHooks: field whitelist, camelToSnake payload, notify-only PermissionRequest). ZCode from docs and Hindsight's installer (closed source). Kiro from docs; layout matches the user's existing adrafinil.json. Adversarial review found and fixed: Kimi prompt is a part array (title empty); Kimi sub-agents fire Stop/tool hooks under the parent session id (turn ended early); ZCode re-enabled a master switch the user had turned off and uninstall did not restore `{"hooks":{"enabled":false}}`; Kimi update dropped a user matcher; refusal missed `hooks.x =`, `"hooks" =`, `[ hooks ]`; ZCode non-array event value silently lost; Kiro nested engine key missed. `make test` (140 pass).
- **Result**: ZCode, Kiro CLI and Kimi Code installable; ZCode permission prompts answerable from the app.
- **Notes**: ZCode snapshots config per session (new sessions only); its PermissionRequest tool id is undocumented (synthetic-id fallback). Kiro V2 (agent-profile hooks) not supported; an unset `chat.agentEngine` is assumed v3. `KIMI_CODE_HOME` is not followed. Kimi has no last-message field (Stop carries none). Kimi sub-agent tool calls appear as the parent's (no agent id in payloads); an interrupt inside a sub-agent may still end the parent turn early. Text edits of config.toml: a UTF-8 BOM is lost (shared `Installer.read`), a multi-line string that looks like a header can cause a false refusal, never corruption.

## fix(telemetry): send to the organization's TelemetryDeck namespace

`d6f4d4a` | 2026-10-23

- **Changes**: ingest URL `https://nom.telemetrydeck.com/v2/namespace/com.yaakanban/` (was `/v2/`); `Content-Type: application/json; charset=utf-8`. docs/telemetry.md names the namespace and the free-plan indexing lag.
- **Reason**: TelemetryDeck's v2 docs ask organizations with a namespace to use the namespace endpoint (all organizations have one since July 2026); `/v2/` answers 200 even for a random App ID, so its 200 proves nothing.
- **User feedback**: dashboard showed 0 events; "test mode在哪" / "再查查文档核对一下".
- **Process**: via the dashboard (opencli): Test Mode is the "+ Test Mode" chip on Explore › Recent Events (not top left as the docs say); org namespace `com.yaakanban`; Namespace Status: unpaid orgs are processed round robin, "between once an hour and once a day", so 0 is expected for now. curl to the namespace endpoint → 200. `make test` 129 pass; debug bundle with temp HOME/YAAK_HOME sent a seeded day through the new URL.
- **Result**: events go to the namespace TelemetryDeck documents; arrival still to be seen once the free tier indexes them.
- **Notes**: real-time ingestion needs a paid plan. Ingest v3 exists (flat events, namespace required); v2 stays available.

## feat(integrations): add Qwen, Droid, Copilot and Gemini hooks

`b7cef5d` | 2026-10-23

- **Changes**: AgentKinds `qwen`, `droid`, `copilot`, `gemini` (names, resume `<cli> --resume`, tint, symbol; no bundled logos yet). `ClaudeCompatible.swift`: `QwenIntegration` (`~/.qwen/settings.json`, PermissionRequest awaited, pending on `disableAllHooks`), `GeminiIntegration` (`~/.gemini/settings.json`, ms timeouts, named `yaakanban`, `|| true`, pending on `hooksConfig.enabled=false` / `disabled`, folder-trust note), `DroidIntegration` (hooks.json → legacy hooks/hooks.json → settings.json `hooks`; per-event placement so a settings-only event is not hidden; emptied hooks file deleted; pending on `hooksDisabled`; folder-trust note). `Copilot.swift`: owned `~/.copilot/hooks/yaak.json`, camelCase events, `bash … || true`, `timeoutSec`. Normalizer: qwen/droid use `claudeSchema`; `geminiAsClaude` and `copilotAsClaude` rename into it (toolArgs JSON string parsed, toolResult resultType failure → PostToolUseFailure). yaak: approval for qwen (Claude decision format) and copilot (`{behavior, message}`); tool lookup reads `toolName`. `status(home:yaak:)` reports 需更新 when an installed config can no longer be planned (e.g. JSONC comments). README table, spec §3, Architecture.
- **Reason**: batch 2 of the harness rollout agreed with the user.
- **User feedback**: "1-6都做。还要做deepseek harness/zcode/kimi code/omp（ohmypi）" / "2按照你的推荐" / "完整实现。" / "继续"
- **Process**: Gemini and Qwen read from source (hookRegistry, hookRunner, settingsSchema, types.ts); Droid from binary strings (loadHooks merge `{...settings, ...hooksFile}`, `hooksDisabled`, events/payload); Copilot from earlier research (runtime is compressed native). Smoke: `yaak hook` for each agent under a temp HOME exits 0 in ~20 ms and spools. Adversarial review (temp HOMEs, 139 tests with its probes) found and fixed: Gemini turns exit 127 (missing yaak) into deny → `|| true`; status said installed when the plan throws on a commented settings file; Droid uninstall left `{}` hooks.json that would shadow the legacy file. `make test` (134 pass).
- **Result**: Qwen, Droid, Copilot and Gemini installable; Qwen and Copilot permission prompts answerable from the app.
- **Notes**: Known limits: a tool denied in the terminal (Copilot, also Claude) fires no post hook, so the card stays 需要输入 until the turn ends — clearing on the next PreToolUse would drop a parallel call's real request. Gemini/Droid interrupts emit no turn end (Droid: `idle_prompt` only, ignored within 1 s of the last event). Settings files with comments (JSONC, allowed by Gemini/Qwen/Droid) are refused. Copilot `disableAllHooks`/`disabledHooks` and `COPILOT_HOME` are not checked; Copilot payload field names and decision output are from the SDK types, not verified against the runtime.

## feat(telemetry): ship the TelemetryDeck App ID in Info.plist

`203e3c3` | 2026-10-23

- **Changes**: `Resources/Info.plist` `YaakTelemetryDeckAppID` = the YaaKanban app's TelemetryDeck App ID (`YAAK_TELEMETRYDECK_APP_ID` still overrides at bundle time). Test that the shipped plist holds a UUID App ID. docs/telemetry.md says where the ID lives.
- **Reason**: every `make app` / release build should ask and send without remembering an env var; the App ID is public (it ships in every bundle).
- **User feedback**: "帮我改代码，确保未来版本可以正常使用。做pr。"
- **Process**: before this, real ingest checked: debug bundle (App ID via env), temp HOME/YAAK_HOME, seeded yesterday: sent and marked `lastSent`; curl of the same signal shape to `nom.telemetrydeck.com/v2/` → 200 `OK`, malformed body → 422. `make test` 119 pass; ablation: blanking the plist ID fails the new test. `make app` bundle carries the ID; `yaak telemetry status` says configured.
- **Result**: release builds from the repo send to TelemetryDeck once the user opts in.
- **Notes**: the app does not check the ingest response (fire and forget, per spec); confirm arrivals in the TelemetryDeck dashboard (debug builds under Test Mode).

## feat(integrations): add hook authorization checks, Hermes and DeepSeek

`248ced6` | 2026-10-23

- **Changes**: `IntegrationStatus.needsAuthorization` + `pendingSteps(home:)`; Settings badge 待授权, steps, 重新检查; menu row; card warning; `AppModel.checkIntegrations()` on launch and every 60 s. Codex: `CodexTrust` recomputes the `/hooks` trust hash per handler and reads `[hooks.state."…"]` / `[features] hooks` from config.toml (untrusted/modified/disabled). Hermes: `HermesIntegration` edits `hooks:` in config.yaml line by line (`# yaakanban` tags; `hooks: {}` reopened and restored), consent from `shell-hooks-allowlist.json` or `hooks_auto_accept`; `hermesSchema` normalizer; resume `hermes --resume`. DeepSeek: `DeepSeekIntegration` writes `~/.dsh/yaakanban/hooks.json` + a local bundle (bridge + protocol deps at the installed dsh version), pending until a profile depends on it. `StableYaak` link `~/.local/share/yaakanban/bin/yaak` used by the app and by `yaak install` from the .app. Dry-run redacts secret-looking values. Spec §3, Architecture updated.
- **Reason**: support more harnesses and guide the user through each one's hook approval (Codex runs only hooks trusted in /hooks; Hermes asks per hook).
- **User feedback**: "需要加入对主流harness的hook支持…参考adrafinil，加入对不同harness的hook授权的引导，例如codex需要用户手动授权，需要适配并检测授权状态，引导用户授权。" / "1ds，第一批就要做…完整实现。"
- **Process**: Codex hash format read from codex-rs source and checked against its test fixtures (`sha256:c9ee…`, `sha256:9eef…`). Hermes consent and payloads read from hermes source. dsh verified end to end in an isolated HOME/DSH_HOME: `file:` bundle installs deps (`link:` does not); without the peer `dsh-hook-protocol` the entry silently does not activate; SessionStart/UserPromptSubmit fired with Claude-shaped payloads. Fixed while testing: Hermes strip settled `hooks:` before its event keys (now bottom-up); emptied file is deleted. Adversarial review (temp-HOME probes, Ruby YAML parse) found and fixed: quoted event key got a duplicate key (user hook lost); block-style item left `timeout:` behind (invalid YAML); CRLF refused; strip touched yaak items outside `hooks:`; `hooks:` as a list produced invalid YAML; loose `hooks_auto_accept` match; Codex `[features] hooks = false` reported installed; header with trailing comment misread; redaction missed Bearer, `x-api-key`, flow maps, block scalars, `--token X`, `export`, known key prefixes and over-masked `max_tokens`/`author`; any launched .app copy (build dir, DMG) took over the stable link (hooks exit 127 once it is gone); non-atomic link swap failed under concurrency. `IntegrationError.refused` replaces the misleading JSON message for non-JSON refusals. `make test` (127 pass).
- **Result**: batch 1 of 4 done; Hermes and DeepSeek installable; Codex/Hermes/dsh show 待授权 until approved.
- **Notes**: dsh changed from a managed block in the home cordis.patch.yml (applies to every profile, breaks profiles without the bridge) to a per-profile bundle. Hermes on_session_end goes into an existing list (YAML forbids duplicate keys), placed after another tool's `# <<<` closing marker so its rewrite leaves ours; if that tool reorders keys our item may follow a different key and status shows 需更新. The stable link is claimed only by copies in /Applications or ~/Applications (others only when the link is dead). dsh uninstall refuses while a profile depends on the bundle and prints the `dsh plugin --profile <p> remove yaakanban-dsh` command. Not handled: Codex inline `[hooks.state]` tables (Codex never writes them), CODEX_HOME. Existing installs pointing at the app bundle show 需更新 once and need Codex re-trust after reinstall. dsh has no CLI resume.

## feat(telemetry): send daily reports to TelemetryDeck instead of a Worker

`eb877fe` | 2026-10-23

- **Changes**: new `YaaCore/TelemetryDeck.swift`: `TelemetryDeckSignal` maps a `TelemetryReport` to one `Yaak.daily` signal (ingest v2 `https://nom.telemetrydeck.com/v2/`, body = array of signals, dates `yyyy-MM-dd'T'HH:mm:ssZ` UTC), payload as string tags (`Yaak.day`, `Yaak.integration.*`, `Yaak.setting.*` on/off, `Yaak.count.*` bucketed, `Yaak.figure.*`, TelemetryDeck's own version/OS/arch/language names), `clientUser` = SHA-256 of the install id. Reporter: App ID from `Info.plist` `YaakTelemetryDeckAppID` (defaults override, plus `YaakTelemetryIngestURL` for testing), one POST per tick for all due days, debug builds in test mode, 查看 shows the signal. `bundle.sh` reads `YAAK_TELEMETRYDECK_APP_ID`. `yaak telemetry status` says whether an App ID is configured. Removed `server/telemetry` (Worker, validator, fixture test). Spec §6 backend revised; docs/telemetry.md, Architecture updated; consent and settings text name TelemetryDeck.
- **Reason**: the user did not want to deploy and run a server.
- **User feedback**: "有没有那种在线注册了就能用的tmt，省事点，不想自己部署服务器" / "修复问题，并支持tmtdeck"
- **Process**: request format taken from TelemetryDeck's Swift SDK source (SignalManager/Signal.swift, commit 58f4362) instead of adding the SDK. `make test` 118 pass (server fixture test replaced by a signal test). End to end: release app, temp HOME/YAAK_HOME, App ID and ingest URL as launch arguments pointing at a local capture server: two due days arrived as one POST of two signals, counts bucketed, no raw install id; without an App ID nothing was sent; real defaults untouched.
- **Result**: telemetry needs only a TelemetryDeck App ID at bundle time.
- **Notes**: not yet sent to the real TelemetryDeck (no App ID). Counts are now buckets (payload values are strings in TelemetryDeck). The Worker is in history at 1415fb8 if self-hosting comes back.

## fix(telemetry): address the adversarial review of the telemetry branch

`1415fb8` | 2026-10-23

- **Changes**: day keys use a fixed Gregorian calendar in the local zone (`Telemetry.calendar`); `pending` only returns days within the last 7 calendar days (`Telemetry.day(_:minus:)`); `TelemetryLedger.update` takes an `flock` on `telemetry.json.lock`; `tick` notes, picks and marks sent in one locked update; reporter re-marks today after an off/on from `yaak`. Consent prompt runs from a Timer, menu `done` from `RunLoop.main.perform`, instead of GCD blocks. `yaak telemetry status` says DO_NOT_TRACK in a shell does not reach the app; `doctor` reports the ledger state. Validator: bucket allow-list, real calendar dates, `+` in versions; comment states names are pattern-checked. docs/telemetry.md wording for DNT and 查看.
- **Reason**: review findings: non-Gregorian system calendars produced keys like `2569-10-22` (all rejected, and `pending` stuck after switching back); a modal alert inside a main-queue block stalled every `@MainActor` Task (ingest, permission requests); days older than 10 were sent then refused; CLI/app lost updates could undo `off`.
- **User feedback**: "修复问题，并支持tmtdeck"
- **Process**: modal stall reproduced in a scratch app: modal from a GCD block ran 0 MainActor Tasks in 1.5 s, from a Timer or `RunLoop.perform` 15. Lock ablation: without `flock` 200 concurrent updates kept 33, with it 200. `make test` 118 pass; `npm test` 3 pass. End to end against local `wrangler dev`: yesterday sent (one D1 row), a 12-day-old day dropped unsent.
- **Result**: all high/medium findings fixed; low ones fixed except the westward-midnight edge (a day can be skipped; safe for privacy).
- **Notes**: alerts opened directly from SwiftUI button actions (AppModel rename etc.) are not inside a GCD block and were left as they are.

## feat(feedback): add opt-in daily telemetry and prefilled issue feedback

`440c4ee` | 2026-10-23

- **Changes**: spec §6 (feedback & telemetry decisions), §1 notes the only network traffic. YaaCore `Telemetry.swift`: `TelemetryEvent` (fixed counters, jump by terminal kind), `TelemetrySetting`, `TelemetryReport` (schema 1), `TelemetryFigures` (sessions/turns per agent from turns started that day), buckets, day keys, `DO_NOT_TRACK`, `TelemetryLedger` (`Paths.telemetry` = `telemetry.json`: consent, asked, install id, per-day counts, lastSent; read-modify-write). YaaIntegrations `Feedback.swift`: `Diagnostics` (versions, integration status, app listening, spool, db size, telemetry; no paths) and `Feedback.issueURL` (issue-form template + `diagnostics` field). App: `TelemetryReporter` (counts, tick sends each finished day once via ephemeral URLSession, preview, consent alert 3 s after first launch of a build with an endpoint), `FeedbackPrompt` (diagnostics shown, optional, then GitHub issue), menu 反馈…, settings 隐私与反馈 (toggle, 查看, 重置 id, 反馈…; replaces the About issue link). Counters in AppModel (jump, resume, approvals, rename, pin, spool replay), panel toggle, settings installs. `yaak doctor`, `yaak telemetry status|on|off`. `Info.plist` `YaakTelemetryEndpoint` (empty), `bundle.sh` sets it from `YAAK_TELEMETRY_ENDPOINT`. `.github/ISSUE_TEMPLATE` bug/feature forms. `docs/telemetry.md` lists every field. README, Architecture updated.
- **Reason**: understand usage anonymously and give users a feedback path, without breaking the local-first promise.
- **User feedback**: "需要研究给本项目加入tlememetry，匿名了解用户使用情况，还要加入反馈功能。" / "先做1-2阶段。1可以默认关闭 2网站/hbrwcask都 3自建 4要" / "在新的分支+新的工作树实现。"
- **Process**: `make test` (117 pass, +12). End to end: app built with `YAAK_TELEMETRY_ENDPOINT` pointing at a local `wrangler dev`, temp HOME/YAAK_HOME, ledger seeded with yesterday's counts → one row in local D1 with those counts, ledger `lastSent` = yesterday. `yaak doctor` / `telemetry status|on|off` and `DO_NOT_TRACK` refusal checked on a temp YAAK_HOME. Snapshots: menu shows 反馈…; settings section renders (endpoint-less build: toggle disabled, footer says so).
- **Result**: telemetry off and unavailable until a release is built with an endpoint; feedback works now.
- **Notes**: settings flags are as at send time, not per day. Consent asked once per `telemetry.json` (existing users see it on their first launch of a build with an endpoint). The feedback/consent dialogs (NSAlert accessory views) were not clicked through on screen. `fixture-report.json` ties the Swift report to the server validator; regenerate with `YAAK_UPDATE_FIXTURES=1 make test`.

## feat(telemetry): add the Worker that stores daily reports

`af5bf04` | 2026-10-23

- **Changes**: `server/telemetry`: Cloudflare Worker (`POST /v1/daily`), strict validator (`src/validate.js`: known fields only, UUID id, day within −2…+10 days, short version strings, bounded maps, bucket-shaped figures), D1 schema with one row per (install_id, day), README covering deploy, queries and free-tier notes. Node tests, including a fixture the Swift tests write.
- **Reason**: phase 2 of the telemetry plan; the user chose a self-hosted backend.
- **User feedback**: "先做1-2阶段。… 3自建，免费用量应该足够？ 4要"
- **Process**: `npm test` (3 pass); `wrangler@4.20.0 dev --local` + local D1: a valid report gives 204, a resend of the same day stays one row, an unknown field gives 400, GET gives 405.
- **Result**: ready to deploy; `database_id` in `wrangler.toml` is a placeholder.
- **Notes**: no IP stored; rate limiting is left to a Cloudflare WAF rule (README). Bump `schema` and update the validator and fixture together.

## feat(claude): keep a turn running while background agents are out

`c0314bc` | 2026-10-23

- **Changes**: Normalizer emits `.backgroundStart` on a main-agent `Agent`/`Task` PostToolUse whose response has `isAsync` + `agentId`, or a SendMessage with `resumedAgentId` (Claude Code only), and `.backgroundEnd` for each `<task-id>` in a `<task-notification>` prompt. `SessionState.backgroundTasks` (optional, old rows decode). `endTurn` with tasks out: stamps the turn's end once, ends main-agent tools, keeps `.running`, no `unreadSince`; a background agent's pending permission/question is kept. `StuckDetector`'s "nothing after turn end" rule skips such sessions unless the process is gone; silence applies even with a started sub-agent. SessionEnd clears them. Setting 等待背景 agent（测试）(on); off drops launches in `AppModel.ingest` and `forgetBackgroundTasks()` clears the held ones. Suite `ClaudeBackgroundAgents`. Spec updated.
- **Reason**: each background agent's result arrives as a new prompt; the main agent's reply to it fired Stop, so the card went 待验收 and notified done while other agents were still running.
- **User feedback**: "某个背景agent返回，主agent回复完毕的时候会提示done待审查，但实际上还在等其他agent结束" / "这个加入测试功能，支持claudecode背景agent探测，默认打开。"
- **Process**: history.sqlite (read-only): session c26ad093 turn 2 is a `<task-notification>` prompt whose reply says it is still waiting, yet ended 待验收. Live probe in this session: notification arrives as UserPromptSubmit mid-turn; `subagents` stayed empty for the async agent and its `tool_input` has no `run_in_background` (only the response's `isAsync`). Adversarial review found: exited process → stuck forever; held Stop wiped a sub-agent's permission; SubagentStart without SubagentStop disabled the silence fallback; resumed agents untracked. All fixed, each with a test that fails when its fix is removed (ablation). `make test` (115 pass), `make build`.
- **Result**: the session finishes only after the last background agent's notification turn stops.
- **Notes**: background Bash tasks are not tracked (dev servers may never report). A lost notification shows as stuck (silence), not as running forever. Known gaps: a held session is `.running`, so replayed old events are not dropped by the stale guard; a prompt typed while held shows running, not 待验收. Nested agents' own async launches are ignored (they notify their parent agent). A held Esc interrupt stays running until the agents report.

## feat(panel): show the leverage direction arrow on the panel

`aeada89` | 2026-10-22

- **Changes**: RecentFigures' unfolded branch puts the slim rail's direction arrow (up/level/down from `direction(trend)`) beside the 杠杆 caption; spec notes it.
- **Reason**: the expanded panel showed the curve but not the at-a-glance direction.
- **User feedback**: "需要给展开后的悬浮窗增加杠杆的趋势显示" / "趋势的意思是上中下箭头"
- **Result**: arrow at 9 pt bold in the direction tint; figure width and `RecentFigures.height` unchanged.
- **Notes**: placed by the caption, not the value, so a wide value (e.g. 12.3×) keeps its 70 pt column.

## fix(rail): flash slim cards like the full ones

`94e7bf3` | 2026-10-22

- **Changes**: the slim card used plain `.card`, so neither the waiting-on-you nor the review flash reached it; it now uses `sessionCard(_:hover:radius:stale:)` with radius 6 and `stale: false`. `SessionSurface`, `Flash` and `Stale` take the corner radius. Spec notes the slim rail flashes too.
- **Reason**: 56a5e4e said both rails flash; only the folded (non-slim) rail did.
- **User feedback**: "超窄版本还没有闪。"
- **Process**: `make test`; `make install`.
- **Result**: slim cards pulse in their status tint when the full card would.
- **Notes**: the blue left-alone wash stays off on slim cards (color is only an accent there); pass `stale: true` to change that.

## feat(panel): flash a finished turn left unreviewed at the Mac

`56a5e4e` | 2026-10-22

- **Changes**: `Attention.reviewFlashes(_:presentSince:now:after:)` (default `reviewFlashAfter` 10 min): a `.review` card flashes once `now - max(unreadSince, presentSince) >= after`, never while away. `AppModel.presentSince` (launch time, nil while `awaySince` is set, the absence's end in `endAway`). `SessionSurface` ticks and flashes `.review` cards with the existing `Flash` in the green tint (both the panel and the slim rail use it). Settings 会话提醒: toggle 待验收久未查看时闪烁 (on) + 1–60 min stepper; footer notes only time at the Mac counts. Test `unreviewedTurnFlashesAfterTenMinutesAtTheMac`. Spec updated.
- **Reason**: a finished turn sitting green was easy to overlook while working on something else.
- **User feedback**: "新加入一个功能，任务完成待验收之后，绿色如果很久没人点但人在电脑前工作（阈值10min）就开始闪动" / "功能设置里面可以关"
- **Process**: `make test` (105 pass); `make install`.
- **Result**: as above; opening the card (markRead clears `unreadSince`) stops it.
- **Notes**: "at the Mac" reuses the activity tracker's away (no input 2 min, sleep); the clock restarts on return rather than pausing, so a short absence resets it. Not watched on a live 10-minute wait.

## feat(panel): add a time axis under the leverage trend

`8971c8c` | 2026-10-22

- **Changes**: `TimeAxis` under the panel's `Sparkline`: round clock times (step from 5 min to 6 h, at most three, the first ≥ the line's first point, kept off its ends) at the same x as the curve, and 现在 at the right end; `Sparkline` takes the ticks' fractions and draws a faint vertical guide at each. `RecentFigures.ticks(end:span:slices:)` maps time to the line: its first point is one window after the report's start. The fade mask stays on the curve only, so labels on the left are not faded. Spec sentence extended.
- **Reason**: the curve had no sense of when.
- **User feedback**: "还需要在悬浮窗的杠杆graph的位置增加时间刻度"
- **Process**: `make build`, `make install`; `yaak snapshot` panel.png shows 16:00, 17:00, 现在 under the curve with guides.
- **Result**: as above.
- **Notes**: `Sparkline.endInset` (6) is shared by the curve and the axis; change both together. Labels use `.tertiary`, adaptive on glass.

## fix(panel): show a session only once it got its first message

`e8429f5` | 2026-10-22

- **Changes**: `SessionState.isUnstarted` (hooked, no turns, idle or ended). `AppModel.isLive` and `allSessions` skip such sessions, so they are on neither the boards nor the history list. Test `sessionCountsAsStartedFromItsFirstMessage`. Spec updated.
- **Reason**: SessionStart alone created a card; a `claude`/`pi` window closed without a message (or one whose SessionEnd never came) left a card with nothing in it for the retention period.
- **User feedback**: "目前在打开了某个cc或者pi进程新对话之后就会有item显示在yaak，需要等发出第一条消息之后才显示，否则对应对话退出之后会一直显示在yaak不会消失"
- **Process**: `make test` (104 pass); `make install`.
- **Result**: a new session appears on its first prompt (or tool / permission / question, which also count as activity); unused ones never appear.
- **Notes**: sessions known only from session files (not hooked) are unaffected. Resume keeps the session id, so a resumed session with past turns shows as before. Unstarted sessions are still stored, just not displayed.

## fix(rail): draw the slim track's light in the system tint only

`2eb0187` | 2026-10-22

- **Changes**: `SlimTrack`'s running light drops the fixed RGB core (#9ED6FF) and the shadow glow from 68402b4: a `status.tint` gradient, opaque from 40 % to 80 %, fading at its ends, clipped to the track; the track stays tint 0.22.
- **Reason**: the panel's colors adapt because they are system colors (`.blue`, `.primary`) inside the `NSGlassEffectView` (a4c1571), which picks light or dark for the backdrop; a fixed RGB does not follow it.
- **User feedback**: "我是说 原来颜色不是都做了自动适配吗 这个颜色咋没适配"
- **Process**: `make install`.
- **Result**: the slim track uses only adaptive colors, like the glyph and clock beside it.
- **Notes**: don't put fixed RGB in panel content; `Sparkline`'s greens and `BrandGlyph`'s dot are fixed too (brand colors) and won't shift with the glass.

## fix(rail): keep the slim track's light vivid on glass

`68402b4` | 2026-10-22

- **Changes**: `SlimTrack` while running: the track is tinted (blue 0.22) instead of grey; the light is opaque through its middle (blue → light-blue core #9ED6FF → blue, fading only at its ends), 24 pt, with a blue glow (shadow r 2.5); masked only at the track's ends so the glow is not cut at the sides.
- **Reason**: the light was mostly translucent blue, which on the panel's `NSGlassEffectView` mixed with the wallpaper and read as grey-blue.
- **User feedback**: "超窄模式，活动agent的蓝色条，颜色没有做玻璃背景适配"
- **Process**: `make install`; `yaak snapshot` (opaque background, not glass) shows the core and glow.
- **Result**: as above. Not checked on the live glass panel in-session.
- **Notes**: snapshots render without the glass surface, so glass-specific looks need a real screen check.

## feat(panel): chart the leverage trend, slim rail keeps leverage

`6f06cab` | 2026-10-22

- **Changes**: `ActivityReport` gains `activeBuckets` / `presentAgentBuckets` (per-slice parts of leverage) and `rollingLeverage(window:)`. `RecentFigures` (height 40→52) computes one report of 47 slices of window/12 and takes its rolling leverage as a 36-point trend; the figure is the trend's last point. Unfolded: leverage as a 24 pt rounded hero, a `Sparkline` (smooth eased curve, green gradient with glow, fill down to the edge, dashed 1× line, latest point marked, gaps bridged) between it and 今日工时. Folded rail: leverage and "今日 x时". Slim rail: 杠杆, the number, and an arrow (up ≥ +10 %, down ≤ −10 % against one window back). Slim header uses `BrandGlyph`, the logo's columns and dot drawn in the text color without the tile. Test `rollingLeverageEndsAtTheWindowsLeverage`. Spec revised.
- **Reason**: the slim header's logo had a dark tile; the user wanted leverage back in the slim rail and its trend in the panel.
- **User feedback**: "超窄状态，logo换成无背景的版本，大小要合适。另外，数据还要显示，只显示杠杆。另外，悬浮窗的数据请对杠杆显示趋势（曲线）"; on the first chart: "太丑了。这块重做，要漂亮，有设计张力。"; on the first slim figure: "这个超窄模式的数据显示没法用"
- **Process**: first chart (thin blue line beside the number, gaps broken) rejected; redone as the hero layout. Slim figure "1.8×" truncated to "…×" at 20 pt and a mini sparkline was an unreadable blob; replaced by number + arrow. `make test` 103 passed; checked via `yaak snapshot`.
- **Result**: as above.
- **Notes**: the trend report is cached like the others (minute-aligned end, 47 buckets key). Rolling points under 60 s of present time are nil.

## feat(panel): show leverage and today's hours, redo the slim rail

`31fc3be` | 2026-10-22

- **Changes**: panel figures (`RecentFigures`) are now two: leverage over the recent window and today's agent hours (今日工时), folded or not; `QuickFigures` loses its `compact` mode (menu popover only). Slim rail 22→28 pt wide (inset 4): each card is a plain `card` with `StatusGlyph`, `AgentLogo`, a 2.5 pt `SlimTrack` (a light runs down it while running, tint while loud, faint otherwise) and a short clock (42s/7m/2h/3d). `FloatingPanelController.hotZone` extends the folded panel across the snap margin to the usable area's docked edge (+1 pt); global + local `mouseMoved` monitors start a peek there, and `checkPeek` keeps the peek while the pointer is in it. Spec, settings copy, Architecture updated.
- **Reason**: an hour of summed agent time was not intuitive; the slim rail's solid color blocks looked rough and showed nothing; with an 8 pt margin a pointer pushed to the screen edge sat outside the window and never unfolded the rail.
- **User feedback**: "一个杠杆，一个今日工作时长（缩成四个字）"; "如果现在是贴边状态，窗体和屏幕边缘还有缝隙，这里无法触发展开"; "对于在工作的项目要有动态，且现在颜色是整块，视觉上很粗糙，颜色应该还是点缀，也要显示一点信息"
- **Process**: `make test` 102 passed; `yaak snapshot` checked rail-slim and panel renderings.
- **Result**: as above. The edge trigger was not exercised with a real pointer in-session.
- **Notes**: global `mouseMoved` monitors need no Accessibility permission; the handler returns at once unless folded and visible.

## fix(reducer): keep replayed events from reopening a finished turn

`6ba2103` | 2026-10-22

- **Changes**: `SessionReducer.reduce` ignores an event older than the last turn's `endedAt` when the session is idle/ended. `StuckDetector`: a hooked running/stuck session with nothing after its last turn ended (no running tools or subagents) goes back to idle (unread unless opened after it ended). Pin glyph is amber (#FFBF00). Tests `replayedEventDoesNotReopenFinishedTurn`, `runningWithNothingAfterTurnEndIsFinished`.
- **Reason**: a pi session ("查询Kimi K3.1新信息") finished at 11:48:00 and was opened at 11:48:02; when `make install` relaunched the app at 11:50:44 a spooled tool event from inside the turn (a hook that missed its 90 ms send deadline) was replayed and `resume()` set it to running with `lastEventAt` unchanged; 10 min later it was flagged stuck.
- **User feedback**: "这一条已经运行完了，但是还显示在运行"; "钉住的钉子需要显示为amber颜色"
- **Process**: traced via `sessions.json` (turn `endedAt` = `lastEventAt`, status stuck) and `activity` lanes (review 11:48:00 → running 11:50:45, one second after app start). `make test` 102 passed; after install the session is idle, reviewed.
- **Result**: late events no longer revive finished turns; already-revived sessions repair on the next tick.
- **Notes**: the dropped late event loses its tool row; acceptable. Why the hook missed its deadline (app main thread busy?) is not established.

## feat(board): pin sessions to the top and rename them

`8f8b7e8` | 2026-10-22

- **Changes**: `Preferences.pinned` (newest first, UserDefaults `pinnedSessions`); `Board.ordered(…, pinned:)` puts pinned sessions above every tier; `Board.keepsManualOrder`. `AppModel.togglePin`, `isPinned`, `rename` (NSAlert with a text field; empty clears); `remove` drops the pin. `SessionState.customName` wins in `title`. `MoveMenu(session:)`: 置顶/取消置顶, 上移/下移 only where manual order applies, 重命名…; now also in the rail's context menu; history list gets 重命名…. Card title shows `pin.fill` when pinned. Tests `pinnedSitAboveEveryStatus`, `customNameWinsTitle`. Spec revised.
- **Reason**: 置顶 only moved a card to the top of its own status tier, and since b4e5e83 finished tiers ignore manual order, so it did nothing visible; no way to name a session.
- **User feedback**: "悬浮窗菜单需要允许置顶，现在置顶没反应。另外还需要允许重命名session"
- **Process**: `make test` 100 passed; `make install`.
- **Result**: pinned cards stay on top regardless of status; renamed titles persist with the session JSON.
- **Notes**: the custom name is not written back to the agent's transcript (/rename stays separate).

## feat(board): order finished sessions by freshness

`b4e5e83` | 2026-10-22

- **Changes**: `Board.ordered` sorts the 待验收 and 已验收 tiers by `quietSince` (max of last event and `reviewedAt`, set on every click), newest first; manual drag order and start time now apply only to waiting and running tiers. Board tests use running sessions for start/manual order; new `finishedSessionsFreshestFirst`. Spec gains the ordering rule.
- **Reason**: finished cards sat in start order, so the one just finished or just looked at could be buried.
- **User feedback**: "排序需要改变。在待验收的项目里面应该根据最近点击（新鲜程度）来排序。"
- **Process**: `make test` 98 passed.
- **Result**: the freshest finished card is on top of its tier; clicking a card brings it to the top of 已验收.
- **Notes**: dragging within 待验收/已验收 no longer sticks (freshness wins); ties break by id.

## fix(panel): keep recent figures in the folded rail, drop the range label

`409136f` | 2026-10-22

- **Changes**: `RecentFigures` sits outside the header branch in `FloatingPanelView`, so it shows folded too: `compact` (工时, 杠杆) in the rail, an empty spacer of the same height in the slim rail. `QuickFigures` has a fixed `height` (40) and no `title`; the "近1时" label is gone. Spec revised.
- **Reason**: with the strip only in the unfolded panel, cards jumped down by its height whenever the rail peeked or unfolded.
- **User feedback**: "悬浮窗显示应在展开和折叠都有，避免item高度位置变化。另外，近1h可以去掉。"
- **Process**: `make test` 97 passed; rail, rail-wide and rail-slim snapshots show the first card at the same y.
- **Result**: cards stay put across fold, peek and slim.
- **Notes**: the window is still set in settings (tooltip names it).

## feat(metrics): show recent figures on the panel, open main from the menu

`2020c34` | 2026-10-22

- **Changes**: `QuickFigures` (agent 工时, 杠杆, 回复, 轮; one-bucket report) replaces the popover's three numbers; `TodayFigures` and new `RecentFigures` wrap it. Floating panel shows `RecentFigures` under its header (not in the folded rail); `Preferences.showRecentStats` (default on) and `recentMinutes` (15/30/60/120/240, default 60), set in 设置 › 悬浮窗. `MenuHeader`: logo, name with a chevron, counts and today's figures are one button to the main window. Overview headline 全员等你 → 回复速度 (median, P90 in note); bottleneck becomes the tile 全部停工, replacing the 回复延迟 tile; summary says how fast you reply. Menu snapshot 230×230. Spec revised.
- **Reason**: the user wants live recent stats at a glance, a one-click way from the popover to the main window, and found 全员等你 unclear.
- **User feedback**: "用户需要实时查看最近的统计，悬浮窗上（指任务悬浮窗顶部）要有最近1h的统计（时间窗口可调，统计显示可关闭）……首页"全员等你"请去掉 听不明白 换成别的。……菜单栏悬浮窗顶部区域（logo、数据区域）做成点击跳转到主界面。logo右侧要有主界面的小箭头。"
- **Process**: `make test` 97 passed; snapshots of panel, menu, dashboard checked by eye.
- **Result**: panel strip reads e.g. 近1时 22分 · 0.9× · 2分34秒 · 1 轮.
- **Notes**: the rolling window ends on the next whole minute and redraws every 30 s, so `AppModel.report`'s cache (keyed by range) holds between redraws. 回复速度 delta hidden when either period is partly rebuilt (no reply data there).

## feat(metrics): read the overview as you and your agents

`7c760f7` | 2026-10-21

- **Changes**: `ActivityReport` adds `agentTime` / `agentTimeAway` (running session-time, and the part while away, from the sweep), `leverage` ((agentTime − agentTimeAway) ÷ activeTime), `longestRun` (longest running segment), `turnsBySession`. `DashboardView`: headline is Agent 总工时, 杠杆, 全员等你, 完成轮数; new `Highlights` row (最卖力, 最长连跑, 最忙的时候, 你不在时) and `AgentMix` (军团构成: running time per agent kind); 平均同时在跑 moves to the tiles; summary sentence leads with your time vs the agents'; `slotLabel` shared by the chart readout and 最忙的时候. Spec revised.
- **Reason**: figures read as machine stats; the user wants to see how they and their agents did today.
- **User feedback**: "感觉指标还得再有趣一点，还可补一些数据，例如可以评估，agent总工作时长等。可以从用户角度思考，我希望知道，今天我和我的agent军团工作效率如何。"
- **Process**: `make test` 97 passed (new `agentHoursWhileAway`). Day snapshot checked by eye; week/month rendered, not inspected.
- **Result**: real data today: 20.4 h agent time over 9.6 h, 2.0×, 46 min while away.
- **Notes**: leverage away time is excluded from the numerator, so overnight runs don't inflate it; they show in 你不在时. Leverage delta is hidden against partly rebuilt periods (no away data there). Leverage ≈ average parallel × (running share of active time), so the two often read close. This commit also carries the peer session's `bef18a9` hash fill in the devlog.

## fix(board): say when reopen can only copy, and keep the rail sized under alerts

`bef18a9` | 2026-10-21

- **Changes** (the code landed in `081c74d`: a parallel session's commit picked up these staged files; `bef18a9` carries only this entry): `TerminalJumper.runsResume` (Wave block, Terminal, iTerm, Codex app). `AppModel.jump` gives `askReopen` a reason when the command can't be run: Wave token expired, Wave block unknown, or another terminal; the button then reads "切到<app>并复制". `FloatingPanelController` runs `fit` through `RunLoop.main.perform(inModes: [.common])` instead of `DispatchQueue.main.async`.
- **Reason**: (1) a Wave session with no block (resumed before `5740cec`) offered "重新打开", but `resume` could only copy the command and activate the Wave app that was already in front: no visible effect. (2) Clicking a card on a peeked rail opens the alert; the peek ends under it and SwiftUI re-lays out narrow, but `fit` sat on the main queue, which does not drain during `runModal`. The window stayed wide.
- **User feedback**: "点重新打开没反应。另外，如果侧边栏是折叠状态，点击之后的询问是否重新打开弹窗会导致侧边栏窗体仍然是宽状态，但内容已经是窄状态了。"
- **Process**: probe app with `NSAlert.runModal`: `DispatchQueue.main.async` did not run inside the modal, `RunLoop.main.perform(inModes: [.common])` did, and an NSView display link in `.common` kept ticking (the slide still animates). Wave DB has no trace of the closed block, so the old session's tab can't be recovered.
- **Result**: `make build` ok, `make test` 96 passed; the staged tree alone builds. Alert flow not checked by hand.
- **Notes**: Ghostty, WezTerm and editors now get "切到…并复制" too; their `resume` never ran the command either.

## fix(wave): trade the swap token in resumed Wave blocks

`5740cec` | 2026-10-21

- **Changes**: `WaveAdapter.resumeScript` runs `wsh token "$WAVETERM_SWAPTOKEN" zsh` and evals it before `"$SHELL" -ilc <resume>`.
- **Reason**: a `wsh run -c` block gets only `WAVETERM_SWAPTOKEN` (one-time, 5 min). Wave's ZDOTDIR/rcfile trade it for `WAVETERM_BLOCKID`/`TABID`/`JWT`, but `-ilc` reads the user's rc, so the resumed agent's hooks sent `terminal = {termProgram: waveterm}` only. `isWave` was false, the jump fell to `hostApp(...).activate()` on the already-front Wave: no visible effect.
- **User feedback**: "点了这条一点反应没有，其他waveterminal+cc是正常的。"
- **Process**: the dead card (artrix-media, `claude --resume` under `/bin/zsh -c` under wavesrv) had only `WAVETERM_SWAPTOKEN`/`VERSION`/`WSHBINDIR` in its env. Read Wave v0.14.5 `shellexec.StartLocalShellProc` / `makeSwapToken` / `wsh token`. Fake-`wsh` test under zsh and bash: good token exports reach the child shell; bad or empty token is a no-op.
- **Result**: `make build` ok, `make test` 91 passed. Sessions resumed before this fix stay without a block until resumed again.
- **Notes**: `wsh token` output for zsh is `export K='v'` lines (POSIX), so the type is fixed to zsh. The token is consumed on first use; nothing else in the block needs it.

## feat(metrics): lead the overview with figures and one chart

`081c74d` | 2026-10-21

- **Changes**:
  - `DashboardView` rebuilt. From the top: header with 日/周/月 picker and ‹ › navigation (`Periods`: calendar day, week or month), a summary sentence, four headline figures (活跃, 平均同时在跑, 全员等你, 完成轮数) with deltas, and a stacked bar chart (running in blue, waiting in red, away shaded, a dashed step line for the previous period's running, hover readout; for a month, hours per day). Then 按项目 bars, detail tiles with deltas, and 会话明细 swimlanes, folded with the busiest 10. The 7-day table and sparkline are gone.
  - `ActivityReport`: `waitingBuckets` (away excluded); buckets span the whole range, not just up to now; `sessionTotals` (running / waiting with away time taken out, busiest first).
  - New YaaCore `ActivityPeriod.swift`:
    - `Period` (day / week / month);
    - `Periods`: range, previous, previousSoFar, and wall-clock slot edges.
  - `AppModel.report(_:buckets:edges:)`: the slot count is part of the cache key.
  - Snapshots: `dashboard-week`, `dashboard-month`.
- **Reason**: dozens of swimlanes made the page too tall to read, and the numbers didn't say plainly how things went.
- **User feedback**: "效率显示要大改，现在泳道太长，几十条高度很高，没法看。数据也看不明白，不够直观。上来应该就是直观的内容，之后才是细项。" "对比的颗粒度，默认day，可选一周/一月。"
- **Process**: Snapshots of the day, week and month views were checked. Comparing against a period with nothing recorded showed "↑ 全部"; it now shows no delta. Adversarial review found:
  - Month reports were recomputed every redraw. Finished ranges now stay cached for 10 min, and `previousSoFar` is rounded to 10 min.
  - Elapsed seconds shifted the "same point" across a clock change. It is now days in plus the same clock time.
  - Equal-width buckets drifted off midnight and 3-hour marks. Calendar edges replaced them (`Periods.edges`, `compute(edges:)`), and the chart draws slots equal-width via `slotFraction`.
  - Day ticks were at +h hours. They now use `bySettingHour`.
  - Bottleneck, utilization and reply deltas were shown against a partly rebuilt period. They are now hidden when either side has rebuilt time.
- **Result**: `make test` 96 passed. New tests: `bucketsSpanTheWholeRange`, waiting buckets, session totals, and the `Periods_` suite (DST day / week / month edges, same clock time, month cap, explicit edges).
- **Notes**:
  - A running period is compared to the same point of the previous one: days in, same clock time.
  - Late in a long month, the comparison is capped at the previous month's end, so March 29–31 compare against all of February.
  - The chart ghost covers the full previous period, aligned by slot index.
  - A repeated DST hour is one longer slot.

## feat(metrics): add efficiency overview and an experimental slim rail

`3712467` | 2026-10-21

- **Changes**:
  - YaaCore `Activity` (rows diffed from session states: lane / reply / turn / tokens / focus / away), `ActivityReport` (pure sweep: swimlanes, parallelism, utilization, bottleneck, reply percentiles, throughput), `ActivityBackfill` (session turns → running lanes + turn rows before recording began). `Store`: `activity` and `meta` tables.
  - App: `DashboardView` (概览, default selection) with swimlanes, tiles, daily summary, week-over-week; menu shows 3 numbers. Away = 2 min without input, sleep, or app not running (heartbeat; `awaySince` persisted in meta).
  - Slim rail: `settings.slimRail` (设置 → 悬浮窗, experimental). Folded rail is 22 pt wide; each card is a status-color block at its full-card height.
- **Reason**: show the user's multi-session parallelism and response efficiency; history wanted for days before recording.
- **User feedback**: "增加对用户的回复效率等指标的跟踪…核心目标是让用户直观看到最近的多任务并行状态/效率"; "效率面板好像没有历史数据啊。最好能看到。"; "超窄侧边栏，实验性功能…只用色块显示状态，高度保持不变，只是宽度降低。"
- **Process**: adversarial review found: bucket loop could hang on non-integer spans (fixed: step by index, test over 3600.37… spans); reports recomputed on every redraw (now cached per range, ≤ every 5 s, whole-minute week ranges); token rows per scan (now buffered, flushed per minute); replies counted after an already-reviewed turn or a resume days later (now only from needsInput/review); lane left open when a session turns into a sub-agent; lanes of sessions past retention never closed (tick `syncLanes` with `AppModel.display`); willSleep set inside a Task (now synchronous + didWake); dashboard stuck on yesterday past midnight (day offset); session delete no longer drops its activity.
- **Result**: `make test` 90 passed. Snapshots of dashboard, rail, rail-slim checked.
- **Notes**: tokens exclude cacheRead. Rebuilt time has no waits/away: utilization and bottleneck only count from `recordedSince` (meta key); the dashboard notes the rebuilt part. One reply row and the 5.04M token row recorded before the fixes remain in today's data.

## fix(board): show an agent exit as done, not ended

`b504d2f` | 2026-10-21

- **Changes**:
  - `SessionState.display`: `.ended` status maps like `.idle` (done / review / ended-if-dismissed).
  - New `AppModel.display(_:)`: `.ended` for a top-level session that is no longer live (retention over, or dismissed). The main-window list and the detail header use it.
- **Reason**: since ec8f485 the cards of exited agents (12 within the last 24 h) were on the panel labelled 已结束. To the user, "ended" means the idle threshold ran out (adjustable, 24 h default), not that the agent exited.
- **User feedback**: "现在已结束的都显示出来了，啥情况？" "结束=idle阈值超时（阈值可调，默认24h）"
- **Result**: `make test` passes (75, adds `agentExitIsNotTheEndForTheUser`).
- **Notes**: `sessionEnd` still clears `unreadSince`, so an exited session shows as 已验收 (done), not 待验收.

## fix(wave): bound token lifetime and report failed resumes

`e47e0a8` | 2026-10-21

- **Changes**:
  - `dropsWaveToken(now:gone:)`: a session whose process died (`AppModel.isGone`) loses its JWT 24 h after its last event, like an ended one. Before, idle or stuck sessions with a dead pid kept it forever.
  - `AppModel.waveRunners(for:)`: tries the session's own token first, then other tokens in the same tab. Live sessions come before gone ones, newest first, with duplicates removed.
  - `WaveAdapter.resume`: tries each runner in turn on a background queue (`runWaiting`: 5 s bound, exit status 0). If none opens the block, it shows an alert saying the command was copied.
  - The no-token dialog wording no longer promises a tab switch (that needs the experimental tab-switching setting): 切到 Wave 并复制.
  - A needs-input session whose process died no longer sets `unreadSince`: no result came of it, so it fades on retention instead of waiting for review forever.
  - `tick`/`scan` timers run in `.common` run-loop modes, so they keep going while the reopen dialog is open.
  - spec §5: idle wording corrected (it still said "30 min").
- **Reason**: review of ec8f485 and 5228841:
  - (1, high) The token could live forever.
  - (2) The dialog promised a tab switch.
  - (3, 4) Donor or own tokens whose block was closed failed silently, the original symptom.
  - (5) Dead waits stayed as review indefinitely.
  - (7) The modal paused the timers.
- **Result**: `make test` passes (74).
- **Notes**: Not addressed (pre-existing or low):
  - Codex `/new` leaves the old idle card on a live pid.
  - A reused pid looks alive.
  - The reopen dialog also shows for unknown terminals and Codex threads, where 重新打开 raises and copies, or opens the thread.
  - The ec8f485 devlog line "Cursor, OpenCode never send SessionEnd" is imprecise: Cursor has `sessionEnd`, and OpenCode sends it on `session.deleted` only.

## fix(wave): resume with a token borrowed from the same tab

`5228841` | 2026-10-21

- **Changes**:
  - `AppModel.waveRunner(for:)`: the session's own Wave terminal if it has a JWT, else the newest session in the same `waveTabId` that has one.
  - `TerminalJumper.resume(_:wave:)` → `WaveAdapter.resume(..., runner:)`: `wsh run` uses the runner's JWT/block/tab env when the session's own JWT is gone. Tab switching still uses the session's own tab/block.
  - Reopen dialog: app logo as the icon (`BrandMark.image`, was the blank generic icon). With no token anywhere in the tab, the dialog says Wave's authorization expired and offers 切过去并复制 (raise the tab, copy the resume command).
- **Reason**: clicking 重新打开 on a Wave card only switched the tab. Every ended Wave session in history had `waveJWT = nil` (f600089 dropped it 60 s after a clean exit), so `WaveAdapter.run` returned at its JWT guard without a word.
- **User feedback**: "waveterm的恢复目前无效" "能打开对应tab 但是没有开新的terminal并启动cc" (screenshot: the reopen dialog with a blank icon).
- **Process**:
  - `history.sqlite`: 21 ended Wave sessions in the last day, all without a JWT. 20 have a session with a JWT in the same tab.
  - Every stored donor JWT was accepted by Wave (`wsh getmeta -b <block> view` → `"term"`).
- **Result**: `make test` passes. Not run end to end here: that would open a block in the user's Wave.
- **Notes**: new ended sessions keep their own JWT for 24 h (ec8f485), so borrowing mainly covers sessions from before that.

## fix(board): keep every finished session until its retention ends

`ec8f485` | 2026-10-21

- **Changes**:
  - Removed `interruptedAt`, `interruptGrace`, `AppModel.terminalQuit` (NSWorkspace didTerminate observer) and `TerminalJumper.bundleId(of:)`.
  - `isLive`: `ended` lingers like a reviewed idle card (`idleVisibleSeconds`, 24 h default) again. The a1e9ea5 rule is back: a card hides when a top-level session on the same pid started at or after its last event (`/clear`, `/new`).
  - `StuckDetector`: a dead process no longer ends an idle session. A needs-input session whose process died goes back to idle (the wait is dropped, `unreadSince` set). Running sessions with a dead pid still go `stuck` ("进程已退出").
  - `dropsWaveToken`: ended + (dismissed or 24 h quiet). The 60 s clean-exit grace is gone.
  - Clicking a gone session (ended, or pid dead) shows an NSAlert: 重新打开 (resume in original terminal) / 复制恢复命令 / 取消.
- **Reason**: f600089 review:
  - Codex, Cursor, OpenCode and unhooked Claude never send SessionEnd. A plain Ctrl-D became "interrupted" through the dead pid.
  - The Wave-crash rule depended on SessionEnd arriving before didTerminate, which was never established.
  - The user's model: a conversation stays in their head whether or not its process lives. Don't judge crashes; check the process only when clicked.
- **User feedback**: "无论对应进程是否被关掉，对应对话的记忆仍然活跃在用户心里面。进程在不在和yaak管理里面是否把它标记为ended没关系。" "不需要判断崩溃，只需要确认对应进程是否在就行。不在了但仍然idle就点击然后提示进程不在了是否重新打开。" The user chose: any SessionEnd is kept for 24 h like idle.
- **Process**:
  - Checked pi 1.x: `session_shutdown.reason` is `"quit"` for both Ctrl+D and SIGHUP, so the reason cannot separate a crash from an exit.
  - The 15:49 Wave crash sessions in `history.sqlite` were all `ended` by a clean SessionEnd.
- **Result**: `make test` passes (74). Today's crash cards are back on the panel (they are within 24 h).
- **Notes**: Stored rows with an `interruptedAt` key decode fine (unknown keys are ignored).

## fix(board): only interrupted sessions stay on the panel

`f600089` | 2026-10-21

- **Changes**:
  - New `SessionState.interruptedAt`. It is set in two cases:
    - `StuckDetector` sees an idle or needs-input session's process die without SessionEnd.
    - `AppModel.terminalQuit` (`NSWorkspace.didTerminateApplicationNotification`) sees the terminal app of a session that ended within `interruptGrace` (60 s) quit.
  - The reducer clears it on SessionEnd, and whenever the session leaves `ended`.
  - `isLive`: an ended card shows only when it is interrupted. The pid-superseded rule is removed.
  - Wave JWT for a clean exit: dropped after the 60 s grace, not 24 h.
  - `TerminalJumper.bundleId(of:)` and `termProgramIds` were factored out.
- **Reason**: a1e9ea5 showed every ended session (15 cards, mostly normal `/exit`), which the user did not want. A Wave crash makes agents send a clean SessionEnd on SIGHUP. What tells it apart is the terminal app quitting right after: sessions ended at 15:49:03–07, and Wave was back at 15:49:14.
- **User feedback**: "已结束的卡片现在会显示在悬浮窗 这是预期外的。"
- **Result**: `make test` passes (74).
- **Notes**:
  - Older sessions have no `interruptedAt`, so today's crash cards stay hidden. They can still be resumed from the main window.
  - Not verified live: that NSWorkspace posts didTerminate for a Wave crash or force quit (AppKit documents it for any app exit).


## feat(board): keep ended sessions and resume them in their terminal

`a1e9ea5` | 2026-10-21

- **Changes**:
  - `AppModel.isLive`: `ended` cards linger like reviewed idle ones (`idleVisibleSeconds`, 24 h default). They hide when they are sub-agents, or when a top-level session with the same `agentPid` started at or after their last event (`/clear`, `/new`).
  - Clicking a gone session (`AppModel.isGone`: ended, or pid dead) calls `TerminalJumper.resume`:
    - Wave: switch tab and run `wsh run --cwd <cwd> -c '"$SHELL" -ilc <resume>; exec "$SHELL" -il'` with the stored JWT.
    - Terminal/iTerm: new window via `osascript`.
    - Other or unknown terminal: raise it and copy `cd … && <resume>`.
    - Codex app with no terminal: open `codex://threads/<id>`.
  - `SessionState.resumeCommand`, per agent. Ids starting with `-` are refused.
  - The Wave JWT is now kept for ended sessions until the card is dismissed, or for `waveTokenTTL` (24 h) from the last event. Before, it was dropped as soon as the session ended. `tick` also strips aged-out tokens.
  - UI: resume labels, plus a new 复制恢复命令 menu item. spec §5 updated.
- **Reason**: a Wave crash SIGHUPs every agent. SessionEnd hooks fire, and `ended` used to hide the card at once, so the work could not be found.
- **User feedback**: "跑在waveterm的claudecode/pi等，在waveterm挂掉必须重启的时候，右侧悬浮窗任务都消失了……导致我无法找回我的工作". Chose: keep ended cards like idle with 24 h retention, and resume in the original terminal.
- **Process**:
  - DB showed 3 pi and 3 Claude sessions ended at 15:49:03–07, right after Wave restarted at 15:49:14.
  - Verified that a pre-restart JWT still authenticates (`wsh getmeta`). The JWT is long-lived and bound to a blockid; the signing key persists in Wave's DB.
  - `wsh run` lands in the token's tab. A non-login `-c` shell lacks `~/.npm-global/bin`, so `$SHELL -ilc` is used.
  - The adversarial review found five issues; four were fixed:
    - The pid-superseded check hid OpenCode sibling sessions; it now uses the last event and top-level sessions only.
    - The unknown-terminal fallback copied no resume command, and a Codex CLI session opened the Codex app.
    - Flag-like ids are now refused.
    - Clicks extended the JWT TTL.
- **Result**: `make test` passes (73).
  - Live Wave resume was only exercised with test commands (they spawned and closed blocks).
  - Terminal/iTerm AppleScript was not run.
- **Notes**:
  - The 6 sessions from today's crash already lost their JWT, so clicking them switches tab and copies the command.
  - Known trade-off: headless `claude -p` runs and normal `/exit` now also leave an 已结束 card for the retention period.
  - Resuming makes a new Wave block; the old block stays.

## fix(ui): repair the Codex logo path for CoreSVG

`5384ebf` | 2026-10-21

- **Changes**: rewrote the single path in `Resources/AgentIcons/codex.svg` with explicit separators between every number and arc flag. Same geometry, no code change.
- **Reason**: the monochrome Codex logo rendered as a broken blob. CoreSVG logged an error and mis-parsed the compact path (packed decimals like `1.223.123.123`, packed arc flags like `012.285`). The old colored asset hid this behind its white plate and gradient.
- **User feedback**: "之前做了logo统一，Codex Logo看起来不对劲。请修复"
- **Process**: rendered all five SVGs to PNG through `NSImage` (the app's loader). Before: Codex malformed and a CoreSVG error. After: correct cloud mark with the `>_` cutout and no CoreSVG error. The other four were unaffected.
- **Result**: `make app` passed.
- **Notes**: when adding lobe-icons SVGs, render them through NSImage first; CoreSVG is stricter than browsers on compact path syntax.

## style(ui): unify agent logos in white

`80a53e7` | 2026-10-21

- **Changes**: `AgentLogo` renders every SVG and fallback symbol in white; Claude and Codex use monochrome assets. Removed the Codex background plate and gradient while preserving its mark and terminal cutouts. Recorded the visual decision in `docs/spec.md`.
- **Reason**: agent logos mixed brand colors and inherited text colors across the UI.
- **User feedback**: "需要把Logo统一一下（不同agent的），都统一成白色。"
- **Process**: independent read-only review confirmed all five UI call sites use `AgentLogo` and checked the Codex alpha-mask pitfall. `git diff --check` passed.
- **Result**: `make app` passed; all five packaged SVGs match the source assets. Existing `Notifier.swift` Sendable warnings remain.
- **Notes**: no architecture change; no live app visual check or installation performed.

## fix(codex): open the thread on click; ignore the app's background calls

`108a666` | 2026-10-21

- **Changes**:
  - `TerminalJumper`: when the Codex agent's host app is the Codex desktop app (`com.openai.codex`), open `codex://threads/<session_id>` with that app instead of only activating it. Ids that are not hex/dash are never put in the URL. Codex in a terminal keeps the old path.
  - `Normalizer.isCodexBackground`: Codex hook events without `transcript_path` produce no events. `AppModel` deletes stored Codex sessions without a transcript path on load.
- **Reason**: clicking a Codex card only raised the window; the Codex app's own model calls (next-message suggestions and their safety check, "hyperpersonalized suggestions", memory consolidation in `~/.codex/memories_v2`) fire hooks and became cards.
- **User feedback**: "codex兼容性问题比较大，最大问题是点击无法自动跳转对应的对话…很多系统内部的 agent调用也会被视为一个新的thread" / "都修掉。已经存进历史的 6 条后台调用记录，要一起清掉"
- **Process**: read-only investigation of the Codex app bundle (`codex` URL scheme; `open-url` routes `codex://threads/<id>` to `localConversation`) and today's history: 6 of 8 Codex rows had no transcript path, rollout file or `session_index.jsonl` entry; both real threads had all three. Sub-agents already fold into the parent (their hooks carry the parent `session_id`). "Clarify task req…" in the screenshot is a real user thread whose first message was "1". New test `threadsWithoutRolloutAreIgnored` fails without the filter.
- **Result**: `make test` 72/72.
- **Notes**: The rule rests on 8 rows. `codex exec --ephemeral` runs would also be hidden. If a real thread's first SessionStart ever arrives without a path, only that event is lost. The deep link was not opened during investigation.

## feat(pi): session titles from /name or an auto title; ended cards show ended

`89084c8` | 2026-10-21

- **Changes**:
  - New `AgentEvent.Kind.titleChanged` (yaak schema event `title`) sets `peek.title`; handled like a snapshot, so it neither counts as activity nor revives a dismissed card.
  - pi extension: forwards `pi.getSessionName()` on `session_start` and every `session_info_changed`. On the first typed prompt of an unnamed session (not `/…`, not extension input), fires a non-awaited `ctx.modelRegistry.streamSimple` call on the session's model (no reasoning, 64 tokens, 30 s timeout) and `pi.setSessionName()`s the result unless the user named it meanwhile.
  - Settings › "pi 兼容性" › "自动生成会话标题", default on. Stored as the absence of `<YAAK_HOME>/pi-auto-title-off` (`Paths.piAutoTitleOff`) so the extension can read it; the extension resolves YAAK_HOME the same way `Paths` does.
  - `SessionState.display`: an idle session the user ended shows `.ended`, not `.done` ("已验收").
- **Reason**: pi 1.3.0 never names sessions itself (only `/name`, `--name`, `setSessionName`); our extension also never forwarded the name, so cards fell back to the first prompt. Ending a finished card cleared `unreadSince` and so read as reviewed.
- **User feedback**: "pi里面现在似乎不会自动拿到标题…" → "1和2都做，2放到设置里面关于pi的兼容性可选项。默认开。" / "如果是待验收状态，点了x之后（悬浮窗）依然会回到已验收而不是结束状态"
- **Process**: checked pi's session-manager/agent-session source (setSessionName emits session_info_changed to extensions; session_info is buffered until the file is first flushed). Ran the generated extension under bun with a stubbed pi/ctx and temp HOME/YAAK_HOME: one model call, `/name x` skipped, quotes and trailing 。 stripped, `title` event spooled; with the off file no call. New tests `piNameBecomesTitleWithoutCountingAsActivity`, `endedFinishedSessionShowsEndedNotReviewed`.
- **Result**: `make test` 71/71. Needs `yaak install --agent pi` (or 更新 in settings) to take effect; not run against a real pi model.
- **Notes**: The title call runs alongside the first turn and is billed to the user's pi provider. Existing named sessions get their title on the next session_start. The toggle is read at each session's first prompt, so it applies without reinstalling.

## fix(hooks): bound hook time, bind approvals to the shown request, keep Codex indexes

`a75c263` | 2026-10-21

- **Changes**:
  - Hook deadline: `yaak hook` reads stdin via `UnixSocket.readAll` (poll, 60 ms from process start, 16 MiB cap) instead of `readDataToEndOfFile`, and `UnixSocket.send` takes a `deadline` (90 ms for hooks) enforced per write via SO_SNDTIMEO. Missed sends are spooled. The server now drops lines without a trailing newline, so a line cut off at the deadline is never both ingested and spooled.
  - Approvals: `AppModel.decide` requires `requestId`; the panel buttons pass the id of the request they show. Before, a nil id skipped the check, so a button rendered for request A could approve a newer request B.
  - Codex: `ClaudeShapedHooks.edit(keepIndexes:)`. On Codex install, surplus entries of ours are re-pointed at the current yaak rather than dropped, and groups that were already empty stay. Dropping them shifted the index of every later hook, breaking Codex index-keyed trust. Uninstall still removes ours.
- **Reason**: housekeeping audit (gpt-6-astra, high) findings: hooks could block an agent indefinitely; panel approval not bound to a request; Codex reinstall could shift indexes.
- **User feedback**: "用gpt-6-astra（high）审计当前代码实现，做housekeeping…" / "按照建议修复"
- **Process**: new tests `sendGivesUpAtDeadline`, `readAllStopsAtDeadlineAndLimit`, `serverIgnoresUnterminatedLine`, `codexReinstallNeverDropsEntries`; the last fails on the old `JSONHooks.swift` (baseline). Real binary with stdin left open: exits 0 in 66 ms and spools (temp `YAAK_HOME`). Independent review found the cut-off-newline double delivery, fixed here.
- **Result**: `make test` 69/69. Not installed or checked live.
- **Notes**: Known trade-offs: parsing/encoding a large payload after the read is outside the budget; events that miss the deadline while the app is slow are only replayed on next app start; re-pointed duplicate Codex entries still fire twice. Remaining audit items (spool delete-before-persist, swallowed SQLite errors, unchecked Int conversions, etc.) are not addressed.

## feat(board): drop project groups; hand-set height sticks; width changes keep the top

`4c6fd08` | 2026-10-21

- **Changes**:
  - Board: `Board.ordered` replaces `Board.groups` and `BoardGroup`. Order is status tier, then manual order, then start time. There is no project clustering and no group header, and every card shows its project name. Context-menu moves step card by card.
  - Height: dragging the resize grip sets `panelListHeight` (new key `panelListHeightManual`). The panel then keeps that height whatever the content, and the list scrolls. Letting go at the minimum clears it, and the list follows its content again.
  - Position: a width change (unfolding the rail, the width grip) keeps the panel's top edge. Before, the panel re-centred on its middle as the cards rewrapped, so they moved up or down.
- **Reason**: "去掉项目分组概念。另外，高度需要优先保持用户手动调整后的，除非用户手动拉到最低才回到自动" / "横向展开的时候item的高度位置不变化"
- **Result**: `make test` 65/65. Installed. Not checked live.

## fix(panel): height follows the content both ways, growing about its middle

`65b00d3` | 2026-10-20

- **Changes**:
  - The list grows whenever its content is taller than the height set by hand. Before, it grew only within 2 s of a new card or sub-agent id appearing. It shrinks with the content as before.
  - Content-driven height changes keep the panel's middle still, so it grows up and down at once. Snapped to the top or bottom of the screen, it keeps that edge.
  - Dragging the resize grip or folding the list (header chevron) holds the top edge for 0.6 s (`PanelRoom.holdTop`).
- **Reason**: "随着新的任务派发出来，悬浮窗的高度不会自己增加，而是会把多出来的内容折叠进去……任务已经减少的时候自动降低高度……上下两边同时增长的"
- **Process**: A new session often gets its content (reply, tool, sub-agents) after the 2 s window had closed. Then the list stayed at the old height with the new card under the fade.
- **Result**: `make test` 66/66. Installed. Not checked live with real sessions arriving.

## feat(board): one priority-ordered list; project runs get a header line, not a box

`d486a42` | 2026-10-20

- **Changes**:
  - `Board.groups` orders every card by status tier first: needs you / stuck, then to review, then running, then reviewed.
    - Inside a tier, one project's cards sit together.
    - A project that ends a tier opens the next, so its cards stay adjacent across the boundary.
    - Groups are now runs of consecutive cards. A project can have runs in several tiers, with ids of the form `dir#first-card`.
  - `BoardList` is one flat list. A run of two or more cards gets a `GroupHeader` (folder, name, count, hairline) above it, with no background box. Every card has the same width.
  - Status tiers have no headers of their own: card colours already tell them apart.
- **Reason**: "现在的分组在UI上面会让所有的卡片都比其他部分组的要窄一点……目前的优先级顺序又一定要保证的". The user chose a status-first order with project clustering and no status headers.
- **Process**: Before, a group ranked by its most urgent card dragged its reviewed cards above other projects' cards waiting for review. Checked with `yaak snapshot` (folded rail).
- **Result**: `make test` 66/66 (new `strictPriorityAcrossProjects`).

## fix(panel): Liquid Glass surface that adapts to what is behind it

`a4c1571` | 2026-10-20

- **Changes**:
  - On macOS 26 and later the floating panel sits on `NSGlassEffectView`. The SwiftUI content is its `contentView`, so the glass picks light or dark for the content to suit the backdrop.
  - The fixed colour wash from a328e83 is removed.
  - Before 26, the `.popover` blur with the white hairline stays.
  - `HoverView` is now a plain view that holds the surface. The content goes in `content`, which clips during slides.
- **Reason**: "我感觉解决方案不能是只靠拉深背景颜色实现啊。还是得自适应。" "别的app咋做到自适应的？" System surfaces adapt through the material. They never sample the screen.
- **Process**:
  - Sampling the screen behind the panel would need the Screen Recording permission, and the user turned that down.
  - Not checked by eye: screencapture has no permission here, and `yaak snapshot` draws no backdrop.
- **Result**: `make test` 65/65. Installed.

## feat(cards): opening a reviewed session restarts its blue clock

`cfce1ef` | 2026-10-20

- **Changes**:
  - `SessionState.reviewedAt` is set each time the user opens a session (click, jump, "标记已验收").
  - `quietSince`, the later of the last event and the last look, is what blue tint and retention now count from. Opening a blue card clears it, and it turns blue again only after "开始变蓝" has passed once more.
  - The settings footer says the clock restarts on each look.
- **Reason**: "验收很久没看变蓝的效果，需要加上，如果用户这次点进去了，重置计时器（这相当于用户明确看了但是没有继续给反馈）。"
- **Process**: `markRead` used to stop at the first look, since it only cleared `unreadSince`. Now every look is recorded.
- **Result**: `make test` 65/65 (new `lookingAgainRestartsTheBlueClock`). Installed.

## fix(panel): readable over light backgrounds

`a328e83` | 2026-10-20

- **Changes**:
  - The floating panel lays its own window colour over the blur: 60% in Dark, 55% in Light. It follows appearance changes.
  - The hairline edge is dark in Light mode. It was always white.
- **Reason**: "浅色背景效果很差 需要优化". Over a white wallpaper the bare `.popover` material in Dark mode turned mid grey. White titles were low contrast, and secondary text, card fills and edges nearly vanished.
- **Process**: A screen capture over a temporary white window failed: screencapture had no screen-recording permission here. `yaak snapshot` draws without the behind-window blur. Not checked by eye.
- **Result**: `make test` 64/64. Installed.

## fix(settings): retention as a segmented control

`5068953` | 2026-10-20

- **Changes**: "已验收会话保留" shows 4 / 8 / 12 / 24 hours as a segmented control instead of a pop-up menu.
- **Reason**: "做成平铺选择器 不要下啦菜单。"
- **Process**: Checked in a snapshot of a temporarily taller Settings window, then restored the size.
- **Result**: `make test` 64/64. Installed.

## feat(settings): retention picks from 4/8/12/24 hours, default 24

`65fddf0` | 2026-10-20

- **Changes**:
  - "已验收会话保留" is now a menu with 4, 8, 12 and 24 hours instead of a 30-minute stepper. The default goes from 8 h to 24 h.
  - A stored value from the old stepper snaps to the nearest choice on launch.
  - Shortening the retention pulls "开始变蓝" below it if needed.
- **Reason**: "已验收提醒保留，只可选4h/8h/12h/24h，默认24h"
- **Result**: `make test` 64/64. Installed.

## feat(settings): card reminder thresholds (flash, blue tint, retention)

`d966ec0` | 2026-10-20

- **Changes**:
  - New "会话提醒" section in Settings:
    - "已验收会话保留", moved from "悬浮窗": how long reviewed sessions stay on the board, and so when they count as ended there.
    - "需要输入时闪烁": an on/off toggle, plus "开始闪烁" from 5 to 600 s (default 30).
    - "看过未跟进的会话变蓝": an on/off toggle, plus "开始变蓝" from 1 min up to the retention time minus 1 (default 10 min). "最蓝" shows the resulting peak.
  - `Attention.flashes` and `Attention.staleness` take the threshold as a parameter. It defaults to the old constant.
  - The card's one-second timeline runs only when the matching reminder is on.
- **Reason**: "需要让我们之前加入的，几个小时没看的对话变蓝（渐变）的功能做设置项，允许调整阈值。包括item判定为不活跃（结束）的阈值等。"
- **Process**:
  - Other time thresholds: "卡住阈值" was already a setting. The 60 s sub-agent linger stays internal.
  - Checked the section in a snapshot of a temporarily taller Settings window, then restored the size.
- **Result**: `make test` 64/64 (new `thresholdsFollowTheSettings`).

## fix(panel): fold the peek at once on leaving; folded sub-agents fill their card

`977f718` | 2026-10-20

- **Changes**:
  - Peek: the panel folds as soon as the pointer leaves, with no 0.15 s dwell and no 4 pt margin.
    - `HoverView` now reports exits, and the exit runs the check directly. The 50 ms poll still catches exits that the event misses.
    - The check waits while a slide is running or a mouse button is held.
  - Folded sub-agents now use the full card's `SubagentSlots` metrics: 16 pt rows, 4 pt gaps, 6 pt padding. Every sub-agent is listed, with no "+N" cap.
- **Reason**: "展开状态，鼠标离开悬浮窗收起的时候不要有延迟，直接收起。" "现在在折叠状态有subagent的时候，还是有一行空行。"
- **Process**: The folded block was shorter than the full card's block, and the full card's block sets the card height. A card with no reply had nothing to take up the difference, so a blank line showed under the project. Checked with a temporary snapshot of cards with 1 and 3 sub-agents and no reply, then removed it.
- **Result**: `make test` 63/63. Snapshot: no gap under the project row. The instant fold was not checked with real pointer moves.

## feat(panel): grow for new cards; fade the overflow; sub-agents in folded cards

`53bfeeb` | 2026-10-20

- **Changes**:
  - When a new card or sub-agent appears, the list grows past the height set by hand for 2 s, so the new card shows whole. The cap is still the screen's room and 1400 pt. Growth comes from the list's measured height, so it happens after the card is laid out.
  - When the list is taller than the panel, its bottom 28 pt fades out. The fade goes away once the list is scrolled to the end. The list's bottom is tracked with `frame(in: .scrollView)`.
  - Folded cards show sub-agents under the tool line: status and name, at most 5 rows, then "+N 个子 agent". This covers child sessions (pi) and hook-reported sub-agents (Claude Code). The block is a single `FitStack` row, so it either shows whole or not at all.
- **Reason**: "对于新增任务的情况，需要确保悬浮窗高度自动调整，不要出现折叠" "悬浮窗高度低于实际内容高度的情况下，底部overflow需要有渐变遮罩" "subagent现在在折叠状态没有显示，需要显示。"
- **Process**:
  - Temporary snapshot views: a panel with a 330 pt room, and folded cards with 2 and 5 hook sub-agents built through `SessionReducer`. Both were removed afterwards.
  - Showing 3 rows left an empty gap, because the card keeps the full card's height, which lists every sub-agent. Raised to 5.
- **Result**: `make test` 63/63. The fade and the folded sub-agents were checked in snapshots. The growth on a new card was not seen live.

## feat(cards): flash when input waits unclicked; blue tint on reviewed turns left alone

`3ec371e` | 2026-10-20

- **Changes**:
  - Folded rail: no list-height grip. The bottom margin is 8 pt, the same as the sides and the gap between cards. The height is still set in the unfolded panel.
  - A session waiting on the user (`.needsInput`) flashes, with a pulsing red fill and edge, once it has waited 30 s without its card being clicked.
    - `SessionState.needsInputSince` records when it started waiting (set in `SessionReducer.apply`, cleared when it moves on).
    - `AppModel.acknowledged` records the last click on each card. A click after it started waiting stops the flash.
  - A reviewed, finished turn with nothing after it (`.done`) turns blue from 10 min after its last event. The tint is strongest halfway between 10 min and the "reviewed cards stay" setting (8 h by default, so at 4 h 5 min), then fades back to gray by the time the card leaves the board. The curve is a sine ramp each way, so the tint shows soon after it starts.
  - Logic in `YaaCore.Attention` (`flashes`, `staleness`), drawn by a `sessionCard` modifier. Only waiting and done cards tick (once a second).
- **Reason**: "折叠状态底部不应该有高度调整把手。应该左右下三边等宽。" "对于需要输入的状态，如果30s内没点击，请闪烁提醒。" "对于turn结束、验收了但是没有后续运行的turn，在10min后颜色稍微给一点蓝色……到（10min与……8h）中间的时间到达最蓝，此后颜色慢慢变回原来的灰色。"
- **Process**:
  - A temporary offscreen view of reviewed cards at 5, 60, 150, 245 and 400 min, plus a card waiting 60 s.
  - With smoothstep, the 60 min card was still almost gray. Switched to a sine ramp.
  - Removed the temporary view afterwards.
- **Result**: `make test` 63/63 (new `AttentionTests`: the flash threshold and click, the waiting time cleared on resume, the blue curve's zero points and peak).

## fix(rail): fill folded cards to the bottom; tighter rail margins

`07dde05` | 2026-10-20

- **Changes**:
  - Folded cards show the latest reply (or what the session needs, or why it is stuck) as a row of its own. It takes at least one line and grows by whole lines into the room left. The rows are status, title, tool, reply, project and numbers. `FitStack` keeps the rows that fit whole and shares the last few points out between the gaps (at most 3 pt each), so no blank line is left at the bottom. The live line no longer repeats the reply.
  - Rail margins: sides 8 pt, the same as the gap between cards. The bottom grip is 10 pt instead of 14. The card's inner padding is 8 by 7 instead of 10, and row spacing is 2.
  - Snapshots can force the rail folded (`PanelRoom.snapshotFolded`) even when the user pinned it open.
- **Reason**: "折叠状态底下又有空行了。解决。" "折叠状态，左右下的边框可以再窄一点，左右可以对齐卡与卡之间间距。另外卡内的margin可以稍微小一点点，这样最后一行还能放东西。"
- **Process**:
  - A first try spread the leftover height freely between the rows, and the gaps grew large. Capped at 3 pt.
  - Offscreen snapshots of the folded rail.
- **Result**: `make test` 60/60.

## fix(panel): narrow panel layout; folded cards without gaps or overflow

`49accb8` | 2026-10-20

- **Changes**:
  - At a small width the board header drops the "YaaKanban" name instead of pushing the buttons out of the window. Tool and token counts no longer wrap ("233.3 / M").
  - Folded cards lay out through `FitStack`, a column that shows its rows top down while they fit and leaves out the rest whole. The rows are status, title, live line, project and numbers. So the project and numbers sit right under the status with no gap, and nothing is cut in half at the bottom. The numbers fall back to tokens only, or nothing, when the rail is too narrow. The title keeps its two lines.
  - Folded cards have the full card's 10 pt padding, not 8, so both states have the same border.
- **Reason**: "小宽度窗口变形" "折叠状态仍然有空行" "折叠模式下和展开模式下的左右边框宽度不一致，以展开模式下的边框宽度为准" "这排版太紧张了，有溢出"
- **Process**:
  - Logged `FitStack`'s row sizes against the height it is offered. Rows are kept only while whole.
  - Offscreen snapshots at width 300, both states.
- **Result**: `make test` 60/60.

## feat(panel): adjustable width; folded cards show tool name and numbers

`b4862e8` | 2026-10-20

- **Changes**:
  - Drag the floating panel's side edge to set its unfolded width, from 300 to 720 pt (default 340, saved as `panelWidth`). The edge is the one away from the docked side: the left edge when docked right, otherwise the right edge. While dragging, the window follows at once instead of sliding. The folded rail stays 120 pt, and its cards measure their height at the current full width.
  - A folded card's tool line shows only the tool's name (blue while it runs), without its arguments.
  - The space at the bottom of a folded card, there because the full card is taller, now holds the project (unless the group header names it), plus the tool-call and token counts when they fit beside it.
- **Reason**: "展开宽度允许调节。" "另外现在折叠之后每个block底下都空一行，这里可以放点啥" "工具调用行，只显示工具名称，不要显示细节（折叠状态）"
- **Process**:
  - Dragged the left edge of a panel docked right with CGEvent: 340 to 420 to 500 and back to 340. The right edge stayed put, and the panel folded back to 120 pt each time.
  - Offscreen snapshots of both states.
- **Result**: `make test` 60/60.

## style(card): status glyph in the title row

`b0d8850` | 2026-10-20

- **Changes**: The session card's status glyph (now 20 pt) sits in the title row instead of a 26 pt column of its own. The rows under the title (agent, status, reply, tool) and the sub-agent box use the card's full width, so there is no empty strip down the left side.
- **Reason**: "这块导致block左边有空白。怎么调整一下让视觉更紧凑？", about the glyph column.
- **Process**: Offscreen snapshot of the floating panel.
- **Result**: `make test` 60/60.

## tweak(panel): faster fold and unfold

`5593138` | 2026-10-20

- **Changes**: The slide takes 0.14 s instead of 0.2 s, with a quintic ease-out instead of cubic, so it covers most of the distance at once and then settles. Hover opens the panel after 0.03 s instead of 0.08 s, and it folds 0.15 s after the pointer leaves instead of 0.3 s.
- **Reason**: "现在打开关闭动画有点拖沓。速度更快、ease in（前面快后面慢）、延迟降低。"
- **Result**: `make test` 60/60.

## fix(panel): keep hover and clicks through the unfold slide; tidy folded cards

`0c35656` | 2026-10-20

- **Changes**:
  - Fold and unfold no longer animate the window frame. The window takes the union of both shapes at once, and the visible panel (the blur view, now inside a clear root view) slides within it, driven by a display link with an ease-out curve over 0.2 s. At the end, the window settles to the final frame. The SwiftUI content keeps its final size and position on screen during the slide, so it never re-lays out, and the moving edge only uncovers or covers it.
  - Peek checks use where the panel is drawn, not the window frame.
  - The panel's tracking area is added once (`.inVisibleRect` follows resizes), so a resize no longer reports a new entry.
  - Review cards no longer have a "去查看" button, because clicking the card does the same thing. The button is also gone from the expanded card.
  - In folded cards, a running tool shows the same spinner (or check or cross) as the full card, through a shared `ToolGlyph`. The title takes at most two lines, and the status line under it one.
- **Reason**: "1现在待验收不要显示去查看按钮，点击本身就是查看 2折叠状态，对于bash等命令，显示和展开状态一样的loading圈。3标题最多两行，标题下只给一行。4展开的时候hover状态会掉导致无法点击，需要确保连续。"
- **Process**:
  - Logged the panel's pointer enter and exit and the cards' SwiftUI hover while moving the pointer in with CGEvent.
  - Before the fix, the panel reported an exit about 70 ms into the slide and a new entry about 180 ms later, with hover false in between. The new part of a resized window stays blank for a few frames, and the pointer falls through it.
  - After the fix, hover stayed true through the whole slide with the pointer moving.
  - Offscreen snapshots of the folded and unfolded panel: card heights still match.
  - Temporary logging removed.
- **Result**: `make test` 60/60.

## fix(panel): header pushed off the top when folding; live status in folded cards

`52b713f` | 2026-10-20

- **Changes**:
  - The panel's root frame now has `minHeight: 0` and clips. Before, content taller than the window, for a moment mid-resize, grew the root frame, and the hosting view centered it, so the header went above the window top.
  - BoardList remembers each card's full-panel height across folding. A folded card has its height from the first frame instead of growing into it. Until a height is known, it is capped.
  - A snap waits until a fold or unfold slide finishes. When the slide ends, the window settles on the last size the content asked for.
  - Folded cards show live status under a two-line title: the running tool, what it needs, why it may be stuck, or the last reply, in as many lines as fit.
  - The board header is one line high (`fixedSize` title and counts), the same height as the folded header. The title used to wrap next to the pin button, which moved every card down when unfolding.
- **Reason**: "折叠后items的高度会往上（偶尔）并导致看不到顶上的logo/按钮。另外，折叠状态在下方还是要提供实时状态信息。"
- **Process**:
  - Toggled fold and unfold seven times through Accessibility. The window kept its height (591), and the header button stayed 10 pt below the window top.
  - Offscreen snapshots of both states. The cards line up, and the folded ones show the tool or the reply.
- **Result**: `make test` 60/60.

## refactor(panel): fold the panel itself instead of swapping in a rail view

`6b62c9e` | 2026-10-20

- **Changes**:
  - Folded, the panel no longer swaps to a separate rail view with its own blocks. `FloatingPanelView` stays the same view with the same list, groups and cards, and only its width changes (120 pt folded, 340 unfolded). Unfolded it is exactly the normal floating panel, plus the pin or fold button while docked.
  - Folded, each card is a `NarrowSessionCard`: status, agent, clock, and as much of the title as fits. Its height is the full card's, measured off a hidden copy laid out at the full width. So every card keeps its height and position, and unfolding only widens the panel. Group headers drop the logos and drag handle. The panel header becomes `RailHeader` (mark and unfold button) at the same height.
  - The content is laid out at the target width and anchored to the docked side, and the window edge slides over it.
  - Removed `RailBlock` and the old `SidebarRail`.
- **Reason**: "需要完全是同一个窗体的内部状态切换……只做横向的宽度展开确保每一个agent item的高度在两个不同的窗体状态下是相同的" and "感觉现在展开状态的ui有变化，这是预期外的". The previous version had its own wide layout, so the unfolded panel no longer looked like the normal panel.
- **Process**:
  - Offscreen snapshots of the folded and unfolded panel. Every card starts at the same y and has the same height in both states.
  - Pressed pin and fold through Accessibility, and the live window switched between 120 and 340 pt with the right edge fixed.
  - `@Entry` needs the SwiftUI macro plugin, which the Command Line Tools lack, so the environment key is written out by hand.
- **Result**: `make test` 60/60.

## feat(panel): hover to unfold the sidebar, sliding edge

`fa6d3e3` | 2026-10-20

- **Changes**:
  - Hovering the folded rail for 80 ms unfolds it into the full panel. It folds back 0.3 s after the pointer leaves, or while a mouse button is down. While unfolded this way the header shows a pin button that keeps it open (`sidebarExpanded`). Pinned, the button is the usual fold chevron.
  - The pointer is caught by an `NSTrackingArea` with `.activeAlways` on the panel's background view, because SwiftUI hover only tracks while the app is active. Leaving is polled every 50 ms against the window frame, since the window changes size under the pointer.
  - Unfolding and folding no longer crossfade two views. The content switches at once, anchored to the side being revealed, and the window edge slides over 0.2 s (`NSAnimationContext`, ease-out). The panel takes clicks from the first frame. Moves made by the slide are not treated as drags.
  - The rail's logo and unfold button share one row.
- **Reason**: "鼠标hover自动展开悬浮窗。另外，现有logo/展开按钮放到一行，现在两行占空间。" and "需要直接展开，流畅的展开动画，而不是两个窗体切换，导致过程要卡顿一会等待展开好才能点击。"
- **Process**:
  - Hovering did nothing at first: SwiftUI `onHover` does not fire for an inactive app's panel. Switched to the tracking area.
  - Sampled the window frame every 10 ms. The edge moves step by step, starts about 0.15 s after the pointer enters, and is fully open by about 0.35 s. A temporary file log showed the extra delay after the dwell was building the panel (about 50 ms).
  - A brush past the rail does not unfold it. Pin and fold work. The left edge works the same way. Dragging off the edge gives the panel, and dropping back at the edge gives the rail.
- **Result**: `make test` 60/60.

## feat(panel): fold into a sidebar rail when snapped to a side

`6be589e` | 2026-10-20

- **Changes**:
  - When the floating panel is snapped to the left or right edge, it folds into a 112 pt rail (`SidebarRail`). The rail shows the logo, an unfold button, and one block per session in board order. A block shows the status mark, agent logo, sub-agent count, a two-line title, the project and the clock. Tapping a block jumps to the session; hovering shows its detail. Folded is the default.
  - The unfold button (or the context menu) sets `sidebarExpanded`. The setting persists, so the full panel stays open at the edge until the fold button in its header is clicked. That button only shows while docked. Dragging the panel off the edge always gives the normal panel.
  - The controller tracks the dock edge (`PanelRoom.dock`) and updates it only after a move settles. It waits while the mouse button is still down, so the panel does not fold under the pointer. `fit` keeps the docked side in place when the width changes. `snap` also pulls a panel dropped past a side back against that side, which docks it.
- **Reason**: "加入横向折叠功能（收纳到侧边，变成侧边栏，例如右侧），每个agent以块状显示，有一定宽度。靠左边/右边吸附，默认折叠。除非点击展开才会常驻展开。"
- **Process**:
  - The live panel was already at the right edge and came up as the rail. Clicking unfold and fold switched between 340 and 112 pt with the right edge fixed. The same worked at the left edge with the left edge fixed. Moving the rail to mid-screen gave the full panel.
  - A panel dropped partly past the right edge was pulled back but not docked, because only the vertical position was clamped. `snap` now clamps the horizontal position as well.
  - Checked an offscreen snapshot of the rail.
- **Result**: `make test` 60/60.

## feat(settings): logo header, styled rows, about section

`e63f5b2` | 2026-10-20

- **Changes**:
  - The settings window opens with the logo, name, version and a one-line pitch.
  - Each agent row shows its logo and a colored status capsule (已安装 / 需更新 / 未安装 / 未检测到) with small buttons. The other rows have System Settings style icon tiles. The opacity slider shows a percentage, and the hotkey is shown as a keycap. Notes moved to section footers.
  - New 关于 section: version, license, source link, issue link, copyright. Login item moved to 通用. The window is 500×640.
- **Reason**: "设置页面太丑，需要优化。顶上要加入logo。需要关于信息。"
- **Process**: Checked an offscreen snapshot of the window.
- **Result**: `make test` 60/60.

## feat(menu): logo menu-bar icon, small control popover, 8 h finished-session window

`51f3e43` | 2026-10-20

- **Changes**:
  - The menu-bar icon is the logo's three bars, drawn as a template. A dot under the short bar appears while something runs; it is red, orange or green for needs-input, stuck or to-review, next to the count.
  - The popover is a 230 pt control menu: the name, a one-line summary, show or hide the floating panel (⌥⌘K), main window, settings, quit. The session list is gone from it. Opening a window closes the popover first.
  - Finished sessions stay on the boards for 8 hours by default (was 30 min). The settings stepper now goes up to 24 h in 30-min steps and shows hours.
- **Reason**: "顶栏图标也要换。点击图标之后显示一个小窗口就行，现在窗口太大，只用来toggle悬浮窗、设置、主页等。" and "现在默认结束时间似乎太短。设置为8小时。"
- **Process**: Rendered the icon variants offscreen to check them. Clicked the status item and the popover opened at 230×178. 主界面 opened the main window, and the panel toggle flipped `showPanel` 1→0→1. The user had never set `idleVisibleMinutes`, so the new default applies.
- **Result**: `make test` 60/60.

## feat(panel): show sub-agents in their parent's card

`b3089e2` | 2026-10-20

- **Changes**:
  - `SessionState.parentId`. pi runs each sub-agent as a session of its own, and its transcript header names the parent (`parentSession`). The app reads that line once per session (`SubagentLink`) and links the two.
  - A sub-agent whose parent is on the board does not get its own card. It shows as one line in a strip under the parent's card: status, name, the current tool or last reply, and the time. Claude's in-process sub-agents (`subagents`) show there too. A child's permission buttons stay under its row.
  - Children have no review state and no "done" notification. They stay visible for 60 s after finishing, and tapping one jumps to the parent.
- **Reason**: "现在subagent会和主agent并行显示（pi），需要显示到主agent的subagent槽位（下方，缩略显示subagent详情，只用一行）" and "subagent被遮挡".
- **Process**: The live pi sub-agent (`…/run-0/session.jsonl`, spawned by pi-subagents) linked to its parent after install. A snapshot showed the row under the parent card. The first layout let the name crowd out the detail and the time; the name is now capped at 120 pt and the time never shrinks.
- **Result**: `make test` 60/60.

## docs: open-source under GPL-3.0 with a README

`c46c75d` | 2026-10-20

- **Changes**: Added `LICENSE` (GPL-3.0) and `README.md`, covering features, build and install, hook locations, and the attribution for the agent icons.
- **Reason**: "帮我放到gihub，开源。检查是否有敏感信息。" The license (GPL-3.0) and keeping the devlog as is were the user's choices.
- **Process**: Scanned every commit's diff for keys, tokens, JWTs, private keys, private IPs, home paths and emails. None found. The only `secret` is a test fixture string. Personal mentions left by choice: one other project name and quotes of the user's requests in the devlog.
- **Result**: `make test` 58/58.

## fix(claude): end failed tool calls; flag outdated hook installs

`b9315ee` | 2026-10-20

- **Changes**:
  - Claude's hooks now include `PostToolUseFailure`. The normalizer already handled it, but it was never installed.
  - As a fallback, the transcript tally collects the ids of tool results it sees (byte search, last 100). The app then ends any tool still running after 10 s whose result is already there. The end is stamped at the session's last event time, so it does not count as new activity.
  - Integrations report `.outdated` when installing again would change the config. Settings shows "需更新" with an "更新" button.
- **Reason**: "claudecode，提示bash运行了14分钟，但实际上bash已经完毕。"
- **Process**: The stuck session had three Bash calls marked running, and all three had a `tool_result` with `Exit code 1` in the transcript. Failed calls fire only `PostToolUseFailure`, which `~/.claude/settings.json` did not have. After the fix, the session went from stuck back to running with no running tools.
- **Result**: `make test` 58/58.
- **Notes**: Existing installs need the "更新" click (the real `~/.claude/settings.json` was not edited by us).

## feat(panel): end sessions from the panel; keep the panel on screen

`42186ef` | 2026-10-20

- **Changes**:
  - Each card has a ✕ ("结束") button, also in the context menu. It sets `SessionState.dismissedAt`, which hides the session from the panel and the menu, clears its review mark, and leaves it out of badges, counts and notifications. It stays in the main window's history, where "恢复到悬浮窗" brings it back.
  - A dismissed session comes back by itself only if it needs the user: a new prompt, a question, or a jump from idle to running. Finishing the turn it was in does not bring it back.
  - The panel window is always kept inside the screen's usable area: fit() and snapping clamp it vertically. The list gives way to the room left on the screen (PanelRoom, updated on move, screen change and screen-parameter change).
- **Reason**: "需要每个条目有按钮点击结束（不再出现在悬浮窗里面）" "靠边吸附的时候，如果靠下吸附，窗体变高，下面会被遮挡".
- **Process**: The panel was found with its bottom 161 pt below the built-in display. Nothing kept the frame on screen, and the list (up to 1400 pt) could outgrow the screen. A ✕ click on a live card removed it, and the panel shrank with its bottom edge unchanged.
- **Result**: `make test` 56/56.

## fix(jump): find the host app by process ancestry; raise Cursor's window

`e7f9928` | 2026-10-20

- **Changes**:
  - The jump walks up from the agent pid to the first regular app, and falls back to TERM_PROGRAM.
  - For an editor (Cursor, VS Code, Windsurf, Zed), it activates the app and raises a window through Accessibility. Cursor's own agent gets the "Cursor Agents" window first; other agents get the window whose title has the project.
- **Reason**: "cursor无法打开。" A Cursor agent runs in Cursor's extension host and has no TERM_PROGRAM, so the jump only copied the cwd.
- **Process**: The pid ancestry of the live Cursor session resolves to Cursor.app. A first try opened the project folder with Cursor; that made a new editor window ("artrix-reach — Cursor") instead of focusing the Agents window, so it was replaced by the window raise, verified with an AX probe.
- **Result**: `make test` 54/54.
- **Notes**: An editor's built-in terminal reports TERM_PROGRAM=vscode even under Cursor; ancestry fixes that too.

## fix(ui): single review button, darker vertical logo gradient

`6038a33` | 2026-10-20

- **Changes**:
  - Review cards and the detail banner have one "去查看" button. Jumping already marks the turn reviewed, so the separate "验收" button was the same action. The context menu keeps "标记已验收" for marking without jumping.
  - Logo background: vertical gradient, dark at top to lighter at bottom (#08090B to #262A31). The dot is #10B981 to #4ADE80, top to bottom.
- **Reason**: Round 5 feedback.
- **User feedback**: "App logo，深色渐变从上到下（上深下浅）。颜色再深一点。绿点也要渐变，上深下浅。" "验收的时候，应该只有一个"去查看"按钮" "绿色渐变顶上太深。"
- **Result**: `make test` 54/54.

## feat(ui): tap to jump, resizable panel, live replies, usage stats

`f4f8cf9` | 2026-10-20

- **Changes**:
  - Card tap jumps to the agent; a chevron (or the context menu) expands it. Same in the menu popover.
  - The panel list height is set by dragging a bottom grip (`panelListHeight`, 120–1400). The grip is an AppKit view so the drag does not move the window. Header buttons open the main window and settings: a notification goes to `WindowOpener` in the menu-bar label, which has `openWindow` / `openSettings`.
  - Card rows: title / agent, project, status, stats / the agent's latest text this turn / the running tool. The prompt moved into the expanded view, and a new prompt clears the previous turn's reply.
  - `TranscriptTally` reads Claude and Codex transcripts incrementally on a background queue. It collects tokens (input, output, cache read/write, context; Codex also gives the context window), tool calls by name, and the latest assistant text. Shown as a badge on cards and a grid in the expanded card and detail view.
  - Wave jump: looks up the tab that holds the agent's block now, and re-reads the DB and tab bar on each retry. The loose window match is only used after exact matching has had all its tries.
  - Logo: A2 graphite with a green dot, the dot under column 3 and flush with column 1's bottom.
- **Reason**: Round 4 feedback.
- **User feedback**:
  - "agent条目默认点击后打开对应agent而不是展开…悬浮窗高度允许调整…第三行显示agent的任何回复。第四行才是工具调用…显示工具效用/token数量的统计"
  - "悬浮窗要允许打开主界面/设置界面"
  - "wave新建tab的时候点击查看agent会有tab对应问题，需要每次重新读取"
- **Process**:
  - Claude: message usage is repeated on every content-block line, so it is deduped by message id.
  - Codex: `token_count` totals are cumulative, and `input_tokens` includes cached tokens.
  - Benchmark: generic `Data.contains` took 31 s on a 100 MB transcript. memmem takes 0.74 s with identical totals (14 MB Codex: 0.19 s).
  - The panel buttons were tested by pressing them through System Events: the main and settings windows open.
- **Result**: `make test` 54/54.
- **Notes**: Wave's tab DOM carries no tab id, so window and tab matching still depends on the tab names in the DB.

## fix(ui): steady panel height, status-first order, brand header

`c9b03c1` | 2026-10-20

- **Changes**:
  - The panel content is top-aligned in a host pinned to all edges. SwiftUI reports the natural height, and the window follows it on the next runloop turn. It used to be sized by `intrinsicContentSize`.
  - A running card's detail line stays one line: the latest tool (finished or not), instead of switching to a two-line recap between tools.
  - The board is ordered by status tier first: needs input / stuck, then review, then running, then reviewed. Manual or start order applies only inside a tier. A group sits in the tier of its most urgent session.
  - The header shows the YaaKanban mark (`Resources/Brand/logo.svg`) and name. Five logo drafts were offered, and option A is a placeholder until the user picks one.
- **Reason**: Round 3 feedback.
- **User feedback**: "悬浮窗显示不对劲，上下会跳动，顶上空间一会大一会小。另外，需要先按照运行状态排序，优先排列待验收，然后是运行中，然后已验收。" and "悬浮窗左上角放YaaKanban的名字和Logo，Logo帮我重新画一个，给我一些选项。"
- **Process**: Sampled the window frame with CGWindowList every 100 ms.
  - Before: the top edge stayed fixed while the height swung 478 → 447 → 464 within seconds.
  - After: steady at 528 for 12 s.
- **Result**: `make test` 51/51.
- **Notes**: When NSHostingView is taller than its content for a moment, it centers that content. Every height change the window had not caught up with yet showed up as a moving gap at the top.

## feat(ui): titles, project groups, manual order, logos, Wave tab jump

`39e0a7f` | 2026-10-20

- **Changes**:
  - Card titles are the agent's own short title: Claude `custom-title`/`ai-title` from the transcript, Codex `thread_name` from `session_index.jsonl`. Falls back to the first line of the first prompt, then the project.
  - Sessions are grouped by the directory they started in (`projectDir`, so a `cd` does not move them).
  - Board order is start time, not recent activity. Drag a card or a group header to reorder, or use the context menu (上移/下移/置顶). The order is kept in `manualOrder`.
  - Real agent logos (SVG from @lobehub/icons-static-svg 1.95.1) are bundled in `Resources/AgentIcons`.
  - Wave jump presses the tab through Accessibility. Wave's tab bar is Electron DOM, exposed after `AXManualAccessibility`; tabs answer AXPress. The window is matched by tab names from Wave's DB. This replaces the Cmd+N keystroke hack and is now on by default.
  - The app is signed with the Apple Development identity when one exists, so the Accessibility grant survives rebuilds.
  - Floating panel: the content is pinned to the top only and the window follows its height. Previously the content was also pinned to the bottom, so collapsing could not shrink the window and expanding centered the content, which shifted its top.
- **Reason**: User feedback: the folder name is not enough to identify a session, multiple agents per project should be grouped, the order should be start order and allow manual sorting, real logos, collapse broken, top misaligned on expand, and Wave jump did not switch tabs.
- **Process**: Confirmed AXPress on Wave 0.14.5 switches the active tab (checked `activetabid` in the DB, then switched back). Tab text ends with private-use icon glyphs, which are stripped before matching. Panel window measured via CGWindowList: collapsed h=78 and expanded h=524, same top y.
- **Result**: `make test` 50/50.
- **Notes**: `wsh` 0.14.5 has no tab focus command (PR #3333 still open). Without the Accessibility permission, the jump only activates Wave.

## feat(ui): redesign panel and add review state

`99e0956` | 2026-10-20

- **Changes**:
  - A finished turn is now "待验收" (`unreadSince`). It stays in the panel, turns the menu-bar icon green with a count, keeps the Wave badge on and plays a sound. It is cleared by 验收, by jumping to the terminal, or by the next prompt.
  - Sessions started before hooks were installed now show their last prompt, reply and recap, read from the transcript tail (`TranscriptPeek`).
  - Bug fix: Claude's AskUserQuestion was treated as a command approval. It now becomes a question, the hook no longer blocks for it, and the generic "needs your permission" notice no longer overwrites the question text.
  - UI: the floating panel is borderless, rounded and vibrant, with no traffic lights. It sizes itself to its content and can be collapsed. Cards have animated status glyphs, pills and hover feedback. The menu and detail page were restyled to match.
- **Reason**: User feedback: the UI was ugly, a mystery task showed no content, a finished turn should ask for review, and a question was shown as a permission request.
- **Process**: Tests were written for the review state, transcript parsing and the AskUserQuestion flow. Verified with `yaak snapshot` using live sessions.
- **Result**: `make test` 46/46.
- **Notes**: The snapshot command cannot render vibrancy or the sidebar, so the real panel background was not captured.

## fix: address adversarial review findings

`57f0bdb` | 2026-10-20

- **Changes**:
  - Hook commands shell-quote the yaak path.
  - Claude-shaped installers update our entry in place, so Codex index trust survives a reinstall.
  - Installers write through symlinks and back up file contents.
  - Permission replies carry a per-request token, so a stale timer cannot expire a newer request, and notification Allow/Deny checks the request id.
  - Resolved permission banners are withdrawn. Truncated or multi-line commands show their full text and get no Allow action in the banner.
  - Parallel same-name tools no longer clear a pending permission; Claude's id-less PermissionRequest adopts the matching PreToolUse id.
  - Interrupts end the turn: `idle_prompt` or a newer idle session file goes to idle.
  - Only permission/elicitation notifications count as needs-input.
  - `yaak hook` trims strings to 8 KB.
  - The accept loop survives ECONNABORTED/EMFILE.
  - `JSONValue.string` no longer traps on huge numbers.
  - The Wave JWT is dropped from history once a session ends.
  - Also covers `cf56a8c` (precipitation doc, macOS Swift pitfalls).
- **Reason**: An adversarial review by an uninvolved agent (AGENTS.md) reported 11 findings. Three were high severity: a path with `'` made hooks exit 2, which blocks Claude; a stale notification could approve a different command; Esc left sessions "running", causing false stuck alerts.
- **Process**: A regression test was written first for each core/installer finding (11 new). End to end: a 6 MB PostToolUse payload through the built `yaak` with a temp `YAAK_HOME` was spooled at 9 KB, exit 0.
- **Result**: `make test` 38/38.
- **Notes**: Not changed: the approval timeout stays capped at 25 s by the hook (Claude hook timeout is 30 s); the setting's range already stops there.

## feat(app): add menu bar app, floating panel, notifications, Wave jump

`5183c4b` | 2026-10-20

- **Changes**: YaaKanban app: `AppModel` (socket server, spool drain, 10 s stuck tick, 5 s Claude session scan, SQLite history), MenuBarExtra with tinted icon + count, floating NSPanel (⌥⌘K, edge snap, opacity), main window with active/history + search/filter + session detail, Settings (installers, thresholds, Wave tab switching, login item). Notifications with Allow/Deny actions, suppressed while Wave is frontmost. Wave jump via `wsh badge` + activate; opt-in Cmd+N tab switch. Stuck silence rule now only applies to hooked sessions. Debug `yaak snapshot <dir>` renders all windows offscreen.
- **Reason**: Spec §4–§5 UI and alerts.
- **Process**: No screen-recording permission, so UI was verified through the snapshot command: panel, menu, settings and main-window detail render with live data (blocking PermissionRequest showed Allow/Deny buttons; real Claude sessions found by the scanner).
- **Result**: `make test` 27/27. Permission hook falls back after 20 s with exit 0 and no output.
- **Notes**: `cacheDisplay` skips the window background and vibrancy, so snapshots paint `windowBackgroundColor` explicitly and the NavigationSplitView sidebar still renders blank there. Naming a type `Settings` shadows the SwiftUI scene; renamed to `Preferences`.

## feat(integrations): add agent installers and yaak CLI

`7d725a7` | 2026-10-20

- **Changes**: YaaIntegrations: Claude/Codex (Claude-shaped hooks.json), Cursor hooks.json, OpenCode + pi plugin files; idempotent plan/apply with `.yaak.bak` backups and `--dry-run`. CLI `yaak hook|install|uninstall|status`; permission hook blocks up to 25 s for an app decision (Claude, OpenCode), spools when the app is down. Snapshot events no longer count as activity for hooked sessions.
- **Reason**: Spec §3 transport and installer safety.
- **Process**: Temp-HOME tests for every installer. Plugins checked by stripping TS types (node 22) + `node --check`, then driven with a fake pi object end to end into the spool.
- **Result**: `make test` 26/26. pi event order verified (prompt → tool_start → tool_end → turn_end).
- **Notes**: `FileManager.homeDirectoryForCurrentUser` ignores `$HOME`; a dry-run under a fake HOME read the real settings.json (no write). All home lookups now go through `Paths.home`. Concurrent `spawn` in plugins reordered events; plugins now chain sends and stamp `ts`. `unref()` on the child let node exit before the chain drained, so it was removed.

## feat(core): add event model, reducer, stuck detection, wire, store

`5c7406b` | 2026-10-20

- **Changes**: Scaffold SwiftPM package (YaaCore, YaaIntegrations, yaak, YaaKanban), AGENTS.md from artrix-skills `9f9d782`, spec, Makefile. YaaCore: JSONValue, models, normalizers (Claude/Codex schema, Cursor, yaak plugin schema), SessionReducer + Alerts, StuckDetector, Unix socket client/server + spool, SQLite Store.
- **Reason**: Foundation for the cross-agent monitor agreed in the grilling session (see `docs/spec.md`).
- **User feedback**: "快速写个程序，用来监控各个harness下的任务情况…和我用grilling对齐。" Then "agents.md用artrixskills的。然后开干，做好工作流。"
- **Process**: Hook schemas verified from local installs: Claude settings.json, Codex binary strings (PreToolUse/PermissionRequest/…; `tool_use_id`, `last_assistant_message`), OpenCode plugin SDK 1.2.10 types, pi 1.3.0 extension docs. CLT lacks a default Swift Testing path; Makefile passes `-F` + rpath.
- **Result**: `make test` 19/19 pass.
- **Notes**: Synthetic tool ids must be process-stable (FNV-1a), since pre/post hooks run in separate `yaak` processes. A research sub-agent accidentally ran `adrafinil install-hooks` (no `--help` support) and rewrote Adrafinil entries in the user's agent configs; files verified valid, user informed.
