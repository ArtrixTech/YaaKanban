import AppKit
import Foundation
import os
import YaaCore

/// Brings the user back to where a session runs. One adapter per terminal; fallback copies context.
@MainActor
struct TerminalJumper {
    nonisolated static let waveBundleId = "dev.commandline.waveterm"
    static let tabbyBundleId = "org.tabby"
    static let codexBundleId = "com.openai.codex"
    static let antigravityBundleId = "com.google.antigravity"
    static let antigravityIDEBundleId = "com.google.antigravity-ide"
    let settings: Preferences

    enum Outcome { case activated(String), copied }

    @discardableResult
    func jump(to s: SessionState, antigravityTarget: AntigravityJumpTarget? = nil) -> Outcome {
        // The alert comes up once the click has returned (see `runLater`), and the jump goes ahead
        // once it is answered.
        if needsAccessibility(s), shouldAsk {
            Self.askedThisLaunch = true
            explainAccessibility { jump(to: s, antigravityTarget: antigravityTarget) }
            return .activated("")
        }
        if s.isAntigravityApp, let outcome = jumpAntigravity(to: s, target: antigravityTarget) {
            return outcome
        }
        if s.agent == .deepseek, let outcome = jumpDeepSeek(to: s) {
            return outcome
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
        if let app = Self.codexRunningApp(for: s)
            ?? s.agentPid.flatMap(Self.hostApp(of:))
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
                app.bringForward()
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
                antigravityTarget: AntigravityJumpTarget? = nil,
                wave: [TerminalContext] = [], waveFailed: @escaping @MainActor () -> Void = {}) -> Outcome {
        let cmd = resumeCommand ?? s.resumeCommand
        if s.isAntigravityApp, cmd == nil {
            if needsAccessibility(s), shouldAsk {
                Self.askedThisLaunch = true
                explainAccessibility { _ = resume(s, resumeCommand: resumeCommand, agentName: agentName,
                                                  antigravityTarget: antigravityTarget, wave: wave, waveFailed: waveFailed) }
                return .activated("")
            }
            if let outcome = jumpAntigravity(to: s, target: antigravityTarget) {
                return outcome
            }
        }
        // The Codex app keeps the thread; opening it is resuming it.
        guard let t = s.terminal, t.termProgram != nil || t.isWave, let cmd else {
            if let url = Self.codexAppThread(s) {
                NSWorkspace.shared.open(url)
                return .activated("Codex")
            }
            // Unknown terminal: raise what we can, then leave the resume command to paste.
            let outcome = jump(to: s, antigravityTarget: antigravityTarget)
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
        if s.agent == .deepseek, DeepSeekRuntime.hasLiveWebServer() || Self.deepseekDesktopRunningApp() != nil {
            return false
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
        guard s.isCodexApp else { return nil }
        return codexThreadURL(s.sessionId)
    }

    static func codexRunningApp(for s: SessionState) -> NSRunningApplication? {
        guard s.isCodexApp else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: codexBundleId).first { !$0.isTerminated }
    }

    /// Activates or launches the Antigravity desktop app/IDE and selects `target` when running the desktop app.
    private func jumpAntigravity(to s: SessionState, target: AntigravityJumpTarget?) -> Outcome? {
        let targetId = target?.conversationId ?? s.sessionId
        let targetTitle = target?.conversationTitle ?? s.peek?.title
        let sideQuestionTitle = target?.sideQuestionTitle
        let ctx = AntigravityPickerMatch.pickerContext(target: target, sessionProject: s.projectName)
        let windowProject = ctx.project ?? s.projectName
        if let app = Self.antigravityRunningApp(for: s) {
            Self.activateAntigravity(app)
            if Self.isEditor(app) {
                EditorWindows.raise(pid: app.processIdentifier, project: windowProject, agentsFirst: false)
            } else if AXIsProcessTrusted() {
                AntigravityAdapter(pid: app.processIdentifier, conversationId: targetId,
                                   conversationTitle: targetTitle, sideQuestionTitle: sideQuestionTitle,
                                   project: ctx.project, hasUnknownProject: ctx.hasUnknownProject,
                                   windowProject: windowProject).selectConversation()
            }
            return .activated(app.localizedName ?? "Antigravity")
        }
        if let appURL = Self.antigravityAppURL(for: s) {
            let isIDE = Self.antigravityBundleId(for: s) == Self.antigravityIDEBundleId
            let launchGen = isIDE ? nil : AntigravityAdapter.reserveGeneration(conversationId: targetId, sideQuestionTitle: sideQuestionTitle)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { app, _ in
                guard let app, !isIDE, AXIsProcessTrusted() else { return }
                AntigravityAdapter(pid: app.processIdentifier, conversationId: targetId,
                                   conversationTitle: targetTitle, sideQuestionTitle: sideQuestionTitle,
                                   project: ctx.project, hasUnknownProject: ctx.hasUnknownProject,
                                   windowProject: windowProject, attempts: 16).selectConversation(reservedGeneration: launchGen)
            }
            return .activated("Antigravity")
        }
        return nil
    }

    /// Bundle id for an Antigravity App or IDE session (authoritative via `SessionState.isAntigravityApp`).
    static func antigravityBundleId(for s: SessionState) -> String? {
        guard s.isAntigravityApp else { return nil }
        return s.transcriptPath?.contains("/.gemini/antigravity-ide/") == true ? antigravityIDEBundleId : antigravityBundleId
    }

    /// Reliably raises Antigravity even from a NotificationCenter click, hidden app (`⌘H`),
    /// another Space, or closed-window tray state: LaunchServices `openApplication` triggers
    /// Electron's reopen/activate path and hands focus cleanly under macOS 14+ cooperative activation.
    static func activateAntigravity(_ app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        app.bringForward()
        if let bundleURL = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg)
        }
    }

    static func antigravityRunningApp(for s: SessionState) -> NSRunningApplication? {
        guard let primary = antigravityBundleId(for: s) else { return nil }
        let fallback = primary == antigravityIDEBundleId ? antigravityBundleId : antigravityIDEBundleId
        return NSRunningApplication.runningApplications(withBundleIdentifier: primary).first { !$0.isTerminated }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: fallback).first { !$0.isTerminated }
            ?? NSWorkspace.shared.runningApplications.first {
                !$0.isTerminated && $0.bundleIdentifier?.hasPrefix(antigravityBundleId) == true && $0.activationPolicy == .regular
            }
    }

    /// Whether the persistent desktop app or web server hosting `s` is currently running.
    static func hostDesktopAppRunning(for s: SessionState) -> Bool {
        if s.isAntigravityApp { return antigravityRunningApp(for: s) != nil }
        if s.isCodexApp { return codexRunningApp(for: s) != nil }
        if s.agent == .deepseek { return DeepSeekRuntime.hasLiveWebServer() || deepseekDesktopRunningApp() != nil }
        return false
    }

    // MARK: DeepSeek Harness (`dsh`)

    /// Chromium browsers that share AppleScript `windows -> tabs -> URL` + `active tab index`.
    nonisolated private static let chromiumBrowserIds: [String] = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta",
        "com.brave.Browser", "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi", "ai.perplexity.comet",
    ]
    nonisolated private static let diaBrowserId = "company.thebrowser.dia"
    nonisolated private static let arcBrowserId = "company.thebrowser.Browser"
    nonisolated private static let safariBrowserIds: [String] = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
    ]

    /// Known browser bundle identifiers eligible for DeepSeek Harness AX window matching (without a socket peer).
    private static let deepseekHostBrowserIds: Set<String> = Set(chromiumBrowserIds + safariBrowserIds + [
        diaBrowserId, arcBrowserId,
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "app.zen-browser.zen", "com.kagi.kagimacOS", "com.operasoftware.Opera",
        "com.operasoftware.OperaGX", "com.sigmaos.sigmaos.macos",
        "com.duckduckgo.macos.browser",
    ])
    private static let deepseekBrowserPWAPrefixes: [String] = [
        "com.google.Chrome.app.", "com.brave.Browser.app.",
        "com.microsoft.edgemac.app.", "com.vivaldi.Vivaldi.app.",
        "com.apple.Safari.WebApp.",
    ]

    /// Bundle identifiers we already asked macOS Automation consent for during this launch.
    private static var promptedAutomationBrowsers: Set<String> = []

    private struct RunningAppInfo: Sendable {
        var pid: Int32
        var bundleId: String?
        var name: String
        var isTerminalOrEditor: Bool
    }

    nonisolated static func scriptKind(for bundleId: String) -> String? {
        if bundleId == diaBrowserId { return "dia" }
        if bundleId == arcBrowserId { return "arc" }
        if safariBrowserIds.contains(bundleId) { return "safari" }
        if chromiumBrowserIds.contains(bundleId) { return "chromium" }
        return nil
    }

    static func isDeepSeekHostBrowser(_ app: NSRunningApplication) -> Bool {
        guard let bid = app.bundleIdentifier else { return false }
        return deepseekHostBrowserIds.contains(bid)
            || deepseekBrowserPWAPrefixes.contains { bid.hasPrefix($0) }
    }

    /// DeepSeek Harness Desktop app if running.
    static func deepseekDesktopRunningApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { app in
            guard !app.isTerminated, app.activationPolicy == .regular else { return false }
            let name = app.localizedName?.lowercased() ?? ""
            let bid = app.bundleIdentifier?.lowercased() ?? ""
            return name.contains("deepseek harness") || bid.contains("deepseek.harness") || bid.contains("deepseek-harness")
        }
    }

    /// Focuses DeepSeek Harness: Desktop app if running in desktop profile, else the exact browser
    /// currently connected to `dsh web` (discovered via live TCP peer sockets, switching to its
    /// `dsh web` tab when scriptable), else opens the authenticated `dsh web` URL in the default browser.
    /// Never falls through to Terminal for a `dsh web` session.
    private func jumpDeepSeek(to s: SessionState) -> Outcome? {
        let instance = DeepSeekRuntime.instance(forPid: s.agentPid, useCache: false)
        if instance?.profile == "desktop", let app = Self.deepseekDesktopRunningApp() {
            app.bringForward()
            return .activated(app.localizedName ?? "DeepSeek")
        }

        // Resolve the live `dsh web` server (from `runtime.json`, else directly from `agentPid`
        // or a running `dsh web` process's listening local TCP port).
        let directPid = instance?.pid ?? s.agentPid.flatMap { ProcessUtil.isAlive($0) ? $0 : nil }
        var listenPorts: [UInt16] = []
        var serverPid: Int32?
        if let inst = instance, let u = URL(string: inst.webUrl), let p = u.port, p > 0, p <= Int(UInt16.max) {
            listenPorts = [UInt16(p)]
            serverPid = inst.pid
        } else if let directPid {
            listenPorts = ProcessUtil.listeningLocalPorts(of: directPid)
            if !listenPorts.isEmpty { serverPid = directPid }
        }
        if serverPid == nil && instance == nil, let found = ProcessUtil.findListeningDshWeb() {
            serverPid = found.pid
            listenPorts = [found.port]
        }

        let fallbackWebUrl = listenPorts.first.map { "http://127.0.0.1:\($0)/" }
        let webUrl = instance?.webUrl ?? fallbackWebUrl
        let openURL = instance?.openURL ?? webUrl.flatMap(URL.init(string:))

        guard serverPid != nil || openURL != nil else {
            if let app = Self.deepseekDesktopRunningApp() {
                app.bringForward()
                return .activated(app.localizedName ?? "DeepSeek")
            }
            if let app = Self.raiseDeepSeekBrowserWindow(preferredTitle: s.peek?.title ?? s.title) {
                return .activated(app.localizedName ?? "DeepSeek")
            }
            // Only fall through to terminal for a live non-web `dsh` CLI/TUI process.
            return s.agentPid.map(ProcessUtil.isAlive) == true ? nil : .copied
        }

        var origins: [String] = []
        var seenOrigins: Set<String> = []
        if let webUrl {
            for o in DeepSeekRuntime.matchingOrigins(for: webUrl) where seenOrigins.insert(o).inserted {
                origins.append(o)
            }
        }
        for port in listenPorts {
            for o in ["http://127.0.0.1:\(port)", "http://localhost:\(port)", "http://[::1]:\(port)"]
                where seenOrigins.insert(o).inserted {
                origins.append(o)
            }
        }

        let preferredTitle = s.peek?.title ?? s.title
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let terminalIds = Set(Self.termProgramIds.values)
        let runningApps: [RunningAppInfo] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.activationPolicy == .regular, app.processIdentifier != selfPid else { return nil }
            let bid = app.bundleIdentifier
            let isTermOrEd = bid.map { Self.editors.contains($0) || terminalIds.contains($0) } ?? false
            return RunningAppInfo(pid: app.processIdentifier, bundleId: bid,
                                  name: app.localizedName ?? "", isTerminalOrEditor: isTermOrEd)
        }
        let runningScriptables = Self.runningScriptableBrowsers()
        let serverPidCopy = serverPid
        let portsCopy = Set(listenPorts)

        DispatchQueue.global(qos: .userInitiated).async {
            let peerPids = serverPidCopy.map { ProcessUtil.tcpPeerPids(connectedToServerPid: $0, ports: portsCopy) } ?? []
            let connected = Self.resolveConnectedApps(peerPids: peerPids, running: runningApps)

            if !connected.isEmpty {
                // 1. If a connected browser ALREADY has Automation permission, switch straight to the exact tab.
                let alreadyAllowed: [(String, String)] = connected.compactMap { app in
                    guard let bid = app.bundleId, let kind = Self.scriptKind(for: bid),
                          FocusWatcher.automationAllowed(bid) else { return nil }
                    return (bid, kind)
                }
                if let matchedBid = Self.focusBrowserTab(origins: origins, browsers: alreadyAllowed) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { Self.bringRunningAppForward(bundleId: matchedBid) }
                    }
                    return
                }
                // 2. Otherwise check AX window titles on the connected browser(s) first (zero prompt if active tab),
                //    then offer a one-time Automation prompt for that single connected browser if buried in a background tab.
                let connectedPids = Set(connected.map(\.pid))
                let promptCandidate: (pid: Int32, bundleId: String, kind: String)? = connected.compactMap { app in
                    guard let bid = app.bundleId, let kind = Self.scriptKind(for: bid) else { return nil }
                    guard FocusWatcher.automationStatus(bid, prompt: false) == OSStatus(errAEEventWouldRequireUserConsent) else { return nil }
                    return (app.pid, bid, kind)
                }.first
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if Self.raiseDeepSeekBrowserWindow(preferredTitle: preferredTitle, allowedPids: connectedPids) != nil {
                            return
                        }
                        if let cand = promptCandidate, Self.promptedAutomationBrowsers.insert(cand.bundleId).inserted {
                            DispatchQueue.global(qos: .userInitiated).async {
                                if FocusWatcher.automationAllowed(cand.bundleId, prompt: true) {
                                    _ = Self.focusBrowserTab(origins: origins, browsers: [(cand.bundleId, cand.kind)])
                                }
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated { Self.bringRunningAppForward(pid: cand.pid) }
                                }
                            }
                            return
                        }
                        // Non-scriptable browser (Firefox/Zen/Orion/PWA) or Automation declined: still bring that exact browser forward.
                        Self.bringRunningAppForward(pid: connected[0].pid)
                    }
                }
                return
            }

            // No browser currently has an open TCP connection to `dsh web`: check already-authorized tabs,
            // then AX window titles, else open the URL cleanly in the default browser.
            let authorized = runningScriptables.filter { FocusWatcher.automationAllowed($0.bundleId) }
            let matchedBundle = Self.focusBrowserTab(origins: origins, browsers: authorized)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let bid = matchedBundle {
                        Self.bringRunningAppForward(bundleId: bid)
                        return
                    }
                    if Self.raiseDeepSeekBrowserWindow(preferredTitle: preferredTitle) != nil {
                        return
                    }
                    if let openURL {
                        NSWorkspace.shared.open(openURL)
                    }
                }
            }
        }
        return .activated("DeepSeek")
    }

    private static func bringRunningAppForward(pid: Int32) {
        if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            if app.isHidden { app.unhide() }
            app.bringForward()
        }
    }

    private static func bringRunningAppForward(bundleId: String) {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) {
            if app.isHidden { app.unhide() }
            app.bringForward()
        }
    }

    /// Maps local TCP peer PIDs connected to `dsh web` to their owning regular browser GUI apps.
    nonisolated private static func resolveConnectedApps(peerPids: [Int32], running: [RunningAppInfo]) -> [RunningAppInfo] {
        let byPid = Dictionary(uniqueKeysWithValues: running.map { ($0.pid, $0) })
        var out: [RunningAppInfo] = []
        var seen: Set<Int32> = []
        for peerPid in peerPids {
            var cur = peerPid
            var matched: RunningAppInfo?
            for _ in 0..<12 {
                if let app = byPid[cur] {
                    matched = app
                    break
                }
                guard let up = ProcessUtil.parent(of: cur), up > 1, up != cur else { break }
                cur = up
            }
            if let app = matched {
                if !app.isTerminalOrEditor && seen.insert(app.pid).inserted {
                    out.append(app)
                }
            } else if ProcessUtil.path(of: peerPid)?.hasSuffix("/com.apple.WebKit.Networking") == true {
                // Safari / Safari Web App network process is launchd-parented (`ppid == 1`).
                let safariWebApp = running.first {
                    $0.bundleId?.hasPrefix("com.apple.Safari.WebApp.") == true
                        && ($0.name.lowercased().contains("deepseek") || $0.name.lowercased() == "dsh")
                }
                let safari = running.first { $0.bundleId == "com.apple.Safari" }
                    ?? running.first { $0.bundleId == "com.apple.SafariTechnologyPreview" }
                if let app = safariWebApp ?? safari, seen.insert(app.pid).inserted {
                    out.append(app)
                }
            }
        }
        return out
    }

    /// Running browsers that support AppleScript tab lookup (checked for Automation permission off-main).
    private static func runningScriptableBrowsers() -> [(bundleId: String, kind: String)] {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.isTerminated ? nil : $0.bundleIdentifier })
        var out: [(String, String)] = []
        if running.contains(diaBrowserId) { out.append((diaBrowserId, "dia")) }
        if running.contains(arcBrowserId) { out.append((arcBrowserId, "arc")) }
        for bid in chromiumBrowserIds where running.contains(bid) {
            out.append((bid, "chromium"))
        }
        for bid in safariBrowserIds where running.contains(bid) {
            out.append((bid, "safari"))
        }
        return out
    }

    /// Builds an AppleScript with a literal allowlisted bundle ID so `osascript` loads the target
    /// browser's `.sdef` dictionary at compile time (`tell application id <var>` cannot compile
    /// browser-specific terms like `active tab index`, `focus`, or `profiles`).
    nonisolated static func browserTabScript(bundleId: String, kind: String) -> String? {
        guard scriptKind(for: bundleId) == kind else { return nil }
        switch kind {
        case "dia":
            return """
            on run argv
                tell application id "\(bundleId)"
                    repeat with w in windows
                        repeat with t in tabs of w
                            try
                                set u to URL of t
                                if u is not missing value then
                                    repeat with p in argv
                                        if u is p or u starts with (p & "/") or u starts with (p & "?") or u starts with (p & "#") then
                                            focus t
                                            return "FOUND"
                                        end if
                                    end repeat
                                end if
                            end try
                        end repeat
                        try
                            repeat with prof in profiles of w
                                repeat with t in tabs of prof
                                    try
                                        set u to URL of t
                                        if u is not missing value then
                                            repeat with p in argv
                                                if u is p or u starts with (p & "/") or u starts with (p & "?") or u starts with (p & "#") then
                                                    focus t
                                                    return "FOUND"
                                                end if
                                            end repeat
                                        end if
                                    end try
                                end repeat
                            end repeat
                        end try
                    end repeat
                end tell
                return "NONE"
            end run
            """
        case "safari":
            return """
            on run argv
                tell application id "\(bundleId)"
                    repeat with w in windows
                        repeat with t in tabs of w
                            try
                                set u to URL of t
                                if u is not missing value then
                                    repeat with p in argv
                                        if u is p or u starts with (p & "/") or u starts with (p & "?") or u starts with (p & "#") then
                                            set current tab of w to t
                                            set index of w to 1
                                            return "FOUND"
                                        end if
                                    end repeat
                                end if
                            end try
                        end repeat
                    end repeat
                end tell
                return "NONE"
            end run
            """
        case "arc":
            return """
            on run argv
                tell application id "\(bundleId)"
                    repeat with w in windows
                        repeat with t in tabs of w
                            try
                                set u to URL of t
                                if u is not missing value then
                                    repeat with p in argv
                                        if u is p or u starts with (p & "/") or u starts with (p & "?") or u starts with (p & "#") then
                                            tell t to select
                                            set index of w to 1
                                            return "FOUND"
                                        end if
                                    end repeat
                                end if
                            end try
                        end repeat
                        try
                            repeat with sp in spaces of w
                                repeat with t in tabs of sp
                                    try
                                        set u to URL of t
                                        if u is not missing value then
                                            repeat with p in argv
                                                if u is p or u starts with (p & "/") or u starts with (p & "?") or u starts with (p & "#") then
                                                    tell t to select
                                                    set index of w to 1
                                                    return "FOUND"
                                                end if
                                            end repeat
                                        end if
                                    end try
                                end repeat
                            end repeat
                        end try
                    end repeat
                end tell
                return "NONE"
            end run
            """
        case "chromium":
            return """
            on run argv
                tell application id "\(bundleId)"
                    repeat with w in windows
                        set tabIdx to 0
                        repeat with t in tabs of w
                            set tabIdx to tabIdx + 1
                            try
                                set u to URL of t
                                if u is not missing value then
                                    repeat with p in argv
                                        if u is p or u starts with (p & "/") or u starts with (p & "?") or u starts with (p & "#") then
                                            set active tab index of w to tabIdx
                                            set index of w to 1
                                            return "FOUND"
                                        end if
                                    end repeat
                                end if
                            end try
                        end repeat
                    end repeat
                end tell
                return "NONE"
            end run
            """
        default:
            return nil
        }
    }

    /// Runs AppleScript off the main thread (2 s timeout per browser) to select a tab whose URL matches `origins`.
    nonisolated private static func focusBrowserTab(origins: [String], browsers: [(bundleId: String, kind: String)]) -> String? {
        guard !origins.isEmpty else { return nil }
        for (bid, kind) in browsers {
            guard let script = browserTabScript(bundleId: bid, kind: kind) else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script, "--"] + origins
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timer)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                timer.cancel()
                if p.terminationStatus == 0,
                   String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "FOUND" {
                    return bid
                }
            }
        }
        return nil
    }

    /// Uses Accessibility (when already granted) to raise an open browser or PWA window whose title
    /// shows DeepSeek Harness (`<title> — DeepSeek Harness` or `DeepSeek Harness`).
    private static func raiseDeepSeekBrowserWindow(preferredTitle: String?, allowedPids: Set<Int32>? = nil) -> NSRunningApplication? {
        guard AXIsProcessTrusted() else { return nil }
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let wanted = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var fallback: (app: NSRunningApplication, window: AXUIElement)?
        for app in NSWorkspace.shared.runningApplications
            where !app.isTerminated && app.activationPolicy == .regular && app.processIdentifier != selfPid
                  && (allowedPids.map { $0.contains(app.processIdentifier) } ?? isDeepSeekHostBrowser(app)) {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var v: AnyObject?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &v) == .success,
                  let windows = v as? [AXUIElement] else { continue }
            for w in windows {
                var t: AnyObject?
                guard AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success,
                      let title = t as? String, title.contains("DeepSeek Harness") else { continue }
                if !wanted.isEmpty && title.contains(wanted) {
                    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
                    if app.isHidden { app.unhide() }
                    app.bringForward()
                    return app
                }
                if fallback == nil { fallback = (app, w) }
            }
        }
        if let hit = fallback {
            AXUIElementPerformAction(hit.window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(hit.window, kAXMainAttribute as CFString, kCFBooleanTrue)
            if hit.app.isHidden { hit.app.unhide() }
            hit.app.bringForward()
            return hit.app
        }
        return nil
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

/// Antigravity Desktop App: Electron app without a conversation deep-link URL scheme.
/// 1. If a window's Hub URL (`/c/<conversationId>`) or title already shows the target conversation,
///    raise it directly.
/// 2. Otherwise enable `AXManualAccessibility`, find the sidebar `<a href="/c/<conversationId>">`
///    `AXLink` (via Chromium's native `AXLinkSearchKey` predicate with a DFS fallback), scroll it
///    into view, and press it.
/// 3. If the conversation isn't currently mounted in the sidebar (e.g. hidden behind "Show N More",
///    collapsed project, scrolled offscreen, or archived) and we know its real title, open the
///    Hub's conversation picker via its "Search Conversations" AX button (with `⌘K` fallback),
///    locate the picker dialog directly inside the Hub `AXWebArea` via BFS (not solely via
///    `kAXFocusedUIElement`, which stays on the toolbar button after `AXPress`), search
///    `conversations:<title>`, and press the exact matching result (closing on failure if opened here).
struct AntigravityAdapter: Sendable {
    let pid: pid_t
    let conversationId: String
    let conversationTitle: String?
    var sideQuestionTitle: String? = nil
    /// Exact picker subtitle (project display name or standalone workspace folder), or `nil`.
    let project: String?
    /// True when the conversation belongs to a project whose display name is not yet in FTS.
    var hasUnknownProject: Bool = false
    /// Project hint for the last-resort window-title fallback.
    var windowProject: String? = nil
    var attempts: Int = 8

    private struct JumpState {
        var generation: UInt64 = 0
        var inFlight = false
        var activeTarget: (id: String, sideQuestion: String?)?
    }

    /// Serializes AX jumps so rapid clicks cannot race on the same Antigravity picker dialog.
    private static let jumpQueue = DispatchQueue(label: "com.artrix.yaakanban.antigravity-jump", qos: .userInitiated)
    private static let state = OSAllocatedUnfairLock(initialState: JumpState())

    /// Claims a generation before an async app launch (`NSWorkspace.openApplication`) so a late
    /// launch completion cannot supersede a newer click made while Antigravity was starting.
    static func reserveGeneration(conversationId: String, sideQuestionTitle: String?) -> UInt64 {
        let sq = sideQuestionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return state.withLock { s in
            s.generation &+= 1
            s.inFlight = false
            s.activeTarget = (conversationId, sq)
            return s.generation
        }
    }

    private static func beginGeneration(conversationId: String, sideQuestionTitle: String?,
                                        reserved: UInt64?) -> UInt64? {
        state.withLock { s in
            if let reserved {
                guard s.generation == reserved else { return nil }
                s.inFlight = true
                return reserved
            }
            if s.inFlight, let cur = s.activeTarget,
               cur.id == conversationId && cur.sideQuestion == sideQuestionTitle {
                return nil
            }
            s.generation &+= 1
            s.inFlight = true
            s.activeTarget = (conversationId, sideQuestionTitle)
            return s.generation
        }
    }

    private static func finishGeneration(_ gen: UInt64) {
        state.withLock { s in
            if s.generation == gen {
                s.inFlight = false
                s.activeTarget = nil
            }
        }
    }

    private static func isCurrent(_ gen: UInt64) -> Bool {
        state.withLock { $0.generation == gen }
    }

    func selectConversation(reservedGeneration: UInt64? = nil) {
        let pid = pid, id = conversationId, title = conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sqTitle = sideQuestionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = project, hasUnknownProject = hasUnknownProject
        let fallbackProject = windowProject ?? project
        let maxAttempts = attempts
        guard let gen = Self.beginGeneration(conversationId: id, sideQuestionTitle: sqTitle, reserved: reservedGeneration) else {
            return
        }
        Self.jumpQueue.async {
            defer { Self.finishGeneration(gen) }
            guard Self.isCurrent(gen) else { return }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

            // Fast path: conversation is already open in a window (exact Hub `/c/<id>` URL, else title).
            let initialWindows = Self.realWindows(of: app)
            if let w = initialWindows.first(where: { Self.windowShowsConversation($0, id: id, title: title) }) {
                Self.raise(w, in: app)
                if let sqTitle, !sqTitle.isEmpty {
                    Self.selectSideQuestionTab(in: w, conversationId: id, hostTitle: title,
                                               sideQuestionTitle: sqTitle, alreadyOnHost: true, generation: gen)
                }
                return
            }

            // Primary path: exact UUID match against sidebar/history `<a href="/c/<id>">` links.
            var sawConvoLinksOnPriorAttempt = false
            for attempt in 0..<maxAttempts {
                guard Self.isCurrent(gen) else { return }
                if attempt > 0 { usleep(200_000) }
                guard Self.isCurrent(gen) else { return }
                let windows = Self.realWindows(of: app)
                var sawConvoLinks = false
                for w in windows {
                    guard Self.isCurrent(gen) else { return }
                    if let link = Self.findConversationLink(in: w, id: id, sawConversationLinks: &sawConvoLinks) {
                        guard Self.isCurrent(gen) else { return }
                        Self.raise(w, in: app)
                        AXUIElementPerformAction(link, "AXScrollToVisible" as CFString)
                        usleep(30_000)
                        guard Self.isCurrent(gen) else { return }
                        if AXUIElementPerformAction(link, kAXPressAction as CFString) == .success {
                            if let sqTitle, !sqTitle.isEmpty {
                                Self.selectSideQuestionTab(in: w, conversationId: id, hostTitle: title,
                                                           sideQuestionTitle: sqTitle, alreadyOnHost: false, generation: gen)
                            }
                            return
                        }
                    }
                }
                if sawConvoLinksOnPriorAttempt { break }
                sawConvoLinksOnPriorAttempt = sawConvoLinks
            }

            guard Self.isCurrent(gen) else { return }

            // Fallback: conversation is not mounted in the virtualized sidebar (scrolled offscreen,
            // hidden behind "Show N More", collapsed project/sidebar, or archived).
            // Open Antigravity's conversation picker and select the matching row.
            if let title, !title.isEmpty,
               let w = Self.openViaPicker(app: app, pid: pid, conversationId: id, title: title,
                                          project: project, hasUnknownProject: hasUnknownProject,
                                          windowProject: fallbackProject, generation: gen) {
                if let sqTitle, !sqTitle.isEmpty {
                    Self.selectSideQuestionTab(in: w, conversationId: id, hostTitle: title,
                                               sideQuestionTitle: sqTitle, alreadyOnHost: false, generation: gen)
                }
                return
            }

            guard Self.isCurrent(gen) else { return }

            // Final fallback: raise a window matching the project name, or the first window.
            let windows = Self.realWindows(of: app)
            if let fallbackProject,
               let w = windows.first(where: { (Self.attr($0, kAXTitleAttribute) as? String)?.localizedCaseInsensitiveContains(fallbackProject) == true }) {
                Self.raise(w, in: app)
            } else if let w = windows.first {
                Self.raise(w, in: app)
            }
        }
    }

    private static let maxDepth = 64
    private static let maxNodes = 60_000
    private static let leafRoles: Set<String> = [
        kAXStaticTextRole as String, kAXImageRole as String,
        kAXTextFieldRole as String, kAXTextAreaRole as String,
    ]

    private static func windowShowsConversation(_ w: AXUIElement, id: String, title: String?) -> Bool {
        let wt = attr(w, kAXTitleAttribute) as? String
        let hubURLs = prioritizedHubWebAreas(in: w).compactMap(linkURL)
        return AntigravityWindowMatch.showsConversation(
            windowTitle: wt,
            hubURLs: hubURLs,
            conversationId: id,
            conversationTitle: title
        )
    }

    private static func raise(_ w: AXUIElement, in app: AXUIElement) {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// Searches `w` for `<a href="/c/<id>">`: tries Chromium's C++ `AXLinkSearchKey` predicate on
    /// every `AXWebArea` first (unbounded by depth/node count), then falls back to DFS.
    private static func findConversationLink(in w: AXUIElement, id: String, sawConversationLinks: inout Bool) -> AXUIElement? {
        var webAreas: [AXUIElement] = []
        collectWebAreas(in: w, depth: 0, out: &webAreas)
        let predicate: [String: Any] = ["AXDirection": "AXDirectionNext", "AXSearchKey": "AXLinkSearchKey"]
        var searchedViaPredicate = false
        for area in webAreas {
            var v: AnyObject?
            if AXUIElementCopyParameterizedAttributeValue(area, "AXUIElementsForSearchPredicate" as CFString, predicate as CFDictionary, &v) == .success,
               let links = v as? [AXUIElement], !links.isEmpty {
                searchedViaPredicate = true
                for link in links {
                    if let raw = linkURL(link), let foundId = SessionState.antigravityConversationId(fromURL: raw) {
                        sawConversationLinks = true
                        if foundId == id { return link }
                    }
                }
            }
        }
        if searchedViaPredicate && sawConversationLinks { return nil }
        var visited = 0
        return findLinkDFS(in: w, id: id, depth: 0, visited: &visited, sawConversationLinks: &sawConversationLinks)
    }

    private static func collectWebAreas(in e: AXUIElement, depth: Int, out: inout [AXUIElement]) {
        guard depth <= 16 else { return }
        let role = attr(e, kAXRoleAttribute) as? String
        if role == "AXWebArea" {
            out.append(e)
            return
        }
        if let role, leafRoles.contains(role) { return }
        for child in children(e) { collectWebAreas(in: child, depth: depth + 1, out: &out) }
    }

    private static func findLinkDFS(in e: AXUIElement, id: String, depth: Int, visited: inout Int, sawConversationLinks: inout Bool) -> AXUIElement? {
        guard depth <= maxDepth, visited < maxNodes else { return nil }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if role == "AXLink" {
            if let raw = linkURL(e), let foundId = SessionState.antigravityConversationId(fromURL: raw) {
                sawConversationLinks = true
                if foundId == id { return e }
            }
            return nil
        }
        if let role, leafRoles.contains(role) { return nil }
        for child in children(e) {
            if let hit = findLinkDFS(in: child, id: id, depth: depth + 1, visited: &visited, sawConversationLinks: &sawConversationLinks) {
                return hit
            }
        }
        return nil
    }

    private enum HubDialogState {
        case picker(dialog: AXUIElement, field: AXUIElement)
        case otherModal
        case none

        var pickerPair: (dialog: AXUIElement, field: AXUIElement)? {
            if case let .picker(dialog, field) = self { return (dialog, field) }
            return nil
        }

        var isPicker: Bool { pickerPair != nil }
        var isNone: Bool {
            if case .none = self { return true }
            return false
        }
    }

    /// Uses Antigravity's conversation picker when a conversation is not mounted in the virtualized
    /// sidebar DOM. Opens via the Hub's `"Search Conversations"` `AXButton` first (pure AX, avoiding
    /// `CGEvent` keyboard focus / IME / guest-browser pitfalls, with `⌘K` as secondary fallback),
    /// locates the `AXApplicationDialog` directly in the Hub `AXWebArea` via short-circuiting BFS
    /// (so `kAXFocusedUIElement` staying on the toolbar button does not hide the open picker),
    /// leaves unrelated Hub modals (Settings, Delete, Rename) untouched, and prefixes `conversations:`
    /// so both Unified Search and prefix-colliding titles stay scoped to Conversations.
    private static func openViaPicker(app: AXUIElement, pid: pid_t, conversationId: String,
                                      title: String, project: String?, hasUnknownProject: Bool,
                                      windowProject: String?, generation: UInt64) -> AXUIElement? {
        let windows = realWindows(of: app)
        guard !windows.isEmpty else { return nil }

        // Prefer windows hosting a Hub WebArea (skipping DevTools / non-Hub windows), evaluating
        // each window's dialog state once: reuse an already-open picker, else pick a free Hub
        // window (preferring the target project), and bail if every Hub window has another modal.
        let hubWindows = windows.filter { !prioritizedHubWebAreas(in: $0).isEmpty }
        let candidates = hubWindows.isEmpty ? windows : hubWindows
        let scanned = candidates.map { (window: $0, state: hubDialogState(in: $0, app: app, generation: generation)) }
        guard isCurrent(generation) else { return nil }

        let chosen = scanned.first(where: { $0.state.isPicker })
            ?? windowProject.flatMap { p in
                scanned.first { $0.state.isNone && (attr($0.window, kAXTitleAttribute) as? String)?.localizedCaseInsensitiveContains(p) == true }
            }
            ?? scanned.first(where: { $0.state.isNone })
        guard let (window, initialState) = chosen else {
            // Every Hub window currently has an unrelated modal (Settings, Delete, Rename): leave it alone.
            return nil
        }
        raise(window, in: app)

        var openedHere = false
        var picker: (dialog: AXUIElement, field: AXUIElement)?
        switch initialState {
        case .picker(let dialog, let field):
            picker = (dialog, field)
        case .otherModal:
            return nil
        case .none:
            // Primary: press the Hub toolbar's "Search Conversations" button directly via AX.
            if let btn = findHubSearchButton(in: window),
               AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success {
                openedHere = true
                picker = waitForHubPicker(in: window, app: app, attempts: 14, generation: generation)
            }
            // Fallback: ⌘K only if the toolbar button wasn't found or didn't open the picker.
            if picker == nil {
                guard isCurrent(generation) else {
                    if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
                    return nil
                }
                var front = isFrontmost(app)
                if !front {
                    for _ in 0..<10 {
                        guard isCurrent(generation) else {
                            if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
                            return nil
                        }
                        usleep(40_000)
                        if isFrontmost(app) { front = true; break }
                    }
                }
                // Re-check before posting ⌘K: if the button press finished mounting late, adopt it.
                switch hubDialogState(in: window, app: app, generation: generation) {
                case .picker(let dialog, let field):
                    picker = (dialog, field)
                case .otherModal:
                    return nil
                case .none:
                    if front, !isFocusedInGuestWebArea(of: app, in: window) {
                        postKey(0x28, flags: .maskCommand, to: pid)
                        openedHere = true
                        picker = waitForHubPicker(in: window, app: app, attempts: 10, generation: generation)
                    }
                }
            }
        }

        guard let (dialog, field) = picker else {
            if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
            return nil
        }

        guard isCurrent(generation) else {
            if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
            return nil
        }

        // Always prefix `conversations:`: Antigravity strips only the leading `conversations:` token
        // even when already in Conversations scope, keeping Unified Search and prefix-colliding
        // titles (`Search: ...`, `Files: ...`, `> ...`) scoped to Conversations.
        let query = AntigravityPickerMatch.query(forTitle: title)
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString) == .success else {
            if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
            return nil
        }

        // Wait for search results (FTS / Redux cache) and activate the matching row inside the dialog.
        var activationAttempts = 0
        for attempt in 0..<14 {
            usleep(80_000)
            guard isCurrent(generation) else {
                if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
                return nil
            }
            let rows = pickerRows(in: dialog, excluding: field)
            let candidates = rows.map { row in
                AntigravityPickerMatch.Candidate(rowText: elementText(row), childTexts: rowChildTexts(row))
            }
            if let idx = AntigravityPickerMatch.bestIndex(
                candidates: candidates,
                title: title,
                project: project,
                hasUnknownProject: hasUnknownProject,
                allowFallback: attempt >= 4
            ) {
                activationAttempts += 1
                let match = rows[idx]
                if pressElementOrAncestor(match, within: dialog) {
                    if waitForPickerActivation(app: app, window: window, conversationId: conversationId,
                                               title: title, generation: generation) {
                        return window
                    }
                    guard isCurrent(generation) else {
                        if openedHere { closePickerIfOpen(in: window, app: app, pid: pid) }
                        return nil
                    }
                    // If AXPress only highlighted the row (`aria-activedescendant`), confirm with Return.
                    if isFrontmost(app),
                       let focused = focusedElement(of: app),
                       ancestorDialog(of: focused).map({ CFEqual($0, dialog) }) == true,
                       (CFEqual(focused, match) || AntigravityPickerMatch.score(
                           rowText: elementText(focused),
                           childTexts: rowChildTexts(focused),
                           title: title,
                           project: project,
                           hasUnknownProject: hasUnknownProject
                       ) != nil) {
                        postKey(0x24, flags: [], to: pid)
                        if waitForPickerActivation(app: app, window: window, conversationId: conversationId,
                                                   title: title, generation: generation) {
                            return window
                        }
                    }
                }
                if activationAttempts >= 2 { break }
            }
        }
        // Leave Antigravity clean only if we opened the picker and it is still open.
        if openedHere {
            closePickerIfOpen(in: window, app: app, pid: pid)
        }
        return nil
    }

    /// Activates the `/btw` side-question tab (`agy-aux-tab`) inside the host conversation's right
    /// side panel. Expands a collapsed side panel (`Toggle Side Panel`, `AXExpanded == false`) when
    /// needed, and collapses it back if no matching tab exists there.
    private static func selectSideQuestionTab(in window: AXUIElement, conversationId: String, hostTitle: String?,
                                              sideQuestionTitle: String, alreadyOnHost: Bool, generation: UInt64) {
        if !alreadyOnHost {
            var navigated = false
            for _ in 0..<10 {
                guard isCurrent(generation) else { return }
                usleep(80_000)
                if windowShowsConversation(window, id: conversationId, title: hostTitle) { navigated = true; break }
            }
            guard navigated else { return }
        }

        let needle = sideQuestionTitle.lowercased()
        var didExpand = false
        for attempt in 0..<6 {
            guard isCurrent(generation) else { return }
            if attempt > 0 { usleep(100_000) }
            guard isCurrent(generation) else { return }
            var found: (button: AXUIElement, active: Bool)?
            var toggleButton: AXUIElement?
            var visited = 0
            scanAuxPane(in: window, titleLower: needle, depth: 0, visited: &visited, found: &found, toggleButton: &toggleButton)

            if let found {
                guard isCurrent(generation) else { return }
                if !found.active {
                    AXUIElementPerformAction(found.button, kAXPressAction as CFString)
                }
                return
            }
            if !didExpand, attempt >= (alreadyOnHost ? 0 : 1), let toggle = toggleButton,
               (attr(toggle, kAXEnabledAttribute) as? Bool) != false,
               (attr(toggle, "AXExpanded") as? Bool) == false {
                guard isCurrent(generation) else { return }
                if AXUIElementPerformAction(toggle, kAXPressAction as CFString) == .success {
                    didExpand = true
                }
            }
        }

        // If we expanded a collapsed side panel and still found no matching tab (e.g. tab was closed),
        // restore the collapsed state cleanly.
        if didExpand, isCurrent(generation) {
            var unused: (button: AXUIElement, active: Bool)?
            var toggleButton: AXUIElement?
            var visited = 0
            scanAuxPane(in: window, titleLower: needle, depth: 0, visited: &visited, found: &unused, toggleButton: &toggleButton)
            if let toggle = toggleButton, (attr(toggle, "AXExpanded") as? Bool) == true {
                AXUIElementPerformAction(toggle, kAXPressAction as CFString)
            }
        }
    }

    private static func scanAuxPane(in e: AXUIElement, titleLower: String, depth: Int, visited: inout Int,
                                    found: inout (button: AXUIElement, active: Bool)?,
                                    toggleButton: inout AXUIElement?) {
        guard depth <= 40, visited < 25_000, found == nil else { return }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if let desc = attr(e, kAXDescriptionAttribute) as? String {
            if desc == "Sidebar" { return }
            if toggleButton == nil, role == (kAXButtonRole as String), desc == "Toggle Side Panel" {
                toggleButton = e
                return
            }
        }
        if let cls = attr(e, "AXDOMClassList") as? [String], cls.contains("agy-aux-tab") {
            let active = cls.contains("bg-secondary")
            for child in children(e) {
                guard (attr(child, kAXRoleAttribute) as? String) == (kAXButtonRole as String) else { continue }
                if let label = auxTabLabel(child), label.lowercased() == titleLower {
                    found = (child, active)
                    return
                }
            }
            return
        }
        if let role, leafRoles.contains(role) { return }
        for child in children(e) {
            scanAuxPane(in: child, titleLower: titleLower, depth: depth + 1, visited: &visited,
                        found: &found, toggleButton: &toggleButton)
            if found != nil { return }
        }
    }

    private static func auxTabLabel(_ button: AXUIElement) -> String? {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = (attr(button, key) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return firstStaticText(in: button, depth: 0)
    }

    private static func firstStaticText(in e: AXUIElement, depth: Int) -> String? {
        guard depth <= 4 else { return nil }
        if (attr(e, kAXRoleAttribute) as? String) == (kAXStaticTextRole as String),
           let s = (attr(e, kAXValueAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        for child in children(e) {
            if let s = firstStaticText(in: child, depth: depth + 1) { return s }
        }
        return nil
    }

    private static func isFrontmost(_ app: AXUIElement) -> Bool {
        (attr(app, kAXFrontmostAttribute) as? Bool) == true
    }

    private static func realWindows(of app: AXUIElement) -> [AXUIElement] {
        let all = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        return all.filter { (attr($0, kAXRoleAttribute) as? String) == (kAXWindowRole as String) }
    }

    private static func focusedElement(of app: AXUIElement) -> AXUIElement? {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v else { return nil }
        return (v as! AXUIElement)
    }

    private static func enclosingWebArea(of e: AXUIElement) -> AXUIElement? {
        var cur = e
        for _ in 0..<64 {
            let role = attr(cur, kAXRoleAttribute) as? String
            if role == "AXWebArea" { return cur }
            if role == (kAXWindowRole as String) { return nil }
            var pv: AnyObject?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &pv) == .success, let pv else { return nil }
            cur = pv as! AXUIElement
        }
        return nil
    }

    private static func isFocusedInGuestWebArea(of app: AXUIElement, in window: AXUIElement) -> Bool {
        guard let focused = focusedElement(of: app),
              let area = enclosingWebArea(of: focused) else { return false }
        if !isLocalOrigin(area) { return true }
        if hubTitleMatch(area) { return false }
        return !prioritizedHubWebAreas(in: window).contains { CFEqual($0, area) }
    }

    private static func ancestorDialog(of e: AXUIElement) -> AXUIElement? {
        var cur = e
        for _ in 0..<16 {
            let role = attr(cur, kAXRoleAttribute) as? String
            let subrole = attr(cur, kAXSubroleAttribute) as? String
            if subrole == "AXApplicationDialog" || role == "AXDialog" || role == "AXSheet" { return cur }
            if role == "AXWebArea" || role == (kAXWindowRole as String) { return nil }
            var pv: AnyObject?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &pv) == .success, let pv else { return nil }
            cur = pv as! AXUIElement
        }
        return nil
    }

    private static let bfsPrunedRoles: Set<String> = [
        kAXStaticTextRole as String, kAXImageRole as String,
        kAXTextFieldRole as String, kAXTextAreaRole as String,
        kAXButtonRole as String, "AXLink", "AXHeading", "AXToolbar",
        kAXCheckBoxRole as String, kAXMenuItemRole as String,
        "AXTable", "AXList", "AXWebArea",
    ]

    /// Inspects open dialogs inside `window`'s Hub `AXWebArea`(s), distinguishing Antigravity's
    /// conversation picker from unrelated Hub modals (Settings, Delete, Rename) and ignoring
    /// embedded guest browser pages (including `localhost` dev servers).
    /// Checks `kAXFocusedUIElement` first (O(1) when focus is inside the dialog), then runs a
    /// short-circuiting shallow BFS from the Hub `AXWebArea` so modals opened via
    /// `"Search Conversations"` `AXPress` (which leaves focus on the toolbar button) are found
    /// immediately (~20 nodes) without scanning long transcripts.
    private static func hubDialogState(in window: AXUIElement, app: AXUIElement, generation: UInt64? = nil) -> HubDialogState {
        let hubAreas = prioritizedHubWebAreas(in: window)
        guard !hubAreas.isEmpty else { return .none }

        if let focused = focusedElement(of: app),
           let dialog = ancestorDialog(of: focused),
           let area = enclosingWebArea(of: dialog),
           hubAreas.contains(where: { CFEqual($0, area) }) {
            return classifyHubDialog(dialog)
        }

        var sawOtherModal = false
        for area in hubAreas {
            if let generation, !isCurrent(generation) { return .none }
            switch scanHubDialogsBFS(in: area, generation: generation) {
            case .picker(let d, let field):
                return .picker(dialog: d, field: field)
            case .otherModal:
                sawOtherModal = true
            case .none:
                break
            }
        }
        return sawOtherModal ? .otherModal : .none
    }

    private static func classifyHubDialog(_ dialog: AXUIElement) -> HubDialogState {
        var visited = 0
        if let input = findPickerInput(in: dialog, depth: 0, visited: &visited),
           isConversationPicker(dialog: dialog, field: input) {
            return .picker(dialog: dialog, field: input)
        }
        return .otherModal
    }

    private static func scanHubDialogsBFS(in area: AXUIElement, generation: UInt64?) -> HubDialogState {
        var sawOtherModal = false
        var queue: [(AXUIElement, Int)] = [(area, 0)]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 600 {
            if let generation, (visited & 0x1F) == 0, !isCurrent(generation) { return .none }
            let (cur, depth) = queue[head]
            head += 1
            visited += 1
            if depth > 0 {
                let role = attr(cur, kAXRoleAttribute) as? String
                let subrole = attr(cur, kAXSubroleAttribute) as? String
                if subrole == "AXApplicationDialog" || role == "AXDialog" || role == "AXSheet" {
                    if case .picker(let d, let field) = classifyHubDialog(cur) {
                        return .picker(dialog: d, field: field)
                    }
                    sawOtherModal = true
                    continue
                }
                if let role, bfsPrunedRoles.contains(role) { continue }
                if (attr(cur, kAXDescriptionAttribute) as? String) == "Sidebar" { continue }
            }
            guard depth < 8 else { continue }
            for child in children(cur) {
                queue.append((child, depth + 1))
            }
        }
        return sawOtherModal ? .otherModal : .none
    }

    private static func isConversationPicker(dialog: AXUIElement, field: AXUIElement) -> Bool {
        if let ph = attr(field, "AXPlaceholderValue") as? String,
           ph.localizedCaseInsensitiveContains("conversation") {
            return true
        }
        var visited = 0
        let hasList = findList(in: dialog, depth: 0, visited: &visited) != nil
        guard hasList else { return false }
        var scopeVisited = 0
        return hasConversationScopeCombo(in: dialog, excluding: field, depth: 0, visited: &scopeVisited)
    }

    private static func hasConversationScopeCombo(in e: AXUIElement, excluding field: AXUIElement, depth: Int, visited: inout Int) -> Bool {
        guard depth <= 5, visited < 80 else { return false }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if role == "AXComboBox", !CFEqual(e, field),
           let val = (attr(e, kAXValueAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           val == "conversations" || val == "all" {
            return true
        }
        if role == "AXList" || role == (kAXStaticTextRole as String) || role == (kAXImageRole as String) { return false }
        for child in children(e) {
            if hasConversationScopeCombo(in: child, excluding: field, depth: depth + 1, visited: &visited) { return true }
        }
        return false
    }

    private static func waitForHubPicker(in window: AXUIElement, app: AXUIElement,
                                         attempts: Int, generation: UInt64) -> (dialog: AXUIElement, field: AXUIElement)? {
        for _ in 0..<attempts {
            guard isCurrent(generation) else { return nil }
            usleep(50_000)
            if let pair = hubDialogState(in: window, app: app, generation: generation).pickerPair { return pair }
        }
        return nil
    }

    private static func waitForPickerActivation(app: AXUIElement, window: AXUIElement,
                                                conversationId: String, title: String,
                                                generation: UInt64) -> Bool {
        var closedPolls = 0
        for _ in 0..<8 {
            guard isCurrent(generation) else { return false }
            usleep(50_000)
            if windowShowsConversation(window, id: conversationId, title: title) { return true }
            if hubDialogState(in: window, app: app, generation: generation).isPicker {
                closedPolls = 0
            } else {
                closedPolls += 1
                if closedPolls >= 3 { return true }
            }
        }
        return false
    }

    /// Closes a picker we opened, only when Antigravity is frontmost, waiting briefly for focus and
    /// dismissal so a subsequent queued jump on `jumpQueue` cannot race against an async Escape.
    private static func closePickerIfOpen(in window: AXUIElement, app: AXUIElement, pid: pid_t) {
        guard case .picker(_, let field) = hubDialogState(in: window, app: app) else { return }
        guard isFrontmost(app) else { return }
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(30_000)
        postKey(0x35, flags: [], to: pid)
        for _ in 0..<4 {
            usleep(40_000)
            if !hubDialogState(in: window, app: app).isPicker { return }
        }
    }

    /// Finds the search input inside Antigravity's picker dialog (`AXComboBox` with non-empty
    /// placeholder `"Search for conversations..."`, distinguishing it from the scope selector `AXComboBox`).
    private static func findPickerInput(in e: AXUIElement, depth: Int, visited: inout Int) -> AXUIElement? {
        guard depth <= 8, visited < 200 else { return nil }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if role == "AXComboBox" || role == (kAXTextFieldRole as String) || role == "AXSearchField" {
            if let ph = (attr(e, "AXPlaceholderValue") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ph.isEmpty {
                return e
            }
        }
        if role == "AXList" || role == (kAXStaticTextRole as String) || role == (kAXImageRole as String) { return nil }
        for child in children(e) {
            if let hit = findPickerInput(in: child, depth: depth + 1, visited: &visited) { return hit }
        }
        return nil
    }

    /// Returns Hub `AXWebArea`s in `w`, preferring local-origin Antigravity Hub areas over generic
    /// localhost fallback areas so embedded guest webpages and local dev servers cannot masquerade
    /// as the Hub.
    private static func prioritizedHubWebAreas(in w: AXUIElement) -> [AXUIElement] {
        var webAreas: [AXUIElement] = []
        collectWebAreas(in: w, depth: 0, out: &webAreas)
        let titleMatched = webAreas.reversed().filter(hubTitleMatch)
        if !titleMatched.isEmpty { return titleMatched }
        let localAreas = webAreas.reversed().filter(isLocalLoopbackURL)
        return localAreas.sorted { hubURLPriority($0) > hubURLPriority($1) }
    }

    private static func findHubSearchButton(in w: AXUIElement) -> AXUIElement? {
        for area in prioritizedHubWebAreas(in: w) {
            var visited = 0
            if let btn = findButton(in: area, description: "Search Conversations", depth: 0, visited: &visited) {
                return btn
            }
        }
        return nil
    }

    private static func isLocalOrigin(_ area: AXUIElement) -> Bool {
        guard let raw = linkURL(area)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        guard let u = URL(string: raw), let host = u.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private static func isLocalLoopbackURL(_ area: AXUIElement) -> Bool {
        guard let raw = linkURL(area), let u = URL(string: raw), let host = u.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private static func hubURLPriority(_ area: AXUIElement) -> Int {
        guard let raw = linkURL(area), let u = URL(string: raw) else { return 0 }
        var score = 0
        if SessionState.antigravityConversationId(fromURL: raw) != nil { score += 4 }
        if u.scheme?.lowercased() == "https" && u.host == "127.0.0.1" { score += 2 }
        return score
    }

    private static func hubTitleMatch(_ area: AXUIElement) -> Bool {
        guard isLocalOrigin(area), let title = attr(area, kAXTitleAttribute) as? String else { return false }
        return title == "Antigravity" || title.hasSuffix(" - Antigravity")
    }

    private static func findButton(in e: AXUIElement, description: String, depth: Int, visited: inout Int) -> AXUIElement? {
        guard depth <= 20, visited < 4_000 else { return nil }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if let desc = attr(e, kAXDescriptionAttribute) as? String {
            if desc == "Sidebar" { return nil }
            if role == (kAXButtonRole as String), desc == description { return e }
        }
        if let role, leafRoles.contains(role) { return nil }
        for child in children(e) {
            if let hit = findButton(in: child, description: description, depth: depth + 1, visited: &visited) { return hit }
        }
        return nil
    }

    /// Collects clickable option rows from the picker's `AXList`, unwrapping non-clickable section groups.
    private static func pickerRows(in dialog: AXUIElement, excluding field: AXUIElement) -> [AXUIElement] {
        var visited = 0
        guard let list = findList(in: dialog, depth: 0, visited: &visited) else { return [] }
        var out: [AXUIElement] = []
        collectPickerRows(in: list, excluding: field, depth: 0, out: &out)
        return out
    }

    private static func findList(in e: AXUIElement, depth: Int, visited: inout Int) -> AXUIElement? {
        guard depth <= 8, visited < 300 else { return nil }
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String
        if role == "AXList" { return e }
        if let role, leafRoles.contains(role) { return nil }
        for child in children(e) {
            if let hit = findList(in: child, depth: depth + 1, visited: &visited) { return hit }
        }
        return nil
    }

    private static func collectPickerRows(in e: AXUIElement, excluding field: AXUIElement, depth: Int, out: inout [AXUIElement]) {
        guard depth <= 4, out.count < 200 else { return }
        for child in children(e) {
            if CFEqual(child, field) { continue }
            let role = attr(child, kAXRoleAttribute) as? String
            if role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) || role == "AXComboBox" { continue }
            let subrole = attr(child, kAXSubroleAttribute) as? String
            if role == (kAXGroupRole as String),
               subrole == "AXApplicationGroup" || !supportsAction(child, kAXPressAction as String) {
                collectPickerRows(in: child, excluding: field, depth: depth + 1, out: &out)
            } else {
                out.append(child)
            }
        }
    }

    private static func supportsAction(_ e: AXUIElement, _ action: String) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(e, &names) == .success, let list = names as? [String] else { return false }
        return list.contains(action)
    }

    private static func elementText(_ e: AXUIElement) -> String? {
        for key in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = (attr(e, key) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    private static func rowChildTexts(_ row: AXUIElement) -> [String] {
        var out: [String] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth <= 3, out.count < 16 else { return }
            for child in children(e) {
                let role = attr(child, kAXRoleAttribute) as? String
                // Skip inline action buttons (e.g. Delete / Unarchive on archived rows).
                if role == (kAXButtonRole as String) { continue }
                if role == (kAXStaticTextRole as String) {
                    if let s = (attr(child, kAXValueAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        out.append(s)
                    }
                } else {
                    walk(child, depth + 1)
                }
            }
        }
        walk(row, 0)
        return out
    }

    private static func pressElementOrAncestor(_ el: AXUIElement, within stopAt: AXUIElement) -> Bool {
        var cur = el
        for _ in 0..<5 {
            if CFEqual(cur, stopAt) { break }
            let role = attr(cur, kAXRoleAttribute) as? String
            if role == "AXList" || role == "AXWebArea" || role == (kAXWindowRole as String) { break }
            if AXUIElementPerformAction(cur, kAXPressAction as CFString) == .success { return true }
            var pv: AnyObject?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &pv) == .success, let pv else { break }
            cur = pv as! AXUIElement
        }
        return false
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags, to pid: pid_t) {
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            ev.flags = flags
            ev.postToPid(pid)
        }
    }

    private static func linkURL(_ e: AXUIElement) -> String? {
        (attr(e, kAXURLAttribute) as? URL)?.absoluteString
            ?? (attr(e, kAXURLAttribute) as? NSURL)?.absoluteString
            ?? (attr(e, kAXURLAttribute) as? String)
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}
