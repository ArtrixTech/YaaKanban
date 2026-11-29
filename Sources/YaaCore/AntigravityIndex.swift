import Foundation
import SQLite3

/// Metadata read from Antigravity's local `conversation_summaries.db`.
public struct AntigravitySummary: Equatable, Sendable {
    public var title: String?
    /// Subagent / workflow-worker parent UUID (folds under its parent card).
    public var parentId: String?
    /// Host conversation UUID for a `/btw` side question (stays an independent card,
    /// but jumps to this host conversation and selects its side-question tab).
    public var sideQuestionParentId: String?
    public var status: String?
    public var notFullyIdle: Bool
    public var killed: Bool
    public var lastModifiedAt: Date?

    public init(title: String? = nil, parentId: String? = nil, sideQuestionParentId: String? = nil,
                status: String? = nil, notFullyIdle: Bool = false, killed: Bool = false,
                lastModifiedAt: Date? = nil) {
        self.title = title
        self.parentId = parentId
        self.sideQuestionParentId = sideQuestionParentId
        self.status = status
        self.notFullyIdle = notFullyIdle
        self.killed = killed
        self.lastModifiedAt = lastModifiedAt
    }

    /// True while Antigravity reports active work (planner running, or turn idle while waiting on
    /// background commands, subagents, workflows, or timers). Mirrors Antigravity's own `notFullyIdle`.
    public var isBackgroundWorking: Bool { !killed && notFullyIdle }

    /// True when Antigravity reports the conversation completely idle: neither running nor holding
    /// background commands/subagents/timers, and not killed.
    public var isFullyIdle: Bool { !killed && !notFullyIdle && status == "CASCADE_RUN_STATUS_IDLE" }

    /// True when this conversation is a `/btw` side question hosted inside another conversation's side panel.
    public var isSideQuestion: Bool { sideQuestionParentId != nil }
}

/// Resolved destination when focusing an Antigravity desktop conversation from YaaKanban.
public struct AntigravityJumpTarget: Equatable, Sendable {
    /// Top-level Antigravity conversation UUID present in the sidebar / `⌘K` picker.
    public var conversationId: String
    /// Real title of `conversationId`, used for window-title matching and `⌘K` picker fallback.
    public var conversationTitle: String?
    /// Title of the `/btw` side-question tab inside `conversationId`'s right panel, if jumping to a side question.
    public var sideQuestionTitle: String?

    public init(conversationId: String, conversationTitle: String? = nil, sideQuestionTitle: String? = nil) {
        self.conversationId = conversationId
        self.conversationTitle = conversationTitle
        self.sideQuestionTitle = sideQuestionTitle
    }
}

/// Read-only, mtime-cached lookup over Antigravity's local `conversation_summaries.db`
/// (`~/.gemini/antigravity`, `~/.gemini/antigravity-cli`, `~/.gemini/antigravity-ide`).
/// Supplies real conversation titles, subagent parent links, and background-work (`not_fully_idle`) state.
public final class AntigravityIndex {
    /// Synthetic background task id used to hold a stopped Antigravity turn while `not_fully_idle == 1`.
    public static let backgroundTaskId = "antigravity:background"
    /// Grace window after `last_modified_time` before settling a `CASCADE_RUN_STATUS_IDLE` turn
    /// whose `Stop` hook never arrived, so a normal `Stop` / `USER_CANCELED` hook always wins.
    public static let idleSettleGrace: TimeInterval = 15

    /// Reconciles an Antigravity session's lifecycle state against `conversation_summaries.db`.
    /// Returns the updated state, or `nil` when no transition is needed.
    public static func reconcile(
        _ s: SessionState,
        summary: AntigravitySummary,
        now: Date,
        isAlive: (Int32) -> Bool
    ) -> SessionState? {
        guard s.agent == .antigravity else { return nil }
        // 1. Permanently killed (e.g. `manage_subagents(kill)` or `swarm(kill)`): Antigravity
        // skips the `Stop` hook and shares `language_server`'s PID, so end the session from the DB.
        if summary.killed {
            guard s.status != .ended, s.status != .idle || s.parentId != nil else { return nil }
            let at = max(s.lastEventAt, s.turns.last?.endedAt ?? s.lastEventAt, summary.lastModifiedAt ?? s.lastEventAt)
            let e = AgentEvent(agent: .antigravity, sessionId: s.sessionId, at: at, kind: .sessionEnd)
            let out = SessionReducer.apply(e, to: s)
            return out == s ? nil : out
        }
        // 2. Held turn whose background work (`not_fully_idle`) has cleared.
        let waiting = s.backgroundTasks?.contains(backgroundTaskId) == true
        if waiting, !summary.isBackgroundWorking {
            let e = AgentEvent(agent: .antigravity, sessionId: s.sessionId, at: s.lastEventAt,
                               kind: .backgroundEnd(id: backgroundTaskId))
            let out = SessionReducer.apply(e, to: s)
            return out == s ? nil : out
        }
        // 3. Idle turn that Antigravity still reports as working in the background.
        if !waiting, summary.isBackgroundWorking, s.status == .idle, s.dismissedAt == nil,
           s.agentPid.map(isAlive) == true {
            var cur = s
            cur.backgroundTasks = (cur.backgroundTasks ?? []) + [backgroundTaskId]
            cur.status = .running
            cur.unreadSince = nil
            cur.stuckReason = nil
            return cur
        }
        // 4. Missed `Stop` fallback: DB reports completely idle (`CASCADE_RUN_STATUS_IDLE`,
        // `not_fully_idle = 0`) strictly after our last hook event and settled past the hook
        // delivery grace window, with no tool call in flight.
        if !waiting, summary.isFullyIdle,
           s.status == .running || s.status == .stuck,
           s.runningTools.isEmpty, s.subagents.isEmpty,
           let modifiedAt = summary.lastModifiedAt,
           modifiedAt > s.lastEventAt.addingTimeInterval(1),
           now.timeIntervalSince(modifiedAt) >= idleSettleGrace {
            let e = AgentEvent(agent: .antigravity, sessionId: s.sessionId, at: modifiedAt,
                               kind: .statusSnapshot(.idle))
            let out = SessionReducer.apply(e, to: s)
            return out == s ? nil : out
        }
        return nil
    }

    private struct Cache {
        var dbMtime: Date?
        var walMtime: Date?
        var entries: [String: AntigravitySummary]
    }

    private var caches: [String: Cache] = [:]

    public init() {}

    /// Resolves the `conversation_summaries.db` matching `session`'s Antigravity flavor.
    public static func dbURL(for session: SessionState, home: URL = Paths.home()) -> URL {
        if let p = session.transcriptPath {
            for marker in ["/.gemini/antigravity-cli/", "/.gemini/antigravity-ide/", "/.gemini/antigravity/"] {
                if let r = p.range(of: marker) {
                    let base = String(p[..<r.upperBound])
                    return URL(fileURLWithPath: base).appendingPathComponent("conversation_summaries.db")
                }
            }
        }
        return home.appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
    }

    /// Returns the stored summary for `session`, or `nil` if the conversation is not in the DB yet.
    public func summary(for session: SessionState, home: URL = Paths.home()) -> AntigravitySummary? {
        lookup(conversationId: session.sessionId, in: Self.dbURL(for: session, home: home))
    }

    /// Real conversation title for `session` (nil if unknown or empty).
    public func title(for session: SessionState, home: URL = Paths.home()) -> String? {
        summary(for: session, home: home)?.title
    }

    /// Real conversation title by raw conversation UUID in the DB associated with `session`.
    public func title(forConversationId id: String, near session: SessionState, home: URL = Paths.home()) -> String? {
        lookup(conversationId: id, in: Self.dbURL(for: session, home: home))?.title
    }

    /// Walks `parent_conversation_id` links up to the root folding parent UUID, or `nil`
    /// if `session` should appear as a top-level card (including `/btw` side questions).
    public func rootParentId(for session: SessionState, home: URL = Paths.home()) -> String? {
        rootParentId(of: session.sessionId, in: Self.dbURL(for: session, home: home))
    }

    /// Walks `parent_conversation_id` links for a raw Antigravity conversation UUID across
    /// the known Antigravity flavor DBs when only the ID is known (e.g. from `ANTIGRAVITY_CONVERSATION_ID`).
    public func rootParentId(ofConversationId id: String, home: URL = Paths.home()) -> String? {
        for rel in [".gemini/antigravity", ".gemini/antigravity-cli", ".gemini/antigravity-ide"] {
            let db = home.appendingPathComponent(rel).appendingPathComponent("conversation_summaries.db")
            if let root = rootParentId(of: id, in: db) { return root }
        }
        return nil
    }

    /// Resolves the top-level Antigravity conversation to focus for `session`, traversing both
    /// subagent (`parentId`) and `/btw` side-question (`sideQuestionParentId`) links.
    public func jumpTarget(for session: SessionState, home: URL = Paths.home()) -> AntigravityJumpTarget {
        jumpTarget(of: session.sessionId, fallbackTitle: session.peek?.title, in: Self.dbURL(for: session, home: home))
    }

    public func lookup(conversationId: String, in dbURL: URL) -> AntigravitySummary? {
        entries(in: dbURL)[conversationId]
    }

    public func rootParentId(of conversationId: String, in dbURL: URL) -> String? {
        let map = entries(in: dbURL)
        var cur = conversationId
        var seen: Set<String> = [cur]
        var root: String?
        for _ in 0..<8 {
            guard let parent = map[cur]?.parentId, !parent.isEmpty, seen.insert(parent).inserted else { break }
            root = parent
            cur = parent
        }
        return root
    }

    public func jumpTarget(of conversationId: String, fallbackTitle: String? = nil, in dbURL: URL) -> AntigravityJumpTarget {
        let map = entries(in: dbURL)
        var cur = conversationId
        var seen: Set<String> = [cur]
        var sideQuestionTitle: String?
        for _ in 0..<8 {
            guard let entry = map[cur] else { break }
            if let parent = entry.parentId, !parent.isEmpty, seen.insert(parent).inserted {
                cur = parent
            } else if let host = entry.sideQuestionParentId, !host.isEmpty, seen.insert(host).inserted {
                if sideQuestionTitle == nil {
                    sideQuestionTitle = entry.title ?? (cur == conversationId ? fallbackTitle : nil)
                }
                cur = host
            } else {
                break
            }
        }
        let hostTitle = map[cur]?.title ?? (cur == conversationId ? fallbackTitle : nil)
        return AntigravityJumpTarget(conversationId: cur, conversationTitle: hostTitle, sideQuestionTitle: sideQuestionTitle)
    }

    private func entries(in dbURL: URL) -> [String: AntigravitySummary] {
        let key = dbURL.path
        let dbMtime = dbURL.currentModificationDate
        guard dbMtime != nil else {
            caches.removeValue(forKey: key)
            return [:]
        }
        let walMtime = URL(fileURLWithPath: key + "-wal").currentModificationDate
        if let hit = caches[key], hit.dbMtime == dbMtime, hit.walMtime == walMtime {
            return hit.entries
        }
        let loaded = Self.readDB(at: dbURL)
        caches[key] = Cache(dbMtime: dbMtime, walMtime: walMtime, entries: loaded)
        return loaded
    }

    private static func readDB(at url: URL) -> [String: AntigravitySummary] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let fullWithTimeSQL = "SELECT conversation_id, title, parent_conversation_id, status, not_fully_idle, killed, raw_summary, last_modified_time FROM conversation_summaries;"
        let fullSQL = "SELECT conversation_id, title, parent_conversation_id, status, not_fully_idle, killed, raw_summary FROM conversation_summaries;"
        let statusSQL = "SELECT conversation_id, title, parent_conversation_id, status, not_fully_idle, killed FROM conversation_summaries;"
        let legacySQL = "SELECT conversation_id, title, parent_conversation_id FROM conversation_summaries;"
        var stmt: OpaquePointer?
        var hasStatusCols = true
        var hasRawSummary = true
        var hasLastModified = true
        if sqlite3_prepare_v2(db, fullWithTimeSQL, -1, &stmt, nil) != SQLITE_OK {
            hasLastModified = false
            if sqlite3_prepare_v2(db, fullSQL, -1, &stmt, nil) != SQLITE_OK {
                hasRawSummary = false
                if sqlite3_prepare_v2(db, statusSQL, -1, &stmt, nil) != SQLITE_OK {
                    hasStatusCols = false
                    guard sqlite3_prepare_v2(db, legacySQL, -1, &stmt, nil) == SQLITE_OK else { return [:] }
                }
            }
        }
        defer { sqlite3_finalize(stmt) }

        let fracFmt = ISO8601DateFormatter()
        fracFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plainFmt = ISO8601DateFormatter()
        plainFmt.formatOptions = [.withInternetDateTime]

        var out: [String: AntigravitySummary] = [:]
        var annotationSideParents: [String: String] = [:]
        var sideQuestionTitles: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cId = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: cId)
            guard !id.isEmpty else { continue }
            let rawTitle = sqlite3_column_text(stmt, 1).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let rawParent = sqlite3_column_text(stmt, 2).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let rawStatus = hasStatusCols ? sqlite3_column_text(stmt, 3).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } : nil
            let notFullyIdle = hasStatusCols && sqlite3_column_int(stmt, 4) != 0
            let killed = hasStatusCols && sqlite3_column_int(stmt, 5) != 0

            var rawMeta = RawSummaryMeta()
            if hasRawSummary, let blob = sqlite3_column_blob(stmt, 6) {
                let len = Int(sqlite3_column_bytes(stmt, 6))
                if len > 0 {
                    rawMeta = parseRawSummary(Data(bytes: blob, count: len))
                }
            }
            let lastModifiedAt: Date? = hasLastModified
                ? sqlite3_column_text(stmt, 7).flatMap {
                    parseTimestamp(String(cString: $0), fractional: fracFmt, plain: plainFmt)
                }
                : nil

            for childId in rawMeta.sideQuestionIds where childId != id {
                annotationSideParents[childId] = id
            }
            for (childId, sqTitle) in rawMeta.sideQuestionTitles where childId != id {
                annotationSideParents[childId] = id
                sideQuestionTitles[childId] = sqTitle
            }

            func validParent(_ candidate: String?) -> String? {
                guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty, trimmed != id else { return nil }
                return trimmed
            }

            let parentId = validParent(rawParent)
                ?? validParent(rawMeta.parentConversationId)
                ?? validParent(rawMeta.toolParentConversationId)
                ?? validParent(rawMeta.sourceConversationId)
                ?? validParent(rawMeta.sourceRootConversationId)
                ?? validParent(rawMeta.rootConversationId)

            let title: String?
            if let rawTitle, !rawTitle.isEmpty {
                title = rawTitle
            } else if parentId != nil {
                // Spawned subagents and workflow workers leave the SQLite `title` column empty
                // while carrying their role (`subagent_spec.role`) or task label
                // (`source_metadata.tool.title`) inside `raw_summary`.
                let fallbackType = rawMeta.subagentType.flatMap { $0 == "self" ? nil : $0 }
                title = rawMeta.toolTitle ?? rawMeta.subagentRole ?? fallbackType
            } else {
                title = nil
            }

            out[id] = AntigravitySummary(
                title: title,
                parentId: parentId,
                status: (rawStatus?.isEmpty == false) ? rawStatus : nil,
                notFullyIdle: notFullyIdle,
                killed: killed,
                lastModifiedAt: lastModifiedAt
            )
        }

        // Antigravity stores `/btw` side-question ownership in `conversation_parents` instead of
        // adding rows to `conversation_summaries`. Read it when present so side questions keep
        // their own cards while resolving their real title and host conversation for jumping.
        var parentStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT conversation_id, parent_id FROM conversation_parents;", -1, &parentStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(parentStmt) }
            while sqlite3_step(parentStmt) == SQLITE_ROW {
                guard let cChild = sqlite3_column_text(parentStmt, 0),
                      let cParent = sqlite3_column_text(parentStmt, 1) else { continue }
                let childId = String(cString: cChild).trimmingCharacters(in: .whitespacesAndNewlines)
                let hostId = String(cString: cParent).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !childId.isEmpty, !hostId.isEmpty, childId != hostId else { continue }
                if var existing = out[childId] {
                    if existing.parentId == nil { existing.sideQuestionParentId = hostId }
                    if existing.title == nil { existing.title = sideQuestionTitles[childId] }
                    out[childId] = existing
                } else {
                    out[childId] = AntigravitySummary(
                        title: sideQuestionTitles[childId],
                        parentId: nil,
                        sideQuestionParentId: hostId
                    )
                }
            }
        }

        // Fallback if `conversation_parents` is absent or lagged behind parent annotations; skip
        // ids that already have their own `conversation_summaries` row (e.g. promoted `/btw`).
        for (childId, hostId) in annotationSideParents where out[childId] == nil {
            out[childId] = AntigravitySummary(
                title: sideQuestionTitles[childId],
                parentId: nil,
                sideQuestionParentId: hostId
            )
        }
        return out
    }

    /// Subset of `CascadeTrajectorySummary`:
    /// - `annotations` (`field 15`, `ConversationAnnotations`): `/btw` side-question IDs & titles.
    /// - `trajectory_metadata` (`field 17`, `CortexTrajectoryMetadata`): subagent & workflow-worker links and labels.
    struct RawSummaryMeta: Equatable {
        var parentConversationId: String?
        var rootConversationId: String?
        var toolParentConversationId: String?
        var toolTitle: String?
        var sourceConversationId: String?
        var sourceRootConversationId: String?
        var subagentType: String?
        var subagentRole: String?
        var sideQuestionIds: [String] = []
        var sideQuestionTitles: [String: String] = [:]
    }

    static func parseRawSummary(_ data: Data) -> RawSummaryMeta {
        var meta = RawSummaryMeta()
        parseMessage(data[...]) { field, wire, slice in
            guard wire == 2 else { return }
            switch field {
            case 15: // CascadeTrajectorySummary.annotations (ConversationAnnotations)
                parseAnnotations(slice, into: &meta)
            case 17: // CascadeTrajectorySummary.trajectory_metadata (CortexTrajectoryMetadata)
                parseTrajectoryMetadata(slice, into: &meta)
            default:
                break
            }
        }
        return meta
    }

    private static func parseAnnotations(_ data: Data.SubSequence, into meta: inout RawSummaryMeta) {
        parseMessage(data) { field, wire, slice in
            guard wire == 2 else { return }
            switch field {
            case 17: // side_question_cascade_ids (repeated string)
                if let s = nonEmptyUTF8(slice) { meta.sideQuestionIds.append(s) }
            case 18: // side_question_titles (map<string, string>: f1 = key, f2 = value)
                var key: String?
                var val: String?
                parseMessage(slice) { entryField, entryWire, entrySlice in
                    guard entryWire == 2 else { return }
                    if entryField == 1 { key = nonEmptyUTF8(entrySlice) }
                    else if entryField == 2 { val = nonEmptyUTF8(entrySlice) }
                }
                if let key, let val { meta.sideQuestionTitles[key] = val }
            default:
                break
            }
        }
    }

    private static func parseTrajectoryMetadata(_ data: Data.SubSequence, into meta: inout RawSummaryMeta) {
        parseMessage(data) { field, wire, slice in
            guard wire == 2 else { return }
            switch field {
            case 5: // parent_conversation_id
                if let s = nonEmptyUTF8(slice) { meta.parentConversationId = s }
            case 6: // root_conversation_id
                if let s = nonEmptyUTF8(slice) { meta.rootConversationId = s }
            case 8: // subagent_spec (SubagentSpec)
                parseMessage(slice) { subField, subWire, subSlice in
                    guard subWire == 2 else { return }
                    if subField == 1, let s = nonEmptyUTF8(subSlice) { meta.subagentType = s }
                    else if subField == 2, let s = nonEmptyUTF8(subSlice) { meta.subagentRole = s }
                }
            case 12: // source_metadata (SourceMetadata)
                parseMessage(slice) { srcField, srcWire, srcSlice in
                    guard srcWire == 2 else { return }
                    switch srcField {
                    case 1: // tool (ToolSourceMetadata)
                        parseMessage(srcSlice) { toolField, toolWire, toolSlice in
                            guard toolWire == 2 else { return }
                            if toolField == 1, let s = nonEmptyUTF8(toolSlice) { meta.toolParentConversationId = s }
                            else if toolField == 4, let s = nonEmptyUTF8(toolSlice) { meta.toolTitle = s }
                        }
                    case 4: // conversation_id
                        if let s = nonEmptyUTF8(srcSlice) { meta.sourceConversationId = s }
                    case 6: // root_conversation_id
                        if let s = nonEmptyUTF8(srcSlice) { meta.sourceRootConversationId = s }
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
    }

    private static func nonEmptyUTF8(_ data: Data.SubSequence) -> String? {
        guard let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    /// Minimal bounds-checked protobuf wire iterator; stops cleanly on any malformed input.
    private static func parseMessage(_ data: Data.SubSequence, visit: (UInt64, UInt8, Data.SubSequence) -> Void) {
        var i = data.startIndex
        let end = data.endIndex
        while i < end {
            guard let tag = readVarint(data, &i) else { return }
            let field = tag >> 3
            let wire = UInt8(tag & 0x7)
            guard field > 0 else { return }
            switch wire {
            case 0: // varint
                guard readVarint(data, &i) != nil else { return }
            case 1: // 64-bit fixed
                guard end - i >= 8 else { return }
                i += 8
            case 2: // length-delimited
                guard let lenU64 = readVarint(data, &i),
                      lenU64 <= UInt64(end - i) else { return }
                let next = i + Int(lenU64)
                visit(field, wire, data[i..<next])
                i = next
            case 5: // 32-bit fixed
                guard end - i >= 4 else { return }
                i += 4
            default:
                return
            }
        }
    }

    /// Parses Go/SQLite `last_modified_time` strings (`2026-11-29 07:07:55.552543+00:00` or ISO-8601),
    /// rejecting Go's zero time (`0001-01-01 00:00:00+00:00`).
    static func parseTimestamp(_ raw: String, fractional: ISO8601DateFormatter? = nil,
                               plain: ISO8601DateFormatter? = nil) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let iso: String
        if let sp = trimmed.firstIndex(of: " ") {
            iso = String(trimmed[..<sp]) + "T" + String(trimmed[trimmed.index(after: sp)...])
        } else {
            iso = trimmed
        }
        let fracFmt = fractional ?? {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        let plainFmt = plain ?? {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()
        guard let date = fracFmt.date(from: iso) ?? plainFmt.date(from: iso),
              date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    private static func readVarint(_ data: Data.SubSequence, _ i: inout Data.Index) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        let end = data.endIndex
        while i < end {
            let b = data[i]
            i += 1
            if shift == 63 && b > 1 { return nil }
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return value }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }
}
