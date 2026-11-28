import AppKit
import Foundation
import YaaCore

/// Brings the user back to where a session runs. One adapter per terminal; fallback copies context.
@MainActor
struct TerminalJumper {
    static let waveBundleId = "dev.commandline.waveterm"
    static let tabbyBundleId = "org.tabby"
    static let codexBundleId = "com.openai.codex"
    static let antigravityBundleId = "com.google.antigravity"
    static let antigravityIDEBundleId = "com.google.antigravity-ide"
    let settings: Preferences

    enum Outcome { case activated(String), copied }

    @discardableResult
    func jump(to s: SessionState) -> Outcome {
        // The alert comes up once the click has returned (see `runLater`), and the jump goes ahead
        // once it is answered.
        if needsAccessibility(s), shouldAsk {
            Self.askedThisLaunch = true
            explainAccessibility { jump(to: s) }
            return .activated("")
        }
        if s.isAntigravityApp, let app = Self.antigravityRunningApp(for: s) {
            if Self.isEditor(app) {
                app.activate()
                EditorWindows.raise(pid: app.processIdentifier, project: s.projectName, agentsFirst: false)
            } else {
                app.bringForward()
                if AXIsProcessTrusted() {
                    AntigravityAdapter(pid: app.processIdentifier, conversationId: s.sessionId, project: s.projectName).selectConversation()
                }
            }
            return .activated(app.localizedName ?? "Antigravity")
        }
        if let t = s.terminal, t.isWave, let wave = NSRunningApplication.runningApplications(withBundleIdentifier: Self.waveBundleId).first {
            let tabs = settings.waveTabSwitching && t.waveTabId != nil && AXIsProcessTrusted()
            WaveAdapter(terminal: t, switchTabs: tabs).jump(app: wave)
            return .activated("Wave")
        }
        if s.terminal?.isTabby == true, let tabby = NSRunningApplication.runningApplications(withBundleIdentifier: Self.tabbyBundleId).first {
            tabby.activate()
            if settings.waveTabSwitching, AXIsProcessTrusted(), let tty = s.agentPid.flatMap(ProcessUtil.tty(of:)) {
                TabbyAdapter(pid: tabby.processIdentifier, tty: tty, fallbackTitle: s.title).selectTab()
            }
            return .activated("Tabby")
        }
        // The app the agent runs under: Cursor's own agent has no terminal at all, and an editor's
        // built-in terminal says TERM_PROGRAM=vscode whether it is VS Code or Cursor.
        if let app = s.agentPid.flatMap(Self.hostApp(of:))
            ?? s.terminal?.termProgram.flatMap(Self.app(forTermProgram:))
            ?? Self.antigravityRunningApp(for: s) {
            if app.bundleIdentifier == Self.codexBundleId, let url = Self.codexThreadURL(s.sessionId) {
                // The Codex app opens a thread from its own URL scheme (`codex://threads/<id>`).
                if let bundle = app.bundleURL {
                    NSWorkspace.shared.open([url], withApplicationAt: bundle, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    NSWorkspace.shared.open(url)
                }
                return .activated(app.localizedName ?? "Codex")
            }
            if Self.isEditor(app) {
                // Raise the window that has the project (opening the folder would make a new editor
                // window when the session lives in Cursor's separate Agents window).
                app.activate()
                EditorWindows.raise(pid: app.processIdentifier, project: s.projectName, agentsFirst: s.agent == .cursor)
            } else if app.bundleIdentifier == Self.waveBundleId {
                app.bringForward()
            } else {
                app.activate()
                copyContext(s)
            }
            return .activated(app.localizedName ?? "")
        }
        copyContext(s)
        return .copied
    }

    /// Continues a session whose agent is gone (ended, or its terminal crashed) in the terminal it
    /// ran in: a new block in its Wave tab, a new Terminal/iTerm window. Elsewhere the terminal is
    /// raised and the resume command copied.
    /// `wave` lists Wave terminals to run in, best first: the session's own, then ones borrowed
    /// from sessions in the same tab (Wave adds the block next to the token's). `waveFailed` runs
    /// on the main thread when none of them could open the block.
    @discardableResult
    func resume(_ s: SessionState, resumeCommand: String? = nil, agentName: String? = nil,
                wave: [TerminalContext] = [], waveFailed: @escaping @MainActor () -> Void = {}) -> Outcome {
        let cmd = resumeCommand ?? s.resumeCommand
        if s.isAntigravityApp, cmd == nil {
            if let app = Self.antigravityRunningApp(for: s) {
                if Self.isEditor(app) {
                    app.activate()
                    EditorWindows.raise(pid: app.processIdentifier, project: s.projectName, agentsFirst: false)
                } else {
                    app.bringForward()
                    if AXIsProcessTrusted() {
                        AntigravityAdapter(pid: app.processIdentifier, conversationId: s.sessionId, project: s.projectName).selectConversation()
                    }
                }
                return .activated(app.localizedName ?? "Antigravity")
            }
            if let appURL = Self.antigravityAppURL(for: s) {
                let sid = s.sessionId, project = s.projectName
                let isIDE = Self.antigravityBundleId(for: s) == Self.antigravityIDEBundleId
                NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                    guard let app, !isIDE, AXIsProcessTrusted() else { return }
                    AntigravityAdapter(pid: app.processIdentifier, conversationId: sid, project: project, attempts: 16).selectConversation()
                }
                return .activated("Antigravity")
            }
        }
        // The Codex app keeps the thread; opening it is resuming it.
        guard let t = s.terminal, t.termProgram != nil || t.isWave, let cmd else {
            if let url = Self.codexAppThread(s) {
                NSWorkspace.shared.open(url)
                return .activated("Codex")
            }
            // Unknown terminal: raise what we can, then leave the resume command to paste.
            let outcome = jump(to: s)
            copyResume(s, resumeCommand: cmd, agentName: agentName)
            return outcome
        }
        let cwd = s.cwd ?? s.projectDir
        if t.isWave, let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.waveBundleId).first {
            WaveAdapter(terminal: t, switchTabs: settings.waveTabSwitching)
                .resume(cmd, cwd: cwd, app: app, runners: wave) {
                    copyResume(s, resumeCommand: cmd, agentName: agentName)
                    waveFailed()
                }
            return .activated("Wave")
        }
        let line = [cwd.map { "cd \(shellQuote($0))" }, cmd].compactMap { $0 }.joined(separator: " && ")
        switch t.termProgram {
        case "Apple_Terminal":
            Self.osascript("tell application \"Terminal\"\nactivate\ndo script \(Self.appleString(line))\nend tell") {
                copyResume(s, resumeCommand: cmd, agentName: agentName)
            }
            return .activated("Terminal")
        case "iTerm.app":
            Self.osascript("tell application \"iTerm\"\nactivate\nset w to (create window with default profile)\ntell current session of w to write text \(Self.appleString(line))\nend tell") {
                copyResume(s, resumeCommand: cmd, agentName: agentName)
            }
            return .activated("iTerm")
        default:
            copyResume(s, resumeCommand: cmd, agentName: agentName)
            if let app = t.termProgram.flatMap(Self.app(forTermProgram:)) {
                app.activate()
                return .activated(app.localizedName ?? "")
            }
            return .copied
        }
    }

    /// Asked once a launch at most, and never again after "Not Now".
    private static var askedThisLaunch = false
    private var shouldAsk: Bool { !AXIsProcessTrusted() && !settings.accessibilityDeclined && !Self.askedThisLaunch }

    /// Whether this jump would use Accessibility: a Wave or Tabby tab, an Antigravity conversation, or an editor's project window.
    private func needsAccessibility(_ s: SessionState) -> Bool {
        if s.isAntigravityApp {
            return Self.antigravityRunningApp(for: s) != nil
        }
        if let t = s.terminal, t.isWave {
            return settings.waveTabSwitching && t.waveTabId != nil
                && !NSRunningApplication.runningApplications(withBundleIdentifier: Self.waveBundleId).isEmpty
        }
        if s.terminal?.isTabby == true {
            return settings.waveTabSwitching && s.agentPid != nil
                && !NSRunningApplication.runningApplications(withBundleIdentifier: Self.tabbyBundleId).isEmpty
        }
        guard let app = s.agentPid.flatMap(Self.hostApp(of:))
            ?? s.terminal?.termProgram.flatMap(Self.app(forTermProgram:))
            ?? Self.antigravityRunningApp(for: s)
        else { return false }
        return app.bundleIdentifier != Self.codexBundleId && Self.isEditor(app)
    }

    /// Says what Accessibility is for before the system asks, so its prompt never comes out of the
    /// blue. Until the user has allowed it in System Settings, jumps go ahead without it.
    private func explainAccessibility(then: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        if let icon = BrandMark.image { alert.icon = icon }
        alert.messageText = String(localized: "Allow Accessibility access?")
        alert.informativeText = String(localized: "Needed to jump to the exact window or Wave tab. Without it, only the app comes forward.")
        alert.addButton(withTitle: String(localized: "Continue"))
        alert.addButton(withTitle: String(localized: "Not Now"))
        alert.runLater { [settings] answer in
            if answer == .alertFirstButtonReturn {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            } else {
                settings.accessibilityDeclined = true
            }
            then()
        }
    }

    /// Whether `resume` runs the command itself; otherwise it only raises a terminal and copies it.
    /// For Wave this also needs a working token, which only the caller knows.
    static func runsResume(_ s: SessionState, resumeCommand: String? = nil) -> Bool {
        if codexAppThread(s) != nil { return true }
        if (resumeCommand ?? s.resumeCommand) == nil && antigravityAppURL(for: s) != nil { return true }
        guard let t = s.terminal else { return false }
        return (resumeCommand ?? s.resumeCommand) != nil
            && (t.isWave || t.termProgram == "Apple_Terminal" || t.termProgram == "iTerm.app")
    }

    /// `cd <cwd>` and the resume command, for pasting into any terminal.
    func copyResume(_ s: SessionState, resumeCommand: String? = nil, agentName: String? = nil) {
        guard let cmd = resumeCommand ?? s.resumeCommand else { return copyContext(s, agentName: agentName) }
        let text = [(s.cwd ?? s.projectDir).map { "cd \(shellQuote($0))" }, cmd].compactMap { $0 }.joined(separator: " && ")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func appleString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Off the main thread: the first run may wait on the Automation permission prompt.
    static func osascript(_ source: String, onFailure: (@MainActor () -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", source]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            let ok = (try? p.run()) != nil && { p.waitUntilExit(); return p.terminationStatus == 0 }()
            if !ok, let onFailure {
                DispatchQueue.main.async { MainActor.assumeIsolated { onFailure() } }
            }
        }
    }

    /// Codex thread ids are UUIDs; anything else is not put into a URL.
    static func codexThreadURL(_ id: String) -> URL? {
        guard !id.isEmpty, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        return URL(string: "codex://threads/\(id)")
    }

    /// The thread to open for a session of the Codex app. Its hooks carry no terminal (stored as
    /// an empty context, not nil), so a Codex session with no TERM_PROGRAM ran in the app. The URL
    /// launches the app when it has quit.
    static func codexAppThread(_ s: SessionState) -> URL? {
        guard s.agent == .codex, s.terminal?.termProgram == nil, s.terminal?.isWave != true else { return nil }
        return codexThreadURL(s.sessionId)
    }

    /// Bundle id for an Antigravity App or IDE session (authoritative via `SessionState.isAntigravityApp`).
    static func antigravityBundleId(for s: SessionState) -> String? {
        guard s.isAntigravityApp else { return nil }
        return s.transcriptPath?.contains("/.gemini/antigravity-ide/") == true ? antigravityIDEBundleId : antigravityBundleId
    }

    static func antigravityRunningApp(for s: SessionState) -> NSRunningApplication? {
        guard let primary = antigravityBundleId(for: s) else { return nil }
        let fallback = primary == antigravityIDEBundleId ? antigravityBundleId : antigravityIDEBundleId
        return NSRunningApplication.runningApplications(withBundleIdentifier: primary).first
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: fallback).first
    }

    static func antigravityAppURL(for s: SessionState) -> URL? {
        guard let primary = antigravityBundleId(for: s) else { return nil }
        let fallback = primary == antigravityIDEBundleId ? antigravityBundleId : antigravityIDEBundleId
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: primary)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: fallback)
    }

    /// First ancestor of the agent that is a regular app (a terminal or an editor).
    static func hostApp(of pid: Int32) -> NSRunningApplication? {
        var cur = pid
        for _ in 0..<12 {
            if let app = NSRunningApplication(processIdentifier: cur), app.activationPolicy == .regular,
               app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                return app
            }
            guard let up = ProcessUtil.parent(of: cur), up > 1 else { return nil }
            cur = up
        }
        return nil
    }

    static let editors: Set<String> = ["com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
                                       "com.exafunction.windsurf", "dev.zed.Zed", antigravityIDEBundleId]
    static func isEditor(_ app: NSRunningApplication) -> Bool { app.bundleIdentifier.map(editors.contains) ?? false }

    /// Marks the session's Wave block so it is easy to spot (used when it needs attention).
    func badge(_ s: SessionState, on: Bool) {
        guard let t = s.terminal, t.isWave else { return }
        WaveAdapter(terminal: t, switchTabs: false).badge(on: on)
    }

    func copyContext(_ s: SessionState, agentName: String? = nil) {
        let name = agentName ?? s.agent.displayName
        let text = [s.cwd.map { "cd \(shellQuote($0))" }, "# \(name) session \(s.sessionId)"]
            .compactMap { $0 }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static let termProgramIds: [String: String] = [
        "iTerm.app": "com.googlecode.iterm2", "Apple_Terminal": "com.apple.Terminal",
        "ghostty": "com.mitchellh.ghostty", "WezTerm": "com.github.wez.wezterm", "vscode": "com.microsoft.VSCode", "cursor": "com.todesktop.230313mzl4w4u92",
        "waveterm": waveBundleId, "Tabby": tabbyBundleId,
    ]

    static func app(forTermProgram p: String) -> NSRunningApplication? {
        guard let id = termProgramIds[p] else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first
    }
}

extension NSRunningApplication {
    /// Brings the app to the front from YaaKanban, which is usually not active itself (an accessory
    /// app whose panel never takes focus). Since macOS 14 `activate()` only asks, and the system
    /// may ignore a request from an inactive app; Accessibility's frontmost flag is honoured.
    func bringForward() {
        NSApp.yieldActivation(to: self)
        activate()
        guard AXIsProcessTrusted() else { return }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
}

/// Editor windows through Accessibility: the one titled with the project, or Cursor's Agents window
/// (first for Cursor's own agent, which usually lives there). Without Accessibility the app is
/// only activated.
enum EditorWindows {
    static func raise(pid: pid_t, project: String?, agentsFirst: Bool) {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(pid)
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
              let windows = v as? [AXUIElement] else { return }
        func title(_ w: AXUIElement) -> String {
            var t: AnyObject?
            return AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success ? (t as? String ?? "") : ""
        }
        // Editor titles read "file — project — Cursor"; match the project as a whole segment.
        let byProject = project.flatMap { p in windows.first { title($0).components(separatedBy: " — ").contains(p) } }
        let agents = windows.first { title($0).hasSuffix("Agents") }
        guard let w = agentsFirst ? agents ?? byProject : byProject ?? agents else { return }
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
    }
}

/// Wave Terminal: `wsh` with the JWT captured by the hook for badges and block focus. Wave has no
/// external tab switching yet (wavetermdev/waveterm#3333), so the tab is pressed through the
/// Accessibility API: Wave's tab bar is a web view whose tabs answer AXPress.
struct WaveAdapter {
    let terminal: TerminalContext
    let switchTabs: Bool

    static var wsh: String {
        Paths.home().appendingPathComponent("Library/Application Support/waveterm/bin/wsh").path
    }

    func jump(app: NSRunningApplication) {
        app.bringForward()
        badge(on: true)
        // `switchTabs` is only set once Accessibility is allowed (`TerminalJumper.accessibility`).
        guard switchTabs, let tab = terminal.waveTabId, AXIsProcessTrusted() else { return }
        let pid = app.processIdentifier
        let block = terminal.waveBlockId
        DispatchQueue.global(qos: .userInitiated).async {
            // Re-read Wave's state on every attempt: a tab just created or renamed, or a block
            // moved to another tab, may reach the DB or the tab bar a moment later.
            let found = WaveTabBar(pid: pid).press { WaveDB.place(ofBlock: block, tab: tab) }
            if found {
                usleep(150_000)
                if let block { run(["focusblock", "-b", block]) }
            }
        }
    }

    /// Continues the session where it ran: when its block is back at the shell prompt, the command
    /// is typed there. Otherwise an ordinary terminal block opens in the session's tab (Wave places
    /// it next to the block the token was issued for) and runs `cmd` at its first prompt, like the
    /// user pasting it there. Each runner's token is tried in turn (a token's block may be closed).
    /// When none works the user pastes the copied command instead, and `failed` says so.
    func resume(_ cmd: String, cwd: String?, app: NSRunningApplication, runners: [TerminalContext],
                failed: @escaping @MainActor () -> Void) {
        app.bringForward()
        let pressed = DispatchSemaphore(value: 0)
        if switchTabs, let tab = terminal.waveTabId, AXIsProcessTrusted() {
            let pid = app.processIdentifier
            let block = terminal.waveBlockId
            DispatchQueue.global(qos: .userInitiated).async {
                _ = WaveTabBar(pid: pid).press { WaveDB.place(ofBlock: block, tab: tab) }
                pressed.signal()
            }
        } else {
            pressed.signal()
        }
        let args = WaveResume.createBlockArgs(cmd, cwd: cwd)
        let line = WaveResume.typedLine(cmd, cwd: cwd)
        DispatchQueue.global(qos: .userInitiated).async {
            if let block = terminal.waveBlockId, let tty = terminal.tty,
               let runner = Self.typeAtPrompt(line, block: block, tty: tty, runners: runners) {
                // Like a jump: the block gets the keyboard once its tab is showing.
                _ = pressed.wait(timeout: .now() + 3)
                usleep(150_000)
                _ = Self.runWaiting(["focusblock", "-b", block], as: runner)
                return
            }
            guard !runners.contains(where: { Self.runWaiting(args, as: $0) }) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { failed() } }
        }
    }

    /// Types `line` into `block` when its shell is at a prompt, and returns the runner that did.
    /// Both must agree: the block's tty (the agent's) has the shell itself in the foreground, and
    /// Wave's shell integration says `ready` (a tab Wave has unloaded keeps its last state, which
    /// the tty check catches). The first runner Wave accepts answers for the block (runners share
    /// its tab); a block that is busy, closed or without shell integration says no.
    static func typeAtPrompt(_ line: String, block: String, tty: String, runners: [TerminalContext]) -> TerminalContext? {
        guard ProcessUtil.shellAtPrompt(tty: tty) else { return nil }
        for runner in runners {
            guard let rpc = runner.waveJWT.flatMap({ WaveRPC(jwt: $0) }) else { continue }
            return rpc.shellState(block: block) == "ready" && rpc.type(line, block: block) ? runner : nil
        }
        return nil
    }

    /// Runs `wsh` as `terminal` and reports whether it succeeded (bounded: a hung `wsh` counts as failed).
    static func runWaiting(_ args: [String], as terminal: TerminalContext) -> Bool {
        guard let p = process(args, as: terminal), (try? p.run()) != nil else { return false }
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning, Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); return false }
        return p.terminationStatus == 0
    }

    func badge(on: Bool) {
        guard let block = terminal.waveBlockId else { return }
        run(on ? ["badge", "bell", "--color", "#f59e0b", "-b", block] : ["badge", "--clear", "-b", block])
    }

    private func run(_ args: [String]) {
        try? Self.process(args, as: terminal)?.run()
    }

    private static func process(_ args: [String], as terminal: TerminalContext) -> Process? {
        guard let jwt = terminal.waveJWT, FileManager.default.isExecutableFile(atPath: Self.wsh) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.wsh)
        p.arguments = args
        var env = ["HOME": Paths.home().path, "WAVETERM_JWT": jwt]
        if let t = terminal.waveTabId { env["WAVETERM_TABID"] = t }
        if let b = terminal.waveBlockId { env["WAVETERM_BLOCKID"] = b }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }
}

/// Read-only view of Wave's object database.
enum WaveDB {
    static var path: String {
        Paths.home().appendingPathComponent("Library/Application Support/waveterm/db/waveterm.db").path
    }

    /// Where the block is now (the tab holding it; else the tab it started in): that tab's position
    /// in its workspace, the names of all tabs there, in order, and the position of the active one.
    static func place(ofBlock block: String?, tab: String) -> WaveTabBar.Place? {
        var names: [String: String] = [:]
        var holder: String?
        for row in query("SELECT data FROM db_tab") {
            guard let id = row["oid"]?.string else { continue }
            names[id] = row["name"]?.string ?? ""
            if let block, row["blockids"]?.array?.contains(where: { $0.string == block }) == true { holder = id }
        }
        let target = holder ?? tab
        for ws in query("SELECT data FROM db_workspace") {
            guard let ids = ws["tabids"]?.array?.compactMap(\.string), let i = ids.firstIndex(of: target) else { continue }
            let active = ws["activetabid"]?.string.flatMap { ids.firstIndex(of: $0) }
            return (i, ids.map { names[$0] ?? "" }, active)
        }
        return nil
    }

    static func query(_ sql: String) -> [JSONValue] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = ["-readonly", "file:\(path)?mode=ro", sql]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { JSONValue.parse(Data($0.utf8)) }
    }
}

/// Wave's tab bar seen through Accessibility. Electron exposes its DOM only after
/// `AXManualAccessibility` is set, which takes a moment the first time.
struct WaveTabBar {
    let pid: pid_t

    typealias Place = (index: Int, names: [String], active: Int?)

    /// Finds the window whose tab names match the workspace and presses the tab at the index.
    /// `place` is asked again on each attempt. A looser match (same count, same name at the index)
    /// is only used once exact matching has had all its tries.
    ///
    /// A window holds a tab bar in each web view Wave keeps for recently shown tabs. The hidden
    /// ones stop updating (a tab added since is missing there), so the bar showing the workspace's
    /// active tab is preferred.
    func press(_ place: () -> Place?) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let attempts = 8
        for attempt in 0..<attempts {
            if attempt > 0 { usleep(250_000) }
            guard let (index, names, active) = place() else { continue }
            let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            let found = windows.flatMap { w in bars(in: w).map { (w, $0) } }.filter { !$0.1.isEmpty }
            let exact = found.filter { $0.1.map(label) == names }
            var match = exact.first { b in active.map { b.1.indices.contains($0) && classes(b.1[$0]).contains("active") } ?? false }
                ?? exact.first
            if match == nil, attempt == attempts - 1 {
                match = found.first { $0.1.count == names.count && $0.1.indices.contains(index) && label($0.1[index]) == names[index] }
            }
            guard let (window, tabs) = match, tabs.indices.contains(index) else { continue }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            return AXUIElementPerformAction(tabs[index], kAXPressAction as CFString) == .success
        }
        return false
    }

    /// The tabs of every tab bar under `e`.
    private func bars(in e: AXUIElement, depth: Int = 0) -> [[AXUIElement]] {
        if depth > 16 { return [] }
        if classes(e).contains("tabs-wrapper") { return [children(e)] }
        return children(e).flatMap { bars(in: $0, depth: depth + 1) }
    }

    /// Visible tab name, without the icon-font glyphs (private use area) Wave appends.
    private func label(_ e: AXUIElement) -> String {
        let scalars = text(e).unicodeScalars.filter { !(0xE000...0xF8FF).contains($0.value) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func text(_ e: AXUIElement) -> String {
        ((attr(e, kAXValueAttribute) as? String) ?? "") + children(e).map(text).joined()
    }

    private func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    private func classes(_ e: AXUIElement) -> [String] { (attr(e, "AXDOMClassList") as? [String]) ?? [] }

    private func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}

/// Tabby: no tab ids and no external control, and tab names are whatever the shell or agent set.
/// The agent's tab is found by writing a one-off title to its tty (OSC 0), looking for it in the
/// tab bar through Accessibility (Electron exposes the DOM, the tab names included), pressing that
/// tab and putting the old name back. A tab with a custom name, a split pane that is not focused,
/// or tmux never shows the marker; then Tabby only comes forward.
struct TabbyAdapter {
    let pid: pid_t
    let tty: String
    /// Restored when the marker never showed up, so it doesn't linger on that tab.
    let fallbackTitle: String

    func selectTab() {
        let pid = pid, tty = tty, fallback = fallbackTitle
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
            guard fd >= 0 else { return }
            defer { close(fd) }
            func setTitle(_ t: String) { _ = TerminalContext.titleSequence(t).withCString { write(fd, $0, strlen($0)) } }
            let bar = TabbyTabBar(pid: pid)
            let before = bar.tabs().map(\.name)
            let marker = "yaak-" + UUID().uuidString.prefix(8)
            for attempt in 0..<12 {
                if attempt > 0 { usleep(100_000) }
                // A busy agent rewrites its title all the time; write the marker again on each try.
                setTitle(marker)
                usleep(50_000)
                let tabs = bar.tabs()
                guard let i = tabs.firstIndex(where: { $0.name.contains(marker) }) else { continue }
                AXUIElementPerformAction(tabs[i].window, kAXRaiseAction as CFString)
                AXUIElementPerformAction(tabs[i].header, kAXPressAction as CFString)
                setTitle(before.count == tabs.count ? before[i] : fallback)
                return
            }
            setTitle(fallback)
        }
    }
}

/// Tabby's tab bar through Accessibility: `tab-header` elements under the `.tabs` list, the name in
/// the `.name` child.
struct TabbyTabBar {
    let pid: pid_t

    struct Tab { let window: AXUIElement; let header: AXUIElement; let name: String }

    func tabs() -> [Tab] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        return windows.flatMap { w in
            (list(in: w) ?? []).map { h in
                Tab(window: w, header: h, name: children(h).first { classes($0).contains("name") }.map(text) ?? text(h))
            }
        }
    }

    private func list(in e: AXUIElement, depth: Int = 0) -> [AXUIElement]? {
        if depth > 16 { return nil }
        if classes(e).contains("tabs") { return children(e) }
        for c in children(e) { if let t = list(in: c, depth: depth + 1) { return t } }
        return nil
    }

    private func text(_ e: AXUIElement) -> String {
        ((attr(e, kAXValueAttribute) as? String) ?? "") + children(e).map(text).joined()
    }

    private func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    private func classes(_ e: AXUIElement) -> [String] { (attr(e, "AXDOMClassList") as? [String]) ?? [] }

    private func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}

/// Antigravity Desktop App: Electron app without a conversation deep-link URL scheme. Its sidebar
/// renders each conversation as an `<a href="/c/<conversationId>">` link, which Electron exposes as
/// an `AXLink` with `AXURL` once `AXManualAccessibility` is enabled. Pressing that link switches
/// directly to the conversation.
struct AntigravityAdapter: Sendable {
    let pid: pid_t
    let conversationId: String
    let project: String?
    var attempts: Int = 8

    func selectConversation() {
        let pid = pid, id = conversationId, project = project, maxAttempts = attempts
        DispatchQueue.global(qos: .userInitiated).async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            var sawLinksOnPriorAttempt = false
            for attempt in 0..<maxAttempts {
                if attempt > 0 { usleep(200_000) }
                let windows = (Self.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
                var sawLinks = false
                for w in windows {
                    var visited = 0
                    if let link = Self.findLink(in: w, id: id, depth: 0, visited: &visited, sawLinks: &sawLinks) {
                        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
                        if AXUIElementPerformAction(link, kAXPressAction as CFString) == .success {
                            return
                        }
                    }
                }
                // Once the web view's AX tree is populated with links, give it at most one retry
                // before falling back to raising the window matching the project title.
                if sawLinksOnPriorAttempt { break }
                sawLinksOnPriorAttempt = sawLinks
            }
            if let project {
                let windows = (Self.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
                if let w = windows.first(where: { (Self.attr($0, kAXTitleAttribute) as? String)?.localizedCaseInsensitiveContains(project) == true }) {
                    AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
    }

    private static let maxDepth = 48
    private static let maxNodes = 15_000
    private static let leafRoles: Set<String> = [
        kAXStaticTextRole as String, kAXImageRole as String,
        kAXTextFieldRole as String, kAXTextAreaRole as String,
    ]

    private static func findLink(in e: AXUIElement, id: String, depth: Int, visited: inout Int, sawLinks: inout Bool) -> AXUIElement? {
        guard depth <= maxDepth, visited < maxNodes else { return nil }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if role == "AXLink" {
            sawLinks = true
            let raw: String? = (attr(e, kAXURLAttribute) as? URL)?.absoluteString
                ?? (attr(e, kAXURLAttribute) as? NSURL)?.absoluteString
                ?? (attr(e, kAXURLAttribute) as? String)
            if let raw, SessionState.matchesAntigravityURL(raw, conversationId: id) {
                return e
            }
            return nil
        }
        if let role, leafRoles.contains(role) { return nil }
        for child in children(e) {
            if let hit = findLink(in: child, id: id, depth: depth + 1, visited: &visited, sawLinks: &sawLinks) {
                return hit
            }
        }
        return nil
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}
