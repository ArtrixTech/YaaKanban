import AppKit
import Foundation
import Observation
import YaaCore
import YaaIntegrations

/// Owns all session state on the main actor. Socket requests, scanners and timers feed it.
@MainActor @Observable
final class AppModel {
    private(set) var sessions: [String: SessionState] = [:] { didSet { sessionsVersion &+= 1 } }
    let settings = Preferences()
    let paths = Paths()

    @ObservationIgnored private var store: Store?
    /// Reports, computed off the main thread on a connection of their own.
    @ObservationIgnored private var reportQueue: ReportQueue?
    @ObservationIgnored private var server: SocketServer?
    /// A blocked permission hook. `token` ties the expiry timer to this request only.
    private struct PendingReply {
        let token = UUID()
        let requestId: String?
        let send: (Data?) -> Void
    }
    /// Observed: `canDecide` shows the approve buttons from it.
    private var pendingReplies: [String: PendingReply] = [:]
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private let usageTracker = UsageTracker()
    @ObservationIgnored let notifier = Notifier()
    @ObservationIgnored lazy var jumper = TerminalJumper(settings: settings)
    @ObservationIgnored private let scanner = ClaudeSessionScanner()
    @ObservationIgnored private let antigravityIndex = AntigravityIndex()
    @ObservationIgnored private let cursorIndex = CursorIndex()
    @ObservationIgnored private let deepseekIndex = DeepSeekIndex()
    /// Opt-in anonymous daily reports (off unless the user turned them on).
    let telemetry: TelemetryReporter
    let updater = Updater()

    private var listenError: String?
    private var historyError: String?
    var isListening: Bool { server != nil }
    var serverError: String? { listenError ?? historyError }
    /// Installed integrations whose hooks the agent will not run yet, with what the user has to do.
    private(set) var integrationIssues: [AgentKind: [String]] = [:]
    /// Agents found on this Mac without our hooks: their sessions show only what a scan can see.
    private(set) var unhookedAgents: Set<AgentKind> = []
    /// Newly detected supported agents without hooks yet, surfaced as a dismissible reminder.
    private(set) var pendingNewAgents: [AgentKind] = []
    /// Outcome of the latest integration install/uninstall (shown in Settings › Agent integrations).
    var integrationMessage: String?
    /// User-defined custom agent profiles loaded from `paths.customAgents`.
    private(set) var customAgents: [CustomAgent] = []
    /// No integration installed at all: the panel and menu point to the setup guide.
    private(set) var noIntegrations = false
    /// Opens the setup guide once launch is done: a first launch with nothing connected.
    @ObservationIgnored private(set) var showSetupAtLaunch = false
    /// Agents that have reached YaaKanban through their hooks (the setup guide's check).
    var connectedAgents: Set<AgentKind> { Set(sessions.values.filter(\.hooked).map(\.agent)) }
    /// Debug hook: render windows to PNGs (`yaak snapshot <dir>`), for verification without screen recording.
    @ObservationIgnored var onSnapshot: ((URL) -> Void)?
    /// Session selected in the main window, or `overview` (the home page) or `settingsPage`.
    var selection: String? = AppModel.overview
    static let overview = "overview"
    static let settingsPage = "settings"
    /// The tab the Settings page shows, so a link elsewhere can open the one it means.
    var settingsTab = SettingsView.Tab.agents

    init() {
        telemetry = TelemetryReporter(paths: paths)
        telemetry.build = { [unowned self] day, counts, id in telemetryReport(day: day, counts: counts, installId: id) }
    }

    // MARK: Derived views

    /// Active sessions for the floating panel; idle and ended ones only for a while (24 h by default).
    /// Sub-agents of a session on the board show inside its card instead; one waiting on the user
    /// shows its parent as waiting too, since the whole call is held up; one still running keeps a
    /// parent whose turn ended running, since its result is not in yet. A sub-agent whose parent is
    /// not on the board (it never reported, or has left) gets no card unless it waits on the user.
    var activeSessions: [SessionState] { derived.active }

    /// Sessions with a sub-agent still running: a finished turn of theirs is not ready to review.
    private var workingParents: Set<String> { derived.working }

    /// Live sub-agent sessions of `key`, oldest first.
    func subagents(of key: String) -> [SessionState] { derived.children[key] ?? [] }

    /// What the boards derive from `sessions`. Views read it hundreds of times a redraw and the
    /// history holds hundreds of sessions, so it is worked out once per change, not per read.
    private struct Derived {
        var version: Int
        var pinned: [String]
        var linger: TimeInterval
        /// When time alone next moves a session on or off the boards.
        var expires: Date
        var index: LiveIndex
        var live: Set<String>
        var working: Set<String>
        var active: [SessionState]
        var children: [String: [SessionState]]
        /// A Claude Code session waits on the user (the 1 Hz PID-file poll runs only then).
        var claudeWaiting: Bool
    }

    /// What `isLive` looks up, gathered in one pass instead of searched for each session.
    private struct LiveIndex {
        var pinned: Set<String> = []
        var linger: TimeInterval = 0
        /// Top-level sessions by agent process.
        var byPid: [Int32: [(id: String, startedAt: Date)]] = [:]
    }

    /// Bumped on every change to `sessions`, which a struct this size cannot cheaply compare.
    @ObservationIgnored private var sessionsVersion = 0
    @ObservationIgnored private var derivedCache: Derived?
    /// Bumped by the tick when time alone has moved a session on or off the boards: nothing in
    /// `sessions` changed then, yet the views that read the boards must update.
    private var boardClock = 0
    /// The earliest `expires` of any derivation since the last bump. A read after it works out
    /// the boards anew but tells no view, so the tick bumps `boardClock` once it has passed.
    @ObservationIgnored private var boardsExpire = Date.distantFuture

    private var derived: Derived {
        // Read for observation: a view reading the boards updates when either changes.
        _ = boardClock
        _ = sessions
        let now = Date(), pinned = settings.pinned, linger = settings.idleVisibleSeconds
        if let d = derivedCache, d.version == sessionsVersion, d.pinned == pinned, d.linger == linger,
           now < d.expires { return d }
        let d = makeDerived(now: now, pinned: pinned, linger: linger)
        derivedCache = d
        boardsExpire = min(boardsExpire, d.expires)
        return d
    }

    private func makeDerived(now: Date, pinned: [String], linger: TimeInterval) -> Derived {
        var index = LiveIndex(pinned: Set(pinned), linger: linger)
        for s in sessions.values where s.parentId == nil {
            if let pid = s.agentPid { index.byPid[pid, default: []].append((s.id, s.startedAt)) }
        }
        var expires = Date.distantFuture
        let live = sessions.values.filter { isLive($0, now: now, index: index, expires: &expires) }
        let shown = Set(live.map(\.id))
        let working = Set(sessions.values.filter { $0.status == .running && $0.dismissedAt == nil }.compactMap(\.parentId))
        var children: [String: [SessionState]] = [:]
        for s in live { if let p = s.parentId { children[p, default: []].append(s) } }
        for k in children.keys { children[k]?.sort { $0.startedAt < $1.startedAt } }
        var waiting: [String: SessionState] = [:]
        for c in live where c.status == .needsInput { if let p = c.parentId { waiting[p] = c } }
        let active = sorted(live.compactMap { s in
            if let p = s.parentId, shown.contains(p) || s.status != .needsInput { return nil }
            if let c = waiting[s.id], s.status != .needsInput {
                var shownAs = s
                shownAs.status = .needsInput
                shownAs.needsInputMessage = c.needsInputMessage
                shownAs.needsInputSince = c.needsInputSince
                return shownAs
            }
            guard s.status == .idle, working.contains(s.id) else { return s }
            var shownAs = s
            shownAs.status = .running
            return shownAs
        })
        let claudeWaiting = sessions.values.contains { $0.agent == .claudeCode && $0.status == .needsInput && $0.dismissedAt == nil }
        return Derived(version: sessionsVersion, pinned: pinned, linger: linger, expires: expires, index: index,
                       live: shown, working: working, active: active, children: children, claudeWaiting: claudeWaiting)
    }

    /// Whether `s` is on the boards at `now`. `expires` is lowered to when a time limit that
    /// decided it runs out, after which the answer may differ.
    private func isLive(_ s: SessionState, now: Date, index: LiveIndex, expires: inout Date) -> Bool {
        // A session joins the boards with its first message, so an unused one never lingers.
        if s.dismissedAt != nil || s.isUnstarted { return false }
        // A pin keeps it until the user unpins or ends it.
        if s.parentId == nil, index.pinned.contains(s.id) { return true }
        func until(_ limit: Date) -> Bool {
            guard now < limit else { return false }
            expires = min(expires, limit)
            return true
        }
        switch s.status {
        // However it ended (an exit, or a terminal crash that looks just like one), the conversation
        // lingers like a reviewed card so it can be resumed, unless the same process went on with a
        // new session (`/clear`, `/new`).
        case .ended:
            if s.parentId != nil || !until(s.quietSince.addingTimeInterval(index.linger)) { return false }
            // Moved into a background job: the job's own session shows the conversation.
            if let job = s.parkedIn, sessions.values.contains(where: {
                $0.agent == s.agent && $0.id != s.id && $0.sessionId.hasPrefix(job)
            }) { return false }
            // One process may host sibling sessions (OpenCode, the Codex app): only a top-level
            // session started after this one's last event (or its restore) replaced it.
            guard let pid = s.agentPid else { return true }
            let since = max(s.lastEventAt, s.restoredAt ?? s.lastEventAt)
            return !(index.byPid[pid] ?? []).contains { $0.id != s.id && $0.startedAt >= since }
        // Unreviewed results stay until looked at; reviewed ones fade out after a while.
        // A sub-agent's result is its parent's business, so it only lingers briefly.
        case .idle:
            if s.parentId != nil { return until(s.lastEventAt.addingTimeInterval(Self.subagentLinger)) }
            return s.unreadSince != nil || until(s.quietSince.addingTimeInterval(index.linger))
        default: return true
        }
    }

    static let subagentLinger: TimeInterval = 60

    /// A session's status as the user sees it: one that has left the boards (retention over, or
    /// ended on the panel) is ended, whatever the agent did.
    func display(_ s: SessionState) -> DisplayStatus {
        let d = derived
        if s.parentId == nil {
            // Not one of `sessions` (a removed one still on screen): judged on its own.
            var unused = Date.distantFuture
            let live = sessions[s.id] != nil ? d.live.contains(s.id) : isLive(s, now: Date(), index: d.index, expires: &unused)
            if !live { return .ended }
        }
        return s.status == .idle && d.working.contains(s.id) ? .running : s.display
    }

    var allSessions: [SessionState] { sorted(sessions.values.filter { !$0.isUnstarted }) }

    @ObservationIgnored private var boardCache: (active: [SessionState], manual: [String], pinned: [String],
                                                 placed: [String: Board.Placement], board: [SessionState])?

    /// Active sessions as the boards show them: most urgent first, then the user's order or start order.
    var board: [SessionState] {
        let active = activeSessions, manual = settings.manualOrder, pinned = settings.pinned, placed = settings.placed
        if let c = boardCache, c.active == active, c.manual == manual, c.pinned == pinned, c.placed == placed { return c.board }
        let b = Board.ordered(active, manualOrder: manual, pinned: pinned, placed: placed)
        boardCache = (active, manual, pinned, placed, b)
        return b
    }

    func isPinned(_ key: String) -> Bool { settings.pinned.contains(key) }

    /// Pins a session above every status, or unpins it.
    func togglePin(_ key: String) {
        if isPinned(key) { settings.pinned.removeAll { $0 == key } } else { settings.pinned.insert(key, at: 0); telemetry.count(.pin) }
    }

    /// The sessions `id` can trade places with on the board, itself included (see `Board.lane`).
    func lane(of id: String) -> [String] { Board.lane(of: id, board: board, pinned: settings.pinned) }

    /// Puts `id` at index `slot` of `lane` (as `lane(of:)` gave it): the pinned order, the
    /// manual order, or for a finished session a freshness between its new neighbours'.
    func reorder(_ id: String, to slot: Int, in lane: [String]) {
        guard let from = lane.firstIndex(of: id), slot != from, let s = sessions[id] else { return }
        var rest = lane.filter { $0 != id }
        guard rest.indices.contains(slot) || slot == rest.count else { return }
        if isPinned(id) {
            rest.insert(id, at: slot)
            settings.pinned = rest + settings.pinned.filter { !lane.contains($0) }
        } else if Board.keepsManualOrder(s.display) {
            settings.manualOrder = Board.move([id], before: slot < rest.count ? rest[slot] : nil,
                                              board: board.map(\.id), manualOrder: settings.manualOrder)
        } else {
            let fresh = { (i: Int) in rest.indices.contains(i) ? self.sessions[rest[i]].map { Board.freshness($0, placed: self.settings.placed) } : nil }
            settings.placed[id] = Board.placement(between: fresh(slot - 1), and: fresh(slot), now: Date())
        }
    }

    /// Sessions the user has not ended; counts and badges ignore the rest.
    private var visible: [SessionState] { sessions.values.filter { $0.dismissedAt == nil } }
    var attentionCount: Int { visible.filter { $0.status.needsAttention }.count }
    /// Sessions waiting on the user: blocked, stuck, or finished and not yet reviewed.
    var pendingCount: Int {
        let working = workingParents
        return sessions.values.filter { Self.wantsUser($0) && !($0.status == .idle && working.contains($0.id)) }.count
    }
    static func wantsUser(_ s: SessionState) -> Bool {
        s.dismissedAt == nil && (s.status.needsAttention || s.display == .review)
    }
    var hasStuck: Bool { visible.contains { $0.status == .stuck } }
    var hasNeedsInput: Bool { visible.contains { $0.status == .needsInput } }
    var reviewCount: Int {
        let working = workingParents
        return visible.filter { $0.display == .review && !($0.status == .idle && working.contains($0.id)) }.count
    }
    var runningCount: Int { visible.filter { $0.status == .running }.count }

    /// History order: most recent first.
    private func sorted(_ list: [SessionState]) -> [SessionState] {
        list.sorted { $0.lastEventAt > $1.lastEventAt }
    }

    // MARK: Lifecycle

    func start() {
        _ = Self.yaakPath
        customAgents = CustomAgentStore.load(from: paths.customAgents)
        do {
            let store = try Store(path: paths.database)
            let history = try store.loadAll()
            self.store = store
            let now = Date()
            for var s in history {
                // Codex background calls recorded before they were filtered out.
                if Normalizer.isCodexBackground(s.agent, transcriptPath: s.transcriptPath) { try? store.delete(id: s.id); continue }
                if Store.purgeDetails(&s, now: now) {
                    do { try store.save(s) }
                    catch {
                        historyError = "Cannot trim history: \(error)"
                        markUnsaved(s.id)
                    }
                }
                sessions[s.id] = s
            }
            reportQueue = (try? Store(readingFrom: paths.database)).map(ReportQueue.init)
        } catch {
            historyError = "History unavailable: \(error)"
        }
        syncAllAntigravityMetadata(alert: false)
        syncAllDeepSeekSubagents()
        beginActivity()
        // Sessions that were live when the app quit may have ended meanwhile.
        tick()
        syncLanes()

        do {
            try FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true)
            let server = SocketServer(path: paths.socket.path) { [weak self] line, reply in
                Task { @MainActor in self?.handle(line: line, reply: reply) }
            }
            try server.start()
            self.server = server
        } catch {
            listenError = "Cannot listen on \(paths.socket.path): \(error)"
        }
        replaySpool(alert: false)
        reconcileCursorMigrations()

        notifier.onAction = { [weak self] key, requestId, action in
            self?.handleNotificationAction(key: key, requestId: requestId, action: action)
        }
        notifier.onNewAgentAction = { [weak self] action in
            self?.handleNewAgentNotification(action)
        }
        notifier.setUp()

        checkIntegrations(notifyNewAgents: false)
        if !settings.setupDone {
            // Someone who already connected agents (an older version) needs no guide.
            if noIntegrations { showSetupAtLaunch = true } else { settings.setupDone = true }
        }
        // Settle pending new-agent reminders now that `setupDone` is finalized, and post any
        // system notification only after notification authorization has been requested.
        if !showSetupAtLaunch {
            checkIntegrations(notifyNewAgents: false)
            notifier.requestAuthorization { [weak self] _ in
                Task { @MainActor in self?.checkIntegrations() }
            }
        }
        timers.append(Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        })
        // Authorization happens in the agent, out of our sight; a minute is soon enough to notice.
        timers.append(Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIntegrations() }
        })
        timers.append(Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        })
        // Common modes: keep going while a dialog or menu is open.
        for t in timers { RunLoop.main.add(t, forMode: .common) }
        let recentCursorKeys = sorted(sessions.values.filter { $0.agent == .cursor }).prefix(20).map(\.id)
        let recentDeepSeekKeys = sorted(sessions.values.filter { $0.agent == .deepseek }).prefix(20).map(\.id)
        scan(extraCursorKeys: recentCursorKeys, extraDeepSeekKeys: recentDeepSeekKeys)

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.awaySince = self?.awaySince ?? Date() }
        }
        // Notice newly installed agent apps shortly after their first launch creates their config directory.
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bid = app.bundleIdentifier, Self.watchedAgentBundles.contains(bid) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    Task { @MainActor in self?.checkIntegrations() }
                }
            }
        }
        // Auto review: on switching apps at once, then every second while a terminal is in front.
        // Also poll Claude PID files at 1 Hz while a Claude session waits on input, so approving or
        // dismissing a prompt in the terminal clears the card within a second.
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.scanWaitingClaude()
                self?.checkFocus()
            }
        }
        let focus = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.scanWaitingClaude()
                self?.checkFocus()
            }
        }
        RunLoop.main.add(focus, forMode: .common)
        timers.append(focus)
    }

    private func scanWaitingClaude() {
        // Every second: looked up, not searched for among hundreds of sessions.
        guard derived.claudeWaiting else { return }
        for ev in scanner.scan() {
            let k = SessionState.key(ev.agent, ev.sessionId)
            guard sessions[k]?.status == .needsInput else { continue }
            update(k, alert: sessions[k].map { !$0.hooked } ?? false) { SessionReducer.apply(ev, to: $0) }
        }
    }

    // MARK: Auto review

    @ObservationIgnored private var probingFocus = false

    /// Experimental: a finished turn whose pane the user has in front counts as reviewed, as if
    /// its card was clicked. Only while the user is at the Mac, and only for terminals that can
    /// say which pane is in front (`FocusWatcher`).
    private func checkFocus() {
        guard settings.autoReviewOnFocus, !probingFocus,
              let front = NSWorkspace.shared.frontmostApplication,
              let bundle = front.bundleIdentifier, FocusWatcher.terminals.contains(bundle),
              awaySince == nil, !Self.screenLocked,
              CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) < Self.awayAfter
        else { return }
        let waiting = sessions.values.filter { s in s.display == .review && !s.heldUnread && s.terminal.map { Self.focusable($0, of: s) } == true }
        guard !waiting.isEmpty else { return }
        probingFocus = true
        FocusWatcher.probe(front: front, wanted: waiting.compactMap(\.terminal)) { [weak self] focus in
            guard let self else { return }
            probingFocus = false
            for s in waiting where s.terminal.map(focus.shows) == true && sessions[s.id]?.display == .review {
                markRead(s.id)
            }
        }
    }

    /// A pane known only by its tty counts while the agent still holds that tty: once it is gone,
    /// macOS hands the tty to the next new tab.
    private static func focusable(_ t: TerminalContext, of s: SessionState) -> Bool {
        if t.isWave || t.itermSession != nil || t.weztermPane != nil || t.tmuxPane != nil { return true }
        guard let tty = t.tty, let pid = s.agentPid else { return false }
        return ProcessUtil.isAlive(pid) && ProcessUtil.tty(of: pid) == tty
    }

    private static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static let watchedAgentBundles: Set<String> = [
        TerminalJumper.antigravityBundleId, TerminalJumper.antigravityIDEBundleId,
        TerminalJumper.codexBundleId, "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
    ]

    /// Re-reads each installed integration's authorization state from the agents' own files,
    /// and spots newly installed supported agents that don't have YaaKanban hooks yet.
    func checkIntegrations(notifyNewAgents: Bool = true) {
        let home = Paths.home()
        var issues: [AgentKind: [String]] = [:]
        var unhooked: Set<AgentKind> = []
        var detected: [AgentKind] = []
        var installed = 0
        for i in Integrations.all {
            guard i.isInstalled(home: home) else {
                if i.isDetected(home: home) {
                    detected.append(i.agent)
                    unhooked.insert(i.agent)
                }
                continue
            }
            detected.append(i.agent)
            installed += 1
            let steps = i.pendingSteps(home: home)
            if !steps.isEmpty { issues[i.agent] = steps }
        }
        let loadedCustom = CustomAgentStore.load(from: paths.customAgents)
        if loadedCustom != customAgents { customAgents = loadedCustom }
        let hasCustom = !customAgents.isEmpty || sessions.values.contains { $0.agent == .custom && $0.hooked }
        let noneInstalled = installed == 0 && !hasCustom
        if issues != integrationIssues { integrationIssues = issues }
        if unhooked != unhookedAgents { unhookedAgents = unhooked }
        if noneInstalled != noIntegrations { noIntegrations = noneInstalled }

        let res = NewAgentDetector.evaluate(
            detected: detected, uninstalled: unhooked, known: settings.knownDetectedAgents,
            setupDone: settings.setupDone, remindEnabled: settings.remindNewAgents
        )
        if res.known != settings.knownDetectedAgents { settings.knownDetectedAgents = res.known }
        if res.pending != pendingNewAgents { pendingNewAgents = res.pending }

        let oldNotified = settings.notifiedNewAgents
        let pendingRaw = Set(res.pending.map(\.rawValue))
        let pruned = oldNotified.intersection(pendingRaw)
        if pruned != oldNotified { settings.notifiedNewAgents = pruned }

        if res.pending.isEmpty {
            if !oldNotified.isEmpty { notifier.withdrawNewAgentNotice() }
        } else if notifyNewAgents {
            let unnotified = res.pending.filter { !pruned.contains($0.rawValue) }
            if !unnotified.isEmpty {
                settings.notifiedNewAgents.formUnion(unnotified.map(\.rawValue))
                notifier.postNewAgents(res.pending)
            } else if pruned != oldNotified {
                // Some previously announced agent was installed/dismissed: clear the stale banner.
                notifier.withdrawNewAgentNotice()
            }
        }
    }

    /// Installs hooks for newly detected agents; opens Settings if any failed or still need approval.
    func installNewAgents(_ agents: [AgentKind]) {
        var needsSettings = false
        var messages: [String] = []
        for a in agents {
            guard let i = Integrations.named(a) else { continue }
            messages.append(applyIntegration(i, install: true))
            if unhookedAgents.contains(a) || integrationIssues[a] != nil { needsSettings = true }
        }
        if !messages.isEmpty { integrationMessage = messages.joined(separator: "\n") }
        if pendingNewAgents.isEmpty { notifier.withdrawNewAgentNotice() }
        if needsSettings {
            settingsTab = .agents
            AppWindows.open(.settings)
        }
    }

    /// Dismisses the reminder for `agents` (or all pending ones) and remembers them so they don't nag again.
    func dismissNewAgents(_ agents: [AgentKind]? = nil) {
        let targets = agents ?? pendingNewAgents
        guard !targets.isEmpty else { return }
        let hadNotified = !settings.notifiedNewAgents.isEmpty
        let ack = NewAgentDetector.acknowledge(targets, known: settings.knownDetectedAgents, pending: pendingNewAgents)
        settings.knownDetectedAgents = ack.known
        pendingNewAgents = ack.pending
        for a in targets { settings.notifiedNewAgents.remove(a.rawValue) }
        if hadNotified { notifier.withdrawNewAgentNotice() }
    }

    private func handleNewAgentNotification(_ action: Notifier.NewAgentAction) {
        notificationActedAt = Date()
        switch action {
        case .install(let agents):
            let actionable = agents.filter { pendingNewAgents.contains($0) && unhookedAgents.contains($0) }
            if actionable.isEmpty {
                settingsTab = .agents
                AppWindows.open(.settings)
            } else {
                installNewAgents(actionable)
            }
        case .openSettings:
            settingsTab = .agents
            AppWindows.open(.settings)
        }
    }

    // MARK: Custom agents

    func reloadCustomAgents() {
        let loaded = CustomAgentStore.load(from: paths.customAgents)
        if loaded != customAgents { customAgents = loaded }
        checkIntegrations()
    }

    func customAgent(for id: String?) -> CustomAgent? {
        guard let id, !id.isEmpty else { return nil }
        return customAgents.first { $0.id == id }
    }

    func customAgent(for s: SessionState) -> CustomAgent? {
        s.agent == .custom ? customAgent(for: s.customAgentId) : nil
    }

    func displayName(for kind: AgentKind, customId: String? = nil) -> String {
        guard kind == .custom else { return kind.displayName }
        return customAgent(for: customId)?.name ?? CustomAgent.defaultDisplayName(for: customId)
    }

    func displayName(for identity: AgentIdentity) -> String {
        displayName(for: identity.kind, customId: identity.customId)
    }

    func displayName(for s: SessionState) -> String {
        displayName(for: s.agent, customId: s.customAgentId)
    }

    func resumeCommand(for s: SessionState) -> String? {
        s.resumeCommand(customAgent: customAgent(for: s))
    }

    func copyResume(_ s: SessionState) {
        jumper.copyResume(s, resumeCommand: resumeCommand(for: s), agentName: displayName(for: s))
    }

    func copyContext(_ s: SessionState) {
        jumper.copyContext(s, agentName: displayName(for: s))
    }

    /// Custom agent IDs that have sent events without being registered in `custom-agents.json`.
    var unregisteredCustomIds: [String] {
        let registered = Set(customAgents.map(\.id))
        let seen = Set(sessions.values.compactMap { $0.agent == .custom ? $0.customAgentId : nil }.filter { !$0.isEmpty })
        return seen.subtracting(registered).sorted()
    }

    /// Custom agent IDs that have sent at least one hooked event.
    var connectedCustomIds: Set<String> {
        Set(sessions.values.compactMap { $0.agent == .custom && $0.hooked ? $0.customAgentId : nil })
    }

    /// Distinct custom agent identities (registered + discovered in sessions), sorted by display name.
    var customAgentIdentities: [AgentIdentity] {
        var ids = Set(customAgents.map(\.id))
        for s in sessions.values where s.agent == .custom {
            if let cid = s.customAgentId, !cid.isEmpty { ids.insert(cid) }
        }
        return ids.map { AgentIdentity(.custom, customId: $0) }
            .sorted { displayName(for: $0).localizedCaseInsensitiveCompare(displayName(for: $1)) == .orderedAscending }
    }

    func saveCustomAgent(_ agent: CustomAgent, replacingId oldId: String? = nil) throws {
        var list = customAgents
        let targetId = oldId ?? agent.id
        if let idx = list.firstIndex(where: { $0.id == targetId }) {
            let oldIcon = list[idx].icon
            if oldIcon.kind == .image, oldIcon.value != agent.icon.value {
                CustomAgentStore.removeIcon(filename: oldIcon.value, iconsDir: paths.customAgentIcons)
                CustomIconCache.remove(filename: oldIcon.value)
            }
            list[idx] = agent
        } else {
            list.append(agent)
        }
        try CustomAgentStore.save(list, to: paths.customAgents)
        customAgents = list
        checkIntegrations()
    }

    func deleteCustomAgent(id: String) throws {
        var list = customAgents
        if let idx = list.firstIndex(where: { $0.id == id }) {
            let old = list.remove(at: idx)
            if old.icon.kind == .image {
                CustomAgentStore.removeIcon(filename: old.icon.value, iconsDir: paths.customAgentIcons)
                CustomIconCache.remove(filename: old.icon.value)
            }
        }
        try CustomAgentStore.save(list, to: paths.customAgents)
        customAgents = list
        checkIntegrations()
    }

    /// Sends a synthetic mini-session through the real ingest pipeline using the agent's configured
    /// protocol (`generic` or `claude`) so the user can immediately verify appearance & alerts.
    func sendTestEvent(for agent: CustomAgent) {
        let now = Date()
        let sid = "test-\(String(UUID().uuidString.prefix(8)).lowercased())"
        let cwd = FileManager.default.homeDirectoryForCurrentUser.path
        let prompt = String(localized: "Test connection for \(agent.name)")
        let reply = String(localized: "Connected! Events from \(agent.name) are arriving normally.")
        let events: [(String, Date, [String: JSONValue])]
        switch agent.protocol {
        case .generic:
            events = [
                ("session_start", now.addingTimeInterval(-3), ["session_id": .string(sid), "cwd": .string(cwd)]),
                ("prompt", now.addingTimeInterval(-2), ["session_id": .string(sid), "prompt": .string(prompt)]),
                ("tool_start", now.addingTimeInterval(-1.5), ["session_id": .string(sid), "id": .string("ping-1"), "tool": .string("ping"), "input": .object(["target": .string("YaaKanban")])]),
                ("tool_end", now.addingTimeInterval(-0.5), ["session_id": .string(sid), "id": .string("ping-1"), "tool": .string("ping"), "output": .string("ok")]),
                ("turn_end", now, ["session_id": .string(sid), "message": .string(reply)]),
            ]
        case .claude:
            events = [
                ("SessionStart", now.addingTimeInterval(-3), ["session_id": .string(sid), "hook_event_name": .string("SessionStart"), "cwd": .string(cwd)]),
                ("UserPromptSubmit", now.addingTimeInterval(-2), ["session_id": .string(sid), "hook_event_name": .string("UserPromptSubmit"), "prompt": .string(prompt)]),
                ("PreToolUse", now.addingTimeInterval(-1.5), ["session_id": .string(sid), "hook_event_name": .string("PreToolUse"), "tool_use_id": .string("ping-1"), "tool_name": .string("ping"), "tool_input": .object(["target": .string("YaaKanban")])]),
                ("PostToolUse", now.addingTimeInterval(-0.5), ["session_id": .string(sid), "hook_event_name": .string("PostToolUse"), "tool_use_id": .string("ping-1"), "tool_name": .string("ping"), "tool_response": .string("ok")]),
                ("Stop", now, ["session_id": .string(sid), "hook_event_name": .string("Stop"), "last_assistant_message": .string(reply)]),
            ]
        }
        for (ev, at, payload) in events {
            let env = HookEnvelope(agent: .custom, event: ev, receivedAt: at, cwd: cwd,
                                   payload: .object(payload), customAgentId: agent.id, customFormat: agent.protocol)
            ingest(env, alert: ev == events.last?.0)
        }
    }

    /// Installs or removes `i`'s hooks; the message to show, nil on success with nothing to add.
    @discardableResult
    func applyIntegration(_ i: any Integration, install: Bool) -> String {
        let name = i.agent.displayName
        defer { checkIntegrations() }
        do {
            try Installer.apply(try i.plan(install: install, home: Paths.home(), yaak: Self.yaakPath))
            if i.agent == .deepseek {
                let home = Paths.home()
                DispatchQueue.global(qos: .utility).async { DeepSeekIntegration.cleanupLegacyBundleProfiles(home: home) }
            }
            telemetry.count(install ? .integrationInstall : .integrationUninstall)
            return !install ? String(localized: "\(name) uninstalled.")
                : i.pendingSteps(home: Paths.home()).isEmpty ? String(localized: "\(name) installed. Sessions you start from now on report to YaaKanban; restart ones already running.")
                : String(localized: "\(name) installed. You still need to approve it in \(name); the steps are above.")
        } catch {
            telemetry.count(.integrationFail)
            return "\(name): \(error)"
        }
    }

    /// The guide was finished or closed: it stays closed, all agents just shown in it count as seen,
    /// and notifications are asked for if not yet.
    func finishSetup() {
        let home = Paths.home()
        var seen = settings.knownDetectedAgents ?? []
        for i in Integrations.all where i.isDetected(home: home) || i.isInstalled(home: home) {
            seen.insert(i.agent.rawValue)
        }
        settings.knownDetectedAgents = seen
        pendingNewAgents = []
        settings.notifiedNewAgents = []
        notifier.withdrawNewAgentNotice()
        settings.setupDone = true
        notifier.requestAuthorization()
    }

    /// Path the hooks call: the stable link to this app's yaak, made or re-pointed on first use.
    static let yaakPath: String = {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/yaak").path
        // Only a real app bundle owns the link; a dev build run in place must not take it over.
        let home = Paths.home(), link = StableYaak.link(home: home).path
        guard Bundle.main.bundleURL.pathExtension == "app" else { return bundled }
        guard StableYaak.mayClaim(bundle: Bundle.main.bundleURL, home: home) else {
            // Another copy owns the link; hooks installed from here still go through it.
            return FileManager.default.fileExists(atPath: link) ? link : bundled
        }
        // A lost race with another writer still leaves a valid link.
        return (try? StableYaak.ensure(home: home, target: bundled))
            ?? ((try? FileManager.default.destinationOfSymbolicLink(atPath: link)) != nil ? link : bundled)
    }()

    func stop() {
        endAway(at: Date())
        saveAllNow()
        store?.setMeta(Self.heartbeatKey, Date().timeIntervalSince1970)
        server?.stop()
        server = nil
        for (_, r) in pendingReplies { r.send(Wire.encode(WireReply(decision: nil))) }
    }

    // MARK: Ingest

    private func handle(line: Data, reply: @escaping @Sendable (Data?) -> Void) {
        if let dir = JSONValue.parse(line)?["snapshot"]?.string {
            reply(nil)
            onSnapshot?(URL(fileURLWithPath: dir))
            return
        }
        guard let req = Wire.decode(WireRequest.self, line) else { reply(nil); return }
        switch req.kind {
        case .event:
            reply(nil)
            ingest(req.envelope, alert: true)
        case .permission:
            guard let key = ingest(req.envelope, alert: true) else { reply(nil); return }
            pendingReplies[key]?.send(Wire.encode(WireReply(decision: nil)))
            let pending = PendingReply(requestId: sessions[key]?.pendingPermission?.id, send: reply)
            pendingReplies[key] = pending
            let timeout = min(settings.approvalTimeout, req.timeout ?? settings.approvalTimeout)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.expirePermission(key: key, token: pending.token)
            }
        }
    }

    /// Applies an envelope; returns the session key it touched.
    @discardableResult
    func ingest(_ env: HookEnvelope, alert: Bool) -> String? {
        var env = env
        if env.agent == .custom, env.customFormat == nil, let reg = customAgent(for: env.customAgentId) {
            env.customFormat = reg.protocol
        }
        if let subSid = Normalizer.legacyDeepSeekSubagentId(env) {
            deepseekIndex.markKnownSubagent(subSid)
            let subKey = SessionState.key(.deepseek, subSid)
            if sessions[subKey] != nil {
                linkParent(subKey)
                syncDeepSeekMetadata(for: [subKey])
            }
            return subKey
        }
        var key: String?
        for ev in Normalizer.normalize(env) {
            if case .backgroundStart = ev.kind, ev.agent == .claudeCode, !settings.claudeBackgroundAgents { continue }
            let sessionKey = SessionState.key(ev.agent, ev.sessionId, customAgentId: ev.customAgentId)
            let oldParent = sessions[sessionKey]?.parentId
            var scheduleAntigravityRecheck = false
            key = update(sessionKey, alert: alert) { old in
                var base = old
                if ev.agent == .antigravity {
                    // Antigravity fires `Stop` when a turn pauses to wait for background commands,
                    // subagents, workflows, or timers, while keeping `not_fully_idle = 1` in
                    // `conversation_summaries.db`. Hold the turn as running until `not_fully_idle` clears.
                    var probe = old ?? SessionState(agent: .antigravity, sessionId: ev.sessionId, at: ev.at)
                    if probe.transcriptPath == nil { probe.transcriptPath = ev.transcriptPath }
                    if let summary = antigravityIndex.summary(for: probe) {
                        switch ev.kind {
                        case .turnEnd:
                            if summary.isBackgroundWorking {
                                var s0 = old ?? probe
                                if !(s0.backgroundTasks ?? []).contains(AntigravityIndex.backgroundTaskId) {
                                    s0.backgroundTasks = (s0.backgroundTasks ?? []) + [AntigravityIndex.backgroundTaskId]
                                }
                                base = s0
                                scheduleAntigravityRecheck = true
                            } else if var s0 = old, s0.backgroundTasks?.contains(AntigravityIndex.backgroundTaskId) == true {
                                s0.backgroundTasks?.removeAll { $0 == AntigravityIndex.backgroundTaskId }
                                if s0.backgroundTasks?.isEmpty == true { s0.backgroundTasks = nil }
                                base = s0
                            }
                        case .interrupted:
                            if !summary.isBackgroundWorking, var s0 = old,
                               s0.backgroundTasks?.contains(AntigravityIndex.backgroundTaskId) == true {
                                s0.backgroundTasks?.removeAll { $0 == AntigravityIndex.backgroundTaskId }
                                if s0.backgroundTasks?.isEmpty == true { s0.backgroundTasks = nil }
                                base = s0
                            }
                        default:
                            break
                        }
                    }
                }
                var s = SessionReducer.apply(ev, to: base)
                // Another agent started it as a tool: it works for that one, from its first turn on.
                if s.parentId == nil, old?.turns.isEmpty ?? true {
                    s.parentId = CallerLink.caller(
                        of: s,
                        ancestors: env.ancestorPids ?? [],
                        callerSessionId: env.callerSessionId,
                        among: sessions.values
                    ) { self.indexParentKey(forSessionKey: $0) }
                }
                if s.agent == .antigravity {
                    if s.parentId == nil, let root = antigravityIndex.rootParentId(for: s), root != s.sessionId {
                        let dbParent = SessionState.key(.antigravity, root)
                        s.parentId = CallerLink.rootCaller(from: dbParent, excluding: s.id, among: sessions.values) {
                            self.indexParentKey(forSessionKey: $0)
                        }
                    }
                    if let summary = antigravityIndex.summary(for: s) {
                        if let t = summary.title, t != s.peek?.title {
                            var peek = s.peek ?? TranscriptPeek()
                            peek.title = t
                            s.peek = peek
                        }
                        if summary.killed,
                           let ended = AntigravityIndex.reconcile(s, summary: summary, now: ev.at, isAlive: ProcessUtil.isAlive) {
                            s = ended
                        }
                    }
                }
                if s.agent == .deepseek, s.parentId == nil || s.parentId == DeepSeekIndex.unresolvedParentKey {
                    if let pk = deepSeekParentKey(for: s), pk != s.parentId, pk != s.id {
                        s.parentId = pk
                    }
                }
                if env.calledByAgent == true || (env.callerSessionId != nil && env.callerSessionId != s.id) {
                    s.calledByAgent = true
                }
                return s
            }
            if let pk = sessions[sessionKey]?.parentId, pk != oldParent {
                reparentChildren(of: sessionKey, to: pk)
            }
            if scheduleAntigravityRecheck {
                // If `Stop` raced `conversation_summaries.db` flipping `not_fully_idle` to 0 on a
                // normal turn, recheck quickly so the card settles without waiting for the 5 s scan.
                for delay in [0.7, 2.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.syncAntigravityState(for: sessionKey, alert: alert)
                    }
                }
            }
        }
        if let key { linkParent(key) }
        if env.agent == .cursor {
            reconcileCursorMigrations()
            if let key, env.event == "beforeSubmitPrompt" || env.event == "stop" {
                syncCursorMetadata(for: [key])
            }
        }
        if env.agent == .deepseek, let key,
           ["session_start", "prompt", "turn_end", "title", "SessionStart", "UserPromptSubmit", "Stop"].contains(env.event)
               || sessions[key]?.parentId == DeepSeekIndex.unresolvedParentKey {
            syncDeepSeekMetadata(for: [key])
        }
        return key
    }

    @discardableResult
    private func update(_ key: String, alert: Bool, _ f: (SessionState?) -> SessionState?) -> String {
        let old = sessions[key]
        guard var new = f(old) else { return key }
        // A sub-agent's finished turn is reviewed through its parent.
        if new.parentId != nil { new.unreadSince = nil }
        // The tick and the scan pass every session through here, most unchanged. Rewriting those
        // dirtied gigabytes a day, and every write redraws every view that reads `sessions`.
        guard new != old else { return key }
        sessions[key] = new
        markUnsaved(key)
        record(Activity.rows(old: old, new: new, now: Date()))
        if old?.pendingPermission?.awaitingDecision == true && new.pendingPermission?.awaitingDecision != true {
            pendingReplies.removeValue(forKey: key)?.send(Wire.encode(WireReply(decision: nil)))
            notifier.withdraw(key: key)
        }
        if alert, new.dismissedAt == nil, let a = Alerts.between(old, new),
           new.parentId == nil || !a.isDone { notifier.post(a, for: new, settings: settings, agentName: displayName(for: new)) }
        // The Wave badge stays on until the user has dealt with it, including reviewing a finished turn.
        if (old.map(Self.wantsUser) ?? false) != Self.wantsUser(new) { jumper.badge(new, on: Self.wantsUser(new)) }
        return key
    }

    // MARK: Saving

    /// Sessions changed since they were last written. A busy session changes many times a second
    /// and its snapshot can be close to a megabyte, so changes are written together, a moment later,
    /// and encoded off the main thread.
    @ObservationIgnored private var unsaved: Set<String> = []
    @ObservationIgnored private var encoding: (id: UUID, keys: Set<String>)?
    @ObservationIgnored private var replay: Store.Replay?
    @ObservationIgnored private var replayRows: [ActivityRow] = []
    @ObservationIgnored private var replaying = false
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private let encoder = DispatchQueue(label: "yaak.save", qos: .utility)
    static let saveDelay: TimeInterval = 2

    private func replaySpool(alert: Bool) {
        guard let store, encoding == nil, replay == nil else { return }
        replaying = true
        defer { replaying = false }
        do {
            replay = try store.replaySpool(paths: paths) { ingest($0.envelope, alert: alert) }
            if replay != nil { scheduleSave() }
        } catch {
            historyError = "Cannot replay history: \(error)"
        }
    }

    private func markUnsaved(_ key: String) {
        unsaved.insert(key)
        scheduleSave()
    }

    private var hasChanges: Bool { !unsaved.isEmpty || replay != nil || !replayRows.isEmpty }

    private func scheduleSave() {
        guard !saveScheduled, store != nil, encoding == nil else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay) { [weak self] in
            MainActor.assumeIsolated { self?.flushSaves() }
        }
    }

    private func flushSaves() {
        saveScheduled = false
        guard encoding == nil, hasChanges else { return }
        let batch = unsaved.compactMap { sessions[$0] }
        let rowCount = replayRows.count
        let id = UUID()
        encoding = (id, unsaved)
        unsaved = []
        encoder.async { [weak self] in
            let encoded = Result { try batch.map { ($0, try Store.encode($0)) } }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let saving = self.encoding, saving.id == id else { return }
                    self.encoding = nil
                    do {
                        try self.commit(encoded.get().filter { self.sessions[$0.0.id] != nil }, rowCount: rowCount)
                    } catch {
                        self.unsaved.formUnion(saving.keys.filter { self.sessions[$0] != nil })
                        self.historyError = "Cannot save history: \(error)"
                    }
                    if self.hasChanges { self.scheduleSave() }
                }
            }
        }
    }

    private func commit(_ batch: [(SessionState, Data)], rowCount: Int) throws {
        guard let store else { return }
        let rows = Array(replayRows.prefix(rowCount))
        let meta = rows.isEmpty ? [:] : [Self.heartbeatKey: Date().timeIntervalSince1970]
        try store.save(batch, replay: replay, activity: rows, meta: meta)
        historyError = nil
        if !rows.isEmpty {
            reportQueue?.recorded(rows)
            activityVersion += 1
            replayRows.removeFirst(rowCount)
        }
        if let replay {
            telemetry.count(.spoolReplay, by: replay.count)
            self.replay = nil
        }
    }

    /// A synchronous save supersedes any snapshot still being encoded.
    private func saveAllNow() {
        unsaved.formUnion(encoding?.keys ?? [])
        encoding = nil
        do {
            let batch = unsaved.compactMap { sessions[$0] }
            try commit(batch.map { ($0, try Store.encode($0)) }, rowCount: replayRows.count)
            unsaved = []
        } catch {
            historyError = "Cannot save history: \(error)"
        }
    }

    /// `requestId` is the request the user saw (panel or notification); it must match the one
    /// still pending, so a stale button or notification can never approve a newer command.
    func decide(_ key: String, _ decision: PermissionDecision, requestId: String) {
        guard let pending = pendingReplies[key], pending.requestId == requestId else { return }
        pendingReplies[key] = nil
        pending.send(Wire.encode(WireReply(decision: decision)))
        notifier.withdraw(key: key)
        telemetry.count(decision == .allow ? .approvalAllow : .approvalDeny)
        update(key, alert: false) { s in
            guard var s else { return nil }
            s.pendingPermission = nil
            s.needsInputMessage = nil
            s.status = .running
            s.lastEventAt = Date()
            return s
        }
    }

    func canDecide(_ key: String) -> Bool { pendingReplies[key] != nil }

    private func expirePermission(key: String, token: UUID) {
        guard let pending = pendingReplies[key], pending.token == token else { return }
        pendingReplies[key] = nil
        pending.send(Wire.encode(WireReply(decision: nil)))
        telemetry.count(.approvalTimeout)
        // The agent now shows its own prompt in the terminal; the session still needs input.
        update(key, alert: false) { s in
            guard var s else { return nil }
            s.pendingPermission?.awaitingDecision = false
            return s
        }
    }

    /// When a notification was last clicked or answered (the app ignores the reopen that comes with it).
    @ObservationIgnored private(set) var notificationActedAt = Date.distantPast

    private func handleNotificationAction(key: String, requestId: String?, action: Notifier.Action) {
        notificationActedAt = Date()
        switch action {
        case .allow: decide(key, .allow, requestId: requestId ?? "")
        case .deny: decide(key, .deny, requestId: requestId ?? "")
        case .open: jump(key)
        }
    }

    // MARK: Periodic work

    private func tick() {
        let now = Date()
        trackAway(now: now)
        if now.timeIntervalSince(tokensFlushedAt) >= 60 { flushTokens() }
        store?.setMeta(Self.heartbeatKey, now.timeIntervalSince1970)
        telemetry.tick(now: now)
        let cfg = settings.stuckConfig
        for key in Array(sessions.keys) {
            update(key, alert: true) { s in
                guard let s else { return nil }
                if s.terminal?.waveJWT != nil, s.dropsWaveToken(now: now, gone: Self.isGone(s)) {
                    var out = s
                    out.terminal?.waveJWT = nil
                    return out
                }
                return StuckDetector.evaluate(s, now: now, config: cfg, isAlive: ProcessUtil.isAlive)
            }
        }
        syncLanes()
        // Retention running out changes the boards without changing a session.
        if now >= boardsExpire {
            boardClock &+= 1
            boardsExpire = derived.expires
        }
    }

    private func scan(extraCursorKeys: [String] = [], extraDeepSeekKeys: [String] = []) {
        // A hook that missed its send deadline while the app was busy spooled its event; it is
        // still news a few seconds on, so it alerts like a live one.
        replaySpool(alert: true)
        for ev in scanner.scan() {
            // Alert on unhooked sessions we already know (hooks alert for the rest); the first
            // sighting is just discovery.
            let k = SessionState.key(ev.agent, ev.sessionId)
            update(k, alert: sessions[k].map { !$0.hooked } ?? false) { SessionReducer.apply(ev, to: $0) }
        }
        for s in sessions.values where (s.parentId == nil || (s.agent == .deepseek && s.parentId == DeepSeekIndex.unresolvedParentKey)) && s.status != .ended {
            linkParent(s.id)
        }
        syncAllAntigravityMetadata(alert: true)
        dropUnlistedTasks()
        // Titles for every live session; for unhooked ones also the latest prompt and reply.
        var transcripts: [(key: String, agent: AgentKind, url: URL, at: Date)] = []
        var cursorKeys = extraCursorKeys
        var deepseekKeys = extraDeepSeekKeys
        let now = Date()
        for s in activeSessions {
            switch s.agent {
            case .claudeCode:
                if let url = scanner.changedTranscript(s) { transcripts.append((s.id, s.agent, url, s.lastEventAt)) }
            case .cursor:
                if let url = scanner.changedTranscript(s) { transcripts.append((s.id, s.agent, url, s.lastEventAt)) }
                if s.status != .idle || s.peek?.title == nil || now.timeIntervalSince(s.lastEventAt) < 600 {
                    cursorKeys.append(s.id)
                }
            case .deepseek:
                if s.status != .idle || s.peek?.title == nil || s.usage == nil || now.timeIntervalSince(s.lastEventAt) < 600 {
                    deepseekKeys.append(s.id)
                }
            case .codex:
                if let t = scanner.codexTitle(s.sessionId), t != s.peek?.title {
                    var peek = s.peek ?? TranscriptPeek()
                    peek.title = t
                    setPeek(s.id, peek)
                }
            default: break
            }
        }
        // Folded/unresolved DeepSeek subagents sit outside `activeSessions`; keep their parent links,
        // titles, and stale-turn reconciliation refreshing while active/stuck/waiting or recent.
        for s in sessions.values where s.agent == .deepseek && s.dismissedAt == nil && s.parentId != nil {
            let needsLiveCheck = s.status == .running || s.status == .stuck || s.status == .needsInput
            let isRecent = now.timeIntervalSince(s.lastEventAt) < 600
            if needsLiveCheck
                || (s.parentId == DeepSeekIndex.unresolvedParentKey && isRecent)
                || (s.peek?.title == nil && isRecent) {
                deepseekKeys.append(s.id)
            }
        }
        if !cursorKeys.isEmpty { syncCursorMetadata(for: cursorKeys) }
        if !deepseekKeys.isEmpty { syncDeepSeekMetadata(for: deepseekKeys) }
        // Up to 512 KB of JSON lines each: read and parsed in the background.
        if !transcripts.isEmpty {
            peekQueue.async { [weak self] in
                let read = transcripts.compactMap { t in
                    TranscriptPeek.read(t.url, readTitles: t.agent != .cursor).map { (t.key, t.at, $0) }
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        for (key, at, peek) in read {
                            // A hook arrived while it was read (a new prompt, a title): the peek may
                            // be older than that, so read it again on the next scan instead.
                            guard let s = self.sessions[key], s.lastEventAt == at else {
                                self.sessions[key].map { self.scanner.forgetTranscript($0) }
                                continue
                            }
                            var merged = peek
                            if merged.title == nil { merged.title = s.peek?.title }
                            if merged.lastPrompt == nil { merged.lastPrompt = s.peek?.lastPrompt }
                            self.setPeek(key, merged)
                        }
                    }
                }
            }
        }
        usageTracker.refresh(activeSessions.map {
            UsageTracker.Target(key: $0.id, agent: $0.agent, sessionId: $0.sessionId, transcriptPath: $0.transcriptPath)
        }) { [weak self] results in
            guard let self else { return }
            for (key, r) in results {
                endReportedTools(key, r.finishedTools)
                markInterrupts(key, r.interrupts)
                endReportedTasks(key, r.endedTasks)
                update(key, alert: false) { s in
                    guard var s else { return nil }
                    s.usage = r.usage
                    // Claude's reply comes from the transcript peek; Codex and Antigravity have none, so use the tally's.
                    if s.agent == .codex || s.agent == .antigravity {
                        var p = s.peek ?? TranscriptPeek()
                        p.lastReply = r.lastReply
                        s.peek = p
                    }
                    return s
                }
            }
        }
    }

    @ObservationIgnored private let peekQueue = DispatchQueue(label: "yaak.peek", qos: .utility)

    private func setPeek(_ key: String, _ peek: TranscriptPeek) {
        guard sessions[key]?.peek != peek else { return }
        update(key, alert: false) { s in
            guard var s else { return nil }
            s.peek = peek
            return s
        }
    }

    /// Ends tool calls the transcript shows a result for but no hook reported (a failed call
    /// without the PostToolUseFailure hook, a denied permission prompt, an interrupt). Recent
    /// non-permission calls are left to the hooks, which carry the output and arrive within moments.
    private func endReportedTools(_ key: String, _ finished: [(id: String, failed: Bool)]) {
        guard let s = sessions[key], !finished.isEmpty else { return }
        let failed = Dictionary(finished.map { ($0.id, $0.failed) }) { $1 }
        let now = Date()
        for t in s.runningTools {
            guard let f = failed[t.id] else { continue }
            let deniedPermission = f && t.id == s.pendingPermission?.id
            guard deniedPermission || now.timeIntervalSince(t.startedAt) > 10 else { continue }
            // Stamped at the last known event, so it does not count as new activity.
            let e = AgentEvent(agent: s.agent, sessionId: s.sessionId, at: s.lastEventAt,
                               kind: .toolEnd(id: t.id, name: t.name, output: nil, isError: f))
            update(key, alert: false) { SessionReducer.apply(e, to: $0) }
        }
    }

    /// Stops waiting for background tasks the transcript shows over. The first read after launch
    /// covers the whole transcript, so a session stored waiting on a task long gone is set right.
    private func endReportedTasks(_ key: String, _ ended: [String]) {
        guard let s = sessions[key], let waiting = s.backgroundTasks else { return }
        for id in waiting where ended.contains(id) {
            // Stamped at the last known event, so it does not count as new activity.
            let e = AgentEvent(agent: s.agent, sessionId: s.sessionId, at: s.lastEventAt, kind: .backgroundEnd(id: id))
            update(key, alert: false) { SessionReducer.apply(e, to: $0) }
        }
    }

    /// Tasks Claude's last Stop no longer listed, with nothing heard since: a notice that was on
    /// its way would have come by now. The turn held for them is then done.
    private func dropUnlistedTasks() {
        let now = Date()
        for s in sessions.values {
            guard let ids = s.unlistedTasks, now.timeIntervalSince(s.lastEventAt) > Self.unlistedGrace else { continue }
            for id in ids {
                let e = AgentEvent(agent: s.agent, sessionId: s.sessionId, at: s.lastEventAt, kind: .backgroundEnd(id: id))
                update(s.id, alert: true) { SessionReducer.apply(e, to: $0) }
            }
        }
    }

    static let unlistedGrace: TimeInterval = 15

    /// Marks the turns the transcript shows the user stopped (no hook reports Claude's Esc).
    private func markInterrupts(_ key: String, _ times: [Date]) {
        for at in times {
            guard let s = sessions[key], let t = s.turns.last(where: { $0.startedAt <= at }), t.interrupted != true else { continue }
            let e = AgentEvent(agent: s.agent, sessionId: s.sessionId, at: at, kind: .interruptSeen(at: at))
            update(key, alert: false) { SessionReducer.apply(e, to: $0) }
        }
    }

    // MARK: Activity

    /// Bumped on each recorded row, so the efficiency views redraw.
    private(set) var activityVersion = 0
    /// The user has been away (no input for `awayAfter`, or the Mac asleep) since then.
    private(set) var awaySince: Date? { didSet { if awaySince != nil { presentSince = nil } } }
    /// The user has been at the Mac since then (launch, or the end of the last absence); nil while away.
    private(set) var presentSince: Date? = Date()
    /// Activity before this was rebuilt from the session history: running time and turns only.
    private(set) var recordedSince: Date?
    static let awayAfter: TimeInterval = 60
    private static let heartbeatKey = "heartbeat"
    private static let awayKey = "awaySince"
    private static let recordedKey = "recordedSince"
    private static let interruptsKey = "interruptsSince"
    /// Time held for background work is recorded from here; lanes before were marked once from turns.
    private static let heldKey = "heldSince"
    /// Turns cut short are recorded from here (the first launch of a version that records them).
    private(set) var interruptsSince: Date?
    /// Each session's lane as last recorded, so a tick can catch lanes the record missed.
    @ObservationIgnored private var recordedLanes: [String: Lane] = [:]
    /// Token use waiting to be written: one row per session per minute instead of one per scan.
    @ObservationIgnored private var pendingTokens: [String: Double] = [:]
    @ObservationIgnored private var tokensFlushedAt = Date()
    @ObservationIgnored private var reports: [ReportKey: (version: Int, at: Date, report: ActivityReport)] = [:]
    private struct ReportKey: Hashable { var range: DateInterval; var buckets: Int }
    /// The last report of each length and resolution, shown for a range not computed yet that
    /// nearly covers it: the panel's trend moves its range on every minute. Not for another day
    /// or week, which would show its numbers until the right ones came.
    @ObservationIgnored private var similar: [Shape: ActivityReport] = [:]
    private struct Shape: Hashable { var duration: TimeInterval; var buckets: Int }
    /// Reports being computed, not asked for again meanwhile.
    @ObservationIgnored private var computing: Set<ReportKey> = []
    /// Bumped as each computed report arrives, so the views that asked for it redraw.
    private var reportsArrived = 0

    /// The session's lane, as the boards show it: one past its retention has left the lanes.
    private func lane(_ s: SessionState?) -> Lane? {
        guard let s, s.parentId == nil, s.dismissedAt == nil else { return nil }
        return Lane(display(s))
    }

    private func record(_ rows: [ActivityRow]) {
        guard let store else { return }
        for r in rows where r.kind == .lane { recordedLanes[r.session] = Lane(rawValue: r.text) }
        // A scan may complete a replayed turn before its snapshot commits.
        if (replaying || replay != nil || !replayRows.isEmpty),
           rows.contains(where: { $0.kind != .away && $0.kind != .focus }) {
            replayRows.append(contentsOf: rows)
            scheduleSave()
            return
        }
        var rows = rows
        rows.removeAll { r in
            guard r.kind == .tokens else { return false }
            pendingTokens[r.session, default: 0] += r.value
            return true
        }
        guard !rows.isEmpty else { return }
        // The heartbeat covers the rows just written, so lanes left open at a quit close after them.
        store.record(rows, meta: [Self.heartbeatKey: Date().timeIntervalSince1970])
        reportQueue?.recorded(rows)
        activityVersion += 1
    }

    private func flushTokens() {
        tokensFlushedAt = Date()
        guard !pendingTokens.isEmpty else { return }
        let rows = pendingTokens.map { ActivityRow(at: tokensFlushedAt, session: $0.key, kind: .tokens, value: $0.value) }
        pendingTokens = [:]
        store?.record(rows)
        activityVersion += 1
    }

    /// At launch, before the first tick: the time the app was not running counts as away, and
    /// lanes still open then end when it stopped (nothing was watching after that). The first
    /// launch also rebuilds what the session history knows of the time before.
    private func beginActivity() {
        guard let store else { return }
        store.purgeActivity()
        let now = Date()
        if let since = store.meta(Self.recordedKey) {
            recordedSince = Date(timeIntervalSince1970: since)
        } else {
            let since = store.firstActivity() ?? now
            store.record(ActivityBackfill.rows(Array(sessions.values), before: since),
                         meta: [Self.recordedKey: since.timeIntervalSince1970])
            recordedSince = since
        }
        if store.meta(Self.heldKey) == nil {
            // Lanes still open end where the app stopped, if they are closed there below.
            let hb = store.meta(Self.heartbeatKey).map(Date.init(timeIntervalSince1970:))
            let until = hb.flatMap { now.timeIntervalSince($0) > 30 || store.meta(Self.awayKey) != nil ? $0 : nil } ?? now
            let lanes = store.activity(from: recordedSince ?? now, to: until).filter { $0.kind == .lane }
            store.record(HeldBackfill.rows(Array(sessions.values), lanes: lanes, until: until),
                         meta: [Self.heldKey: now.timeIntervalSince1970])
            reportQueue?.forgetLanes()
        }
        if let since = store.meta(Self.interruptsKey) {
            interruptsSince = Date(timeIntervalSince1970: since)
        } else {
            store.setMeta(Self.interruptsKey, now.timeIntervalSince1970)
            interruptsSince = now
        }
        // Away when the app stopped (or was killed), else from the last sign of life.
        let hb = store.meta(Self.heartbeatKey).map(Date.init(timeIntervalSince1970:))
        let wasAway = store.meta(Self.awayKey).map(Date.init(timeIntervalSince1970:))
        store.deleteMeta(Self.awayKey)
        recordedLanes = store.lanes()
        guard let hb, let from = [hb, wasAway ?? hb].min(), now.timeIntervalSince(hb) > 30 || wasAway != nil else { return }
        var rows = [ActivityRow(at: from, session: "", kind: .away, value: now.timeIntervalSince(from))]
        for id in recordedLanes.keys { rows.append(ActivityRow(at: hb, session: id, kind: .lane)) }
        record(rows)
    }

    /// Lanes as they are now, where the record says otherwise: at launch, and on each tick for
    /// sessions whose lane changed without a state change (retention running out).
    private func syncLanes() {
        let now = Date()
        var rows: [ActivityRow] = []
        for id in Set(recordedLanes.keys).union(sessions.keys) {
            let l = lane(sessions[id])
            guard l != recordedLanes[id] else { continue }
            rows.append(sessions[id].map { Activity.laneRow($0, l, now: now, working: false) }
                        ?? ActivityRow(at: now, session: id, kind: .lane, text: l?.rawValue ?? ""))
        }
        record(rows)
    }

    /// Away once there has been no mouse or keyboard input for `awayAfter`, counted from the last input.
    private func trackAway(now: Date) {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle >= Self.awayAfter {
            beginAway(at: now.addingTimeInterval(-idle))
        } else {
            endAway(at: now.addingTimeInterval(-idle))
        }
    }

    private func beginAway(at t: Date) {
        guard awaySince == nil else { return }
        awaySince = t
        // Survives a crash or force quit, so that time still counts as away at the next launch.
        store?.setMeta(Self.awayKey, t.timeIntervalSince1970)
    }

    private func endAway(at end: Date) {
        guard let since = awaySince else { return }
        awaySince = nil
        presentSince = end
        store?.deleteMeta(Self.awayKey)
        if end > since { record([ActivityRow(at: since, session: "", kind: .away, value: end.timeIntervalSince(since))]) }
    }

    /// The report for `range`, computed again when something was recorded, at most every few
    /// seconds (views ask on every redraw). A range already over is kept for minutes: only an
    /// absence ending later still reaches into it. Computed off the main thread: until it arrives
    /// the view shows the last one it had (or one of the same length), and redraws when it does.
    /// Only a report never shown before, of a length never asked for, is waited for.
    func report(_ range: DateInterval, buckets: Int = 48, edges: [Date]? = nil) -> ActivityReport {
        guard let store else { return ActivityReport(range: range) }
        _ = reportsArrived
        let now = Date()
        let n = edges.map { $0.count - 1 } ?? buckets
        let key = ReportKey(range: range, buckets: n), shape = Shape(duration: range.duration, buckets: n)
        let cached = reports[key]
        if let c = cached {
            let age = now.timeIntervalSince(c.at)
            if range.end <= c.at ? age < 600 : (c.version == activityVersion || age < 5) && age < 30 { return c.report }
        }
        let request = ReportQueue.Request(range: range, buckets: buckets, edges: edges, now: now, awaySince: awaySince,
                                          recordedSince: recordedSince, interruptsSince: interruptsSince)
        let near = similar[shape].flatMap { abs($0.range.end.timeIntervalSince(range.end)) <= range.duration / 10 ? $0 : nil }
        guard let queue = reportQueue, let shown = cached?.report ?? near else {
            // Nothing to show meanwhile (or no second connection): computed here, as before.
            let r = (reportQueue ?? ReportQueue(store: store)).computeNow(request)
            keep(r, key: key, shape: shape, version: activityVersion, at: now)
            return r
        }
        if computing.insert(key).inserted {
            let version = activityVersion
            queue.compute(request) { r in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.computing.remove(key)
                    self.keep(r, key: key, shape: shape, version: version, at: now)
                    self.reportsArrived &+= 1
                }
            }
        }
        return shown
    }

    private func keep(_ r: ActivityReport, key: ReportKey, shape: Shape, version: Int, at: Date) {
        if reports.count > 24 { reports = [:] }
        if similar.count > 24 { similar = [:] }
        reports[key] = (version, at, r)
        similar[shape] = r
    }

    /// One session's recorded lane and reply rows, for its detail page.
    func sessionActivity(_ id: String) -> [ActivityRow] { store?.activity(session: id) ?? [] }

    // MARK: Sub-agents

    /// Transcripts already read for a parent link (the header is written once, at start).
    @ObservationIgnored private var linkChecked: Set<String> = []

    /// Links a sub-agent session to its parent (from pi's transcript header, Antigravity's
    /// `conversation_summaries.db`, or DeepSeek dsh's `session_projcache`).
    private func linkParent(_ key: String) {
        guard !linkChecked.contains(key), let s = sessions[key] else { return }
        let needsLink = s.parentId == nil || (s.agent == .deepseek && s.parentId == DeepSeekIndex.unresolvedParentKey)
        guard needsLink else { return }
        switch s.agent {
        case .pi:
            guard let path = s.transcriptPath else { return }
            let url = URL(fileURLWithPath: path)
            // Not written yet: try again on the next event or scan.
            guard let header = SubagentLink.header(transcript: url) else { return }
            linkChecked.insert(key)
            guard let parent = header.parentSession else { return }
            let pk = SessionState.key(s.agent, parent)
            guard pk != key else { return }
            update(key, alert: false) { s in
                guard var s else { return nil }
                s.parentId = pk
                return s
            }
            reparentChildren(of: key, to: pk)
        case .antigravity:
            // O(1) lookup against the mtime-cached `conversation_summaries.db` index; don't cache
            // negative results in `linkChecked` so a row whose metadata lands after its initial
            // insert still links on the next event or scan.
            guard let root = antigravityIndex.rootParentId(for: s), root != s.sessionId else { return }
            let dbParent = SessionState.key(.antigravity, root)
            guard let pk = CallerLink.rootCaller(from: dbParent, excluding: key, among: sessions.values, resolveParent: {
                self.indexParentKey(forSessionKey: $0)
            }) else { return }
            update(key, alert: false) { s in
                guard var s else { return nil }
                s.parentId = pk
                return s
            }
            reparentChildren(of: key, to: pk)
        case .deepseek:
            // Don't cache negative results in `linkChecked` so a subagent whose parent's
            // `subagentCatalog` flushes a few seconds later still upgrades cleanly.
            guard let pk = deepSeekParentKey(for: s), pk != s.parentId, pk != key else { return }
            update(key, alert: false) { s in
                guard var s else { return nil }
                s.parentId = pk
                return s
            }
            reparentChildren(of: key, to: pk)
        default:
            return
        }
    }

    /// Resolves a session key's disk-indexed parent key (Antigravity `conversation_summaries.db` or
    /// DeepSeek `session_projcache`) so nested subagents and tool-invoked CLI agents fold directly
    /// under the visible top-level card.
    private func indexParentKey(forSessionKey key: String) -> String? {
        antigravityParentKey(forSessionKey: key) ?? deepSeekParentKey(forSessionKey: key)
    }

    /// Resolves an Antigravity session key (`antigravity:<uuid>`) to its root folding parent key
    /// via `conversation_summaries.db`, so CLI agents launched by an Antigravity subagent or
    /// workflow worker fold directly under the visible top-level card.
    private func antigravityParentKey(forSessionKey key: String) -> String? {
        let prefix = "\(AgentKind.antigravity.rawValue):"
        guard key.hasPrefix(prefix) else { return nil }
        let convId = String(key.dropFirst(prefix.count))
        guard !convId.isEmpty else { return nil }
        let root = sessions[key].flatMap { antigravityIndex.rootParentId(for: $0) }
            ?? antigravityIndex.rootParentId(ofConversationId: convId)
        guard let root, root != convId else { return nil }
        return SessionState.key(.antigravity, root)
    }

    /// Resolves a DeepSeek session key (`deepseek:<id>`) to its concrete root parent key from the
    /// already-cached `session_projcache` index (memory-only; omits unresolved sentinels so
    /// `CallerLink` stops cleanly).
    private func deepSeekParentKey(forSessionKey key: String) -> String? {
        let prefix = "\(AgentKind.deepseek.rawValue):"
        guard key.hasPrefix(prefix) else { return nil }
        let sid = String(key.dropFirst(prefix.count))
        guard !sid.isEmpty,
              case .root(let root) = deepseekIndex.cachedParentLink(for: sid),
              root != sid else { return nil }
        return SessionState.key(.deepseek, root)
    }

    /// Resolves a DeepSeek session's folding parent key from the memory-only index cache (real root
    /// parent, or sentinel while the parent's `subagentCatalog` has not flushed yet). Disk refreshes
    /// run off the main thread in `syncDeepSeekMetadata(for:)` and once at startup.
    private func deepSeekParentKey(for s: SessionState) -> String? {
        resolveDeepSeekParentKey(link: deepseekIndex.cachedParentLink(for: s.sessionId), for: s)
    }

    private func resolveDeepSeekParentKey(link: DeepSeekParentLink?, for s: SessionState) -> String? {
        switch link {
        case .root(let rootId):
            guard rootId != s.sessionId else { return nil }
            let dbParent = SessionState.key(.deepseek, rootId)
            return CallerLink.rootCaller(from: dbParent, excluding: s.id, among: sessions.values) {
                self.indexParentKey(forSessionKey: $0)
            }
        case .unresolvedSubagent:
            return s.parentId == nil ? DeepSeekIndex.unresolvedParentKey : nil
        case nil:
            return nil
        }
    }

    /// Links any existing DeepSeek subagent sessions from `~/.dsh/storages/session_projcache` on
    /// startup before the first frame and before `beginActivity()`. Mutates `sessions` directly +
    /// `markUnsaved` without calling `record()` so `meta["heartbeat"]` stays intact for `beginActivity()`.
    private func syncAllDeepSeekSubagents() {
        guard sessions.values.contains(where: { $0.agent == .deepseek }) else { return }
        deepseekIndex.refreshCatalog()
        for key in Array(sessions.keys) {
            guard var s = sessions[key], s.agent == .deepseek else { continue }
            var changed = false
            let oldParent = s.parentId
            if s.parentId == nil || s.parentId == DeepSeekIndex.unresolvedParentKey,
               let pk = deepSeekParentKey(for: s), pk != s.parentId, pk != key {
                s.parentId = pk
                s.unreadSince = nil
                changed = true
            }
            if s.parentId != nil {
                let summary = deepseekIndex.summaries(for: [s.sessionId])[s.sessionId]
                let entry = deepseekIndex.subagentEntry(for: s.sessionId, useCache: true)
                if let title = DeepSeekIndex.preferredTitle(summary: summary, catalogEntry: entry, isSubagent: true),
                   title != s.peek?.title {
                    var peek = s.peek ?? TranscriptPeek()
                    peek.title = title
                    s.peek = peek
                    changed = true
                }
            }
            if changed {
                sessions[key] = s
                markUnsaved(key)
                if let pk = s.parentId, pk != oldParent, pk != DeepSeekIndex.unresolvedParentKey {
                    for child in sessions.values where child.parentId == key && child.id != pk {
                        var updatedChild = child
                        updatedChild.parentId = pk
                        updatedChild.unreadSince = nil
                        sessions[child.id] = updatedChild
                        markUnsaved(child.id)
                    }
                }
            }
        }
    }

    /// Keeps sub-agent nesting one level deep when a session that already had children is itself
    /// folded under a root parent (e.g. an Antigravity subagent that ran `claude -p`).
    /// Never reparents children onto `DeepSeekIndex.unresolvedParentKey`, so they stay attached to
    /// `oldParent` until `oldParent` resolves to its real root.
    private func reparentChildren(of oldParent: String, to rootParent: String) {
        guard oldParent != rootParent, rootParent != DeepSeekIndex.unresolvedParentKey else { return }
        for child in sessions.values where child.parentId == oldParent && child.id != rootParent {
            update(child.id, alert: false) { s in
                guard var s, s.parentId == oldParent else { return nil }
                s.parentId = rootParent
                return s
            }
        }
    }

    /// Refreshes real conversation titles, subagent parent links, and lifecycle state for
    /// Antigravity sessions from `conversation_summaries.db` (cached by DB + WAL mtime).
    private func syncAllAntigravityMetadata(alert: Bool) {
        for key in Array(sessions.keys) {
            guard let s = sessions[key], s.agent == .antigravity else { continue }
            if s.parentId == nil { linkParent(key) }
            if let t = antigravityIndex.title(for: s), t != s.peek?.title {
                var peek = s.peek ?? TranscriptPeek()
                peek.title = t
                setPeek(key, peek)
            }
            syncAntigravityState(for: key, alert: alert)
        }
    }

    /// Reconciles an Antigravity session's lifecycle state (killed subagents, held background work,
    /// and missed-Stop idle turns) against `conversation_summaries.db`.
    private func syncAntigravityState(for key: String, alert: Bool) {
        guard let s = sessions[key], s.agent == .antigravity,
              let summary = antigravityIndex.summary(for: s) else { return }
        let now = Date()
        guard let next = AntigravityIndex.reconcile(s, summary: summary, now: now, isAlive: ProcessUtil.isAlive) else { return }
        // Re-holding an idle turn (`idle -> running`) or ending a killed one must not alert.
        let shouldAlert = alert && next.status == .idle
        update(key, alert: shouldAlert) { cur in
            guard let cur else { return nil }
            return AntigravityIndex.reconcile(cur, summary: summary, now: now, isAlive: ProcessUtil.isAlive)
        }
    }

    /// Resolves the top-level Antigravity conversation (and optional `/btw` side-question tab)
    /// to focus in the desktop app.
    private func antigravityJumpTarget(for s: SessionState) -> AntigravityJumpTarget? {
        guard s.agent == .antigravity else { return nil }
        return antigravityIndex.jumpTarget(for: s)
    }

    @ObservationIgnored private var cursorSyncInFlight = false
    @ObservationIgnored private var pendingCursorSyncKeys: Set<String> = []

    /// Refreshes real conversation titles and context-window figures for Cursor sessions from
    /// `state.vscdb` off the main thread (single-key lookup, coalesced, cached by DB + WAL stamp).
    private func syncCursorMetadata(for keys: [String]) {
        for key in keys where sessions[key]?.agent == .cursor {
            pendingCursorSyncKeys.insert(key)
        }
        guard !cursorSyncInFlight, !pendingCursorSyncKeys.isEmpty else { return }
        let batchKeys = Array(pendingCursorSyncKeys)
        pendingCursorSyncKeys.removeAll(keepingCapacity: true)
        let pairs: [(key: String, sessionId: String)] = batchKeys.compactMap { key in
            guard let s = sessions[key], s.agent == .cursor else { return nil }
            return (key, s.sessionId)
        }
        guard !pairs.isEmpty else { return }
        cursorSyncInFlight = true
        let index = cursorIndex
        let home = Paths.home()
        let ids = pairs.map(\.sessionId)
        peekQueue.async { [weak self] in
            let summaries = index.summaries(for: ids, home: home)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cursorSyncInFlight = false
                    var titleChanged = false
                    for (key, sid) in pairs {
                        guard let summary = summaries[sid], let s = self.sessions[key] else { continue }
                        let newTitle = summary.title
                        let titleNeedsUpdate = newTitle != nil && newTitle != s.peek?.title
                        let newUsed = summary.contextTokensUsed.flatMap { $0 > 0 ? $0 : nil }
                        let newLimit = summary.contextTokenLimit.flatMap { $0 > 0 ? $0 : nil }
                        let usageNeedsUpdate: Bool = {
                            guard let used = newUsed, let curUsage = s.usage else { return false }
                            let effectiveLimit = newLimit ?? curUsage.contextWindow
                            return curUsage.context != used || curUsage.contextWindow != effectiveLimit
                        }()
                        guard titleNeedsUpdate || usageNeedsUpdate else { continue }
                        self.update(key, alert: false) { cur in
                            guard var cur else { return nil }
                            if let t = newTitle, t != cur.peek?.title {
                                var peek = cur.peek ?? TranscriptPeek()
                                peek.title = t
                                cur.peek = peek
                            }
                            if let used = newUsed, var u = cur.usage {
                                u.context = used
                                if let l = newLimit { u.contextWindow = l }
                                cur.usage = u
                            }
                            return cur
                        }
                        if titleNeedsUpdate { titleChanged = true }
                    }
                    if titleChanged { self.reconcileCursorMigrations() }
                    if !self.pendingCursorSyncKeys.isEmpty { self.syncCursorMetadata(for: []) }
                }
            }
        }
    }

    @ObservationIgnored private var deepseekSyncInFlight = false
    @ObservationIgnored private var pendingDeepSeekSyncKeys: Set<String> = []

    /// Refreshes DeepSeek dsh titles, prompts, replies, token totals, context pressure, and stale
    /// turn settlement from `~/.dsh/storages/session_projcache/sessions/<id>.json` off the main thread.
    private func syncDeepSeekMetadata(for keys: [String]) {
        for key in keys where sessions[key]?.agent == .deepseek {
            pendingDeepSeekSyncKeys.insert(key)
        }
        guard !deepseekSyncInFlight, !pendingDeepSeekSyncKeys.isEmpty else { return }
        let batchKeys = Array(pendingDeepSeekSyncKeys)
        pendingDeepSeekSyncKeys.removeAll(keepingCapacity: true)
        let pairs: [(key: String, sessionId: String)] = batchKeys.compactMap { key in
            guard let s = sessions[key], s.agent == .deepseek else { return nil }
            return (key, s.sessionId)
        }
        guard !pairs.isEmpty else { return }
        deepseekSyncInFlight = true
        let index = deepseekIndex
        let home = Paths.home()
        let ids = pairs.map(\.sessionId)
        peekQueue.async { [weak self] in
            index.refreshCatalog(home: home)
            let summaries = index.summaries(for: ids, home: home)
            var links: [String: DeepSeekParentLink] = [:]
            var catalogEntries: [String: DeepSeekSubagentEntry] = [:]
            for sid in ids {
                if let link = index.parentLink(for: sid, home: home, useCache: true) {
                    links[sid] = link
                }
                if let entry = index.subagentEntry(for: sid, home: home, useCache: true) {
                    catalogEntries[sid] = entry
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.deepseekSyncInFlight = false
                    let now = Date()
                    for (key, sid) in pairs {
                        let summary = summaries[sid]
                        let link = links[sid]
                        let catalogEntry = catalogEntries[sid]
                        guard summary != nil || link != nil || catalogEntry != nil, self.sessions[key] != nil else { continue }
                        let oldParent = self.sessions[key]?.parentId
                        self.update(key, alert: false) { cur in
                            guard var cur else { return nil }
                            var changed = false
                            if cur.parentId == nil || cur.parentId == DeepSeekIndex.unresolvedParentKey,
                               let pk = self.resolveDeepSeekParentKey(link: link, for: cur),
                               pk != cur.parentId, pk != cur.id {
                                cur.parentId = pk
                                changed = true
                            }
                            let isSub = cur.parentId != nil || summary?.isSubagent == true
                            let desiredTitle = DeepSeekIndex.preferredTitle(
                                summary: summary,
                                catalogEntry: catalogEntry,
                                isSubagent: isSub
                            )
                            let hasCleanSubagentTitle = isSub
                                && (summary?.subagentLabel != nil || catalogEntry?.label != nil || catalogEntry?.name != nil)
                            let cacheIsFresh = summary?.modifiedAt.map { $0 >= cur.lastEventAt } ?? false

                            var peek = cur.peek ?? TranscriptPeek()
                            var peekChanged = false
                            if let t = desiredTitle, t != peek.title,
                               peek.title == nil || cacheIsFresh || hasCleanSubagentTitle {
                                peek.title = t
                                peekChanged = true
                            }
                            if let summary {
                                // Only backfill truncated cache prompt/reply when live hook events did not supply them,
                                // and never leak an older turn's response while a newer turn is running.
                                let hasTurnPrompt = cur.turns.contains { !$0.prompt.isEmpty }
                                if let p = summary.lastPrompt, !hasTurnPrompt,
                                   peek.lastPrompt == nil || (cacheIsFresh && peek.lastPrompt != p) {
                                    peek.lastPrompt = p
                                    peekChanged = true
                                }
                                if let r = summary.lastReply,
                                   cur.turns.last?.lastMessage == nil,
                                   peek.lastReply == nil,
                                   cur.status == .idle || cacheIsFresh {
                                    peek.lastReply = r
                                    peekChanged = true
                                }
                            }
                            if peekChanged {
                                cur.peek = peek == TranscriptPeek() ? nil : peek
                                changed = true
                            }

                            if let summary {
                                let sumTotal = summary.totalTokens
                                if cur.usage == nil {
                                    if sumTotal > 0 {
                                        // Align startedAt with dsh's creation time so Activity.tokenDelta treats
                                        // historical totals from a resumed session as baseline, not a live spike.
                                        if let createdAt = summary.createdAt, createdAt < cur.startedAt {
                                            cur.startedAt = createdAt
                                            changed = true
                                        }
                                        var u = Usage()
                                        u.input = summary.inputTokens ?? 0
                                        u.output = summary.outputTokens ?? 0
                                        u.cacheRead = summary.cacheReadTokens ?? 0
                                        u.cacheWrite = summary.cacheWriteTokens ?? 0
                                        if let ctx = summary.contextUsed, ctx > 0 { u.context = ctx }
                                        if let win = summary.contextWindow, win > 0 { u.contextWindow = win }
                                        cur.usage = u
                                        changed = true
                                    }
                                } else if var u = cur.usage {
                                    // Keep live hook-accumulated token totals; only supplement context-window figures.
                                    if let ctx = summary.contextUsed, ctx > 0, u.context == 0 || cacheIsFresh {
                                        u.context = ctx
                                    }
                                    if let win = summary.contextWindow, win > 0 {
                                        u.contextWindow = win
                                    }
                                    if cur.usage != u {
                                        cur.usage = u
                                        changed = true
                                    }
                                }

                                // Reconcile a turn that already finished in dsh (e.g. while YaaKanban was closed
                                // or before hooks attached) using the cache file's real mtime, without stomping
                                // a freshly active turn or an open question.
                                if summary.turnOpen == false,
                                   !summary.hasActiveQuestion,
                                   let mtime = summary.modifiedAt,
                                   mtime > cur.lastEventAt.addingTimeInterval(1),
                                   cur.status == .stuck
                                       || ((cur.status == .running || cur.status == .needsInput) && now.timeIntervalSince(cur.lastEventAt) > 15) {
                                    let settledAt = max(mtime, cur.turns.last?.startedAt ?? mtime)
                                    let ev = AgentEvent(agent: .deepseek, sessionId: cur.sessionId, at: settledAt, kind: .statusSnapshot(.idle))
                                    let next = SessionReducer.apply(ev, to: cur)
                                    if next != cur {
                                        cur = next
                                        changed = true
                                    }
                                }
                            }

                            return changed ? cur : nil
                        }
                        if let pk = self.sessions[key]?.parentId, pk != oldParent {
                            self.reparentChildren(of: key, to: pk)
                        }
                    }
                    if !self.pendingDeepSeekSyncKeys.isEmpty { self.syncDeepSeekMetadata(for: []) }
                }
            }
        }
    }

    /// Silently retires live unpinned Cursor sessions superseded by a `move_agent_to_root`
    /// workspace migration (which creates a new conversation ID for the same sidebar chat).
    private func reconcileCursorMigrations() {
        let superseded = CursorIndex.migratedPredecessors(among: Array(sessions.values), pinned: Set(settings.pinned))
        for item in superseded {
            update(item.oldId, alert: false) { s in
                guard var s, s.dismissedAt == nil else { return nil }
                s.dismissedAt = item.replacedAt
                s.unreadSince = nil
                return s
            }
        }
    }

    // MARK: User actions

    /// Turning background-agent tracking off forgets Claude's agents still out; the stuck check then
    /// finishes sessions with nothing after their stopped turn (others go stuck on silence).
    func forgetBackgroundTasks() {
        for key in sessions.keys where sessions[key]?.agent == .claudeCode && sessions[key]?.backgroundTasks != nil {
            update(key, alert: false) { s in
                guard var s else { return nil }
                s.backgroundTasks = nil
                return s
            }
        }
    }

    /// The user looked at the session: a finished turn counts as reviewed, and the clocks for
    /// turning blue and leaving the board start again.
    func markRead(_ key: String) {
        update(key, alert: false) { s in
            guard var s else { return nil }
            s.unreadSince = nil
            s.reviewedAt = Date()
            return s
        }
    }

    /// The user wants to come back to a reviewed turn: it is to review again, its flash clock
    /// restarting now.
    func markUnread(_ key: String) {
        update(key, alert: false) { s in
            guard var s, s.display == .done else { return nil }
            s.markUnread(at: Date())
            return s
        }
    }

    /// When the user last clicked each card, so a session waiting on them stops flashing.
    private(set) var acknowledged: [String: Date] = [:]

    func jump(_ key: String) {
        // A sub-agent has no window of its own; walk parent links iteratively (cycle-safe) to its root.
        var targetKey = key
        var seen: Set<String> = [targetKey]
        acknowledged[targetKey] = Date()
        while let p = sessions[targetKey]?.parentId, sessions[p] != nil, seen.insert(p).inserted {
            targetKey = p
            acknowledged[targetKey] = Date()
        }
        markRead(targetKey)
        guard let s = sessions[targetKey] else { return }
        record([ActivityRow(at: Date(), session: targetKey, kind: .focus)])
        let agTarget = antigravityJumpTarget(for: s)
        guard Self.isGone(s) else { telemetry.count(.jump(s.terminal)); jumper.jump(to: s, antigravityTarget: agTarget); return }
        let agentName = displayName(for: s)
        if s.agent == .deepseek {
            let alert = NSAlert()
            if let icon = BrandMark.image { alert.icon = icon }
            alert.messageText = String(localized: "\(agentName) is no longer running")
            alert.informativeText = String(localized: "Run `dsh web` to reopen this session in your browser.")
            alert.addButton(withTitle: String(localized: "Copy `dsh web`"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.runLater { answer in
                if answer == .alertFirstButtonReturn {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("dsh web", forType: .string)
                }
            }
            return
        }
        let runners = waveRunners(for: s)
        let cmd = resumeCommand(for: s)
        let name = s.terminal?.termProgram.flatMap(TerminalJumper.app(forTermProgram:))?.localizedName ?? String(localized: "Terminal")
        let isDesktopApp = s.isAntigravityApp || TerminalJumper.codexAppThread(s) != nil
        let why: String? = !isDesktopApp && s.terminal?.isWave == true && runners.isEmpty ? String(localized: "Wave’s authorization has expired")
            : TerminalJumper.runsResume(s, resumeCommand: cmd) ? nil
            : cmd == nil && s.agent == .custom ? String(localized: "No resume command is configured for \(agentName)")
            : s.terminal?.termProgram == "waveterm" ? String(localized: "It’s not known which Wave tab it was in")
            : String(localized: "\(name) doesn’t accept typed-in commands from other apps")
        let canCopy = cmd != nil
        Self.reopenAlert(s, agentName: agentName, canCopy: canCopy, cannotRun: why.map { ($0, name) }).runLater { [self] answer in
            switch answer {
            case .alertFirstButtonReturn:
                telemetry.count(.resume)
                jumper.resume(s, resumeCommand: cmd, agentName: agentName, antigravityTarget: agTarget, wave: runners) {
                    Self.tellResumeFailed(s, agentName: agentName)
                }
            case .alertSecondButtonReturn where canCopy:
                telemetry.count(.resume)
                copyResume(s)
            default: break
            }
        }
    }

    /// Wave terminals that may still run commands in the session's tab, best first: its own token,
    /// then other sessions in that tab, live ones (their block is surely open) before gone ones,
    /// newest first. A token whose block was closed fails and the next is tried.
    private func waveRunners(for s: SessionState) -> [TerminalContext] {
        guard let t = s.terminal, t.isWave else { return [] }
        let others = t.waveTabId.map { tab in
            sessions.values.filter { $0.id != s.id && $0.terminal?.waveTabId == tab && $0.terminal?.waveJWT != nil }
                .sorted { a, b in
                    let (la, lb) = (!Self.isGone(a), !Self.isGone(b))
                    return la != lb ? la : a.lastEventAt > b.lastEventAt
                }
                .compactMap(\.terminal)
        } ?? []
        var seen = Set<String>()
        return ([t] + others).filter { $0.waveJWT.map { seen.insert($0).inserted } ?? false }
    }

    private static func tellResumeFailed(_ s: SessionState, agentName: String) {
        let alert = NSAlert()
        if let icon = BrandMark.image { alert.icon = icon }
        alert.messageText = String(localized: "Couldn’t open it in Wave")
        alert.informativeText = String(localized: "The tab or terminal may be closed, or Wave’s authorization may have expired. The resume command is copied: open a new terminal in Wave and paste it to continue \(agentName).")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// `cannotRun`: why the command can't be typed in for the user, and the terminal to go to.
    private static func reopenAlert(_ s: SessionState, agentName: String, canCopy: Bool, cannotRun: (why: String, app: String)?) -> NSAlert {
        let alert = NSAlert()
        if let icon = BrandMark.image { alert.icon = icon }
        alert.messageText = String(localized: "\(agentName) is no longer running")
        if let (why, app) = cannotRun {
            // Nothing can type into that terminal: go there and paste.
            alert.informativeText = String(localized: "\(why), so it can’t be reopened automatically. YaaKanban will switch to \(app) and copy the resume command: open a new terminal there and paste it to continue.")
            alert.addButton(withTitle: String(localized: "Switch to \(app) and Copy"))
        } else if TerminalJumper.codexAppThread(s) != nil {
            // The Codex app keeps the thread: reopening it is opening the app at that conversation.
            alert.informativeText = String(localized: "Open this conversation in the Codex app?")
            alert.addButton(withTitle: String(localized: "Open in Codex"))
        } else if TerminalJumper.antigravityAppURL(for: s) != nil {
            alert.informativeText = String(localized: "Open this conversation in Antigravity?")
            alert.addButton(withTitle: String(localized: "Open in Antigravity"))
        } else {
            alert.informativeText = String(localized: "Reopen this session in its original terminal?")
            alert.addButton(withTitle: String(localized: "Reopen"))
        }
        if canCopy { alert.addButton(withTitle: String(localized: "Copy Resume Command")) }
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert
    }

    /// The agent is no longer running this session: it ended, its host desktop app is not running
    /// (for Antigravity App/IDE and Codex App, whose conversations survive app restarts and reboots),
    /// or its CLI process died (a crashed terminal).
    static func isGone(_ s: SessionState) -> Bool {
        s.isGone(isProcessAlive: ProcessUtil.isAlive) {
            TerminalJumper.hostDesktopAppRunning(for: s)
        }
    }

    /// Ends a session on the boards: it stays in history and comes back if the agent needs the user.
    func dismiss(_ key: String) {
        update(key, alert: false) { s in
            guard var s else { return nil }
            s.dismissedAt = Date()
            s.unreadSince = nil
            return s
        }
    }

    func undismiss(_ key: String) {
        update(key, alert: false) { s in
            guard var s, s.dismissedAt != nil else { return nil }
            s.dismissedAt = nil
            return s
        }
    }

    /// How far back the panel's search reaches.
    static let searchDays = 14

    /// Top-level sessions active in the last `searchDays` days that match `query` (all of them for
    /// an empty one), most recent first: what the panel's search finds.
    func search(_ query: String) -> [SessionState] {
        let since = Date().addingTimeInterval(-Double(Self.searchDays) * 86400)
        let q = query.trimmingCharacters(in: .whitespaces)
        return sorted(sessions.values.filter {
            $0.parentId == nil && !$0.isUnstarted && $0.quietSince >= since
                && (q.isEmpty || $0.matches(q, agentDisplayName: displayName(for: $0)))
        })
    }

    /// Puts an ended session back on the boards as a reviewed card, with a fresh retention.
    func restore(_ key: String) {
        update(key, alert: false) { s in
            guard var s else { return nil }
            let now = Date()
            s.dismissedAt = nil
            s.unreadSince = nil
            s.reviewedAt = now
            s.restoredAt = now
            return s
        }
    }

    /// Asks for a new name; an empty one goes back to the agent's title.
    func rename(_ key: String) {
        guard let s = sessions[key] else { return }
        let alert = NSAlert()
        if let icon = BrandMark.image { alert.icon = icon }
        alert.messageText = String(localized: "Rename Session")
        alert.informativeText = String(localized: "Only changes the name shown in YaaKanban. Leave it empty to go back to the agent’s title.")
        let field = NSTextField(string: s.customName ?? s.title)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        alert.runLater { [self] answer in
            guard answer == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            telemetry.count(.rename)
            update(key, alert: false) { s in
                guard var s else { return nil }
                s.customName = name.isEmpty ? nil : String(name.prefix(80))
                return s
            }
        }
    }

    func remove(_ key: String) {
        // A later replay must not bring back a deleted session.
        if replay != nil {
            saveAllNow()
            guard replay == nil else { scheduleSave(); return }
        }
        do { try store?.delete(id: key) }
        catch { historyError = "Cannot delete history: \(error)"; return }
        settings.pinned.removeAll { $0 == key }
        sessions[key] = nil
        unsaved.remove(key)
    }
}
