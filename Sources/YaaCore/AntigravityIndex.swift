import Foundation
import SQLite3

/// Metadata read from Antigravity's local `conversation_summaries.db`.
public struct AntigravitySummary: Equatable, Sendable {
    public var title: String?
    public var parentId: String?
    public var status: String?
    public var notFullyIdle: Bool
    public var killed: Bool

    public init(title: String? = nil, parentId: String? = nil, status: String? = nil,
                notFullyIdle: Bool = false, killed: Bool = false) {
        self.title = title
        self.parentId = parentId
        self.status = status
        self.notFullyIdle = notFullyIdle
        self.killed = killed
    }

    /// True while Antigravity reports active work (planner running, or turn idle while waiting on
    /// background commands, subagents, workflows, or timers). Mirrors Antigravity's own `notFullyIdle`.
    public var isBackgroundWorking: Bool { !killed && notFullyIdle }
}

/// Read-only, mtime-cached lookup over Antigravity's local `conversation_summaries.db`
/// (`~/.gemini/antigravity`, `~/.gemini/antigravity-cli`, `~/.gemini/antigravity-ide`).
/// Supplies real conversation titles, subagent parent links, and background-work (`not_fully_idle`) state.
public final class AntigravityIndex {
    /// Synthetic background task id used to hold a stopped Antigravity turn while `not_fully_idle == 1`.
    public static let backgroundTaskId = "antigravity:background"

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

    /// Walks `parent_conversation_id` links up to the root top-level conversation UUID, or `nil`
    /// if `session` is itself top-level (or unknown).
    public func rootParentId(for session: SessionState, home: URL = Paths.home()) -> String? {
        rootParentId(of: session.sessionId, in: Self.dbURL(for: session, home: home))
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

        let fullSQL = "SELECT conversation_id, title, parent_conversation_id, status, not_fully_idle, killed FROM conversation_summaries;"
        let legacySQL = "SELECT conversation_id, title, parent_conversation_id FROM conversation_summaries;"
        var stmt: OpaquePointer?
        var hasStatusCols = true
        if sqlite3_prepare_v2(db, fullSQL, -1, &stmt, nil) != SQLITE_OK {
            hasStatusCols = false
            guard sqlite3_prepare_v2(db, legacySQL, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        }
        defer { sqlite3_finalize(stmt) }

        var out: [String: AntigravitySummary] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cId = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: cId)
            guard !id.isEmpty else { continue }
            let rawTitle = sqlite3_column_text(stmt, 1).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let rawParent = sqlite3_column_text(stmt, 2).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let rawStatus = hasStatusCols ? sqlite3_column_text(stmt, 3).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } : nil
            let notFullyIdle = hasStatusCols && sqlite3_column_int(stmt, 4) != 0
            let killed = hasStatusCols && sqlite3_column_int(stmt, 5) != 0
            out[id] = AntigravitySummary(
                title: (rawTitle?.isEmpty == false) ? rawTitle : nil,
                parentId: (rawParent?.isEmpty == false) ? rawParent : nil,
                status: (rawStatus?.isEmpty == false) ? rawStatus : nil,
                notFullyIdle: notFullyIdle,
                killed: killed
            )
        }
        return out
    }
}
