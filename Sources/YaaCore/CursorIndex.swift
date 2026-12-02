import Foundation
import SQLite3

/// Metadata read from Cursor's local `globalStorage/state.vscdb` (`cursorDiskKV` table).
public struct CursorSummary: Equatable, Sendable {
    public var title: String?
    public var status: String?
    public var contextTokensUsed: Int?
    public var contextTokenLimit: Int?
    public var workspacePath: String?

    public init(title: String? = nil, status: String? = nil,
                contextTokensUsed: Int? = nil, contextTokenLimit: Int? = nil,
                workspacePath: String? = nil) {
        self.title = title
        self.status = status
        self.contextTokensUsed = contextTokensUsed
        self.contextTokenLimit = contextTokenLimit
        self.workspacePath = workspacePath
    }
}

/// Read-only, stamp-cached lookup of Cursor conversation metadata from `state.vscdb`, plus
/// reconciliation for `move_agent_to_root` workspace migrations that split one chat across two IDs.
///
/// `state.vscdb` routinely grows past 1 GB, so lookups always query individual primary keys
/// (`composerData:<id>`) rather than scanning the table, and callers should invoke `summaries`
/// off the main thread.
public final class CursorIndex: @unchecked Sendable {
    private struct Stamp: Equatable {
        var dbMtime: Date
        var walMtime: Date?
        var walSize: Int?

        func isAtLeastAsNew(as other: Stamp) -> Bool {
            if dbMtime != other.dbMtime { return dbMtime > other.dbMtime }
            switch (walMtime, other.walMtime) {
            case let (a?, b?) where a != b: return a > b
            case (nil, .some): return false
            case (.some, nil): return true
            default: return (walSize ?? 0) >= (other.walSize ?? 0)
            }
        }
    }

    private struct Cache {
        var stamp: Stamp
        /// Nil value records a negative lookup at this stamp so unchanged DBs are not re-queried.
        var entries: [String: CursorSummary?]
    }

    private let lock = NSLock()
    private var caches: [String: Cache] = [:]

    public init() {}

    /// Default path to Cursor's global state SQLite database on macOS.
    public static func dbURL(home: URL = Paths.home()) -> URL {
        home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    }

    /// Reads summaries for `sessionIds`, reusing cached entries while the DB and WAL are unchanged.
    public func summaries(for sessionIds: [String], home: URL = Paths.home()) -> [String: CursorSummary] {
        summaries(for: sessionIds, in: Self.dbURL(home: home))
    }

    public func summaries(for sessionIds: [String], in dbURL: URL) -> [String: CursorSummary] {
        let unique = Array(Set(sessionIds.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return [:] }
        let key = dbURL.path
        guard let stamp = Self.fileStamp(for: dbURL) else {
            lock.withLock { _ = caches.removeValue(forKey: key) }
            return [:]
        }

        var missing: [String] = []
        let cachedHit: [String: CursorSummary]? = lock.withLock {
            if let hit = caches[key], hit.stamp == stamp {
                let uncached = unique.filter { hit.entries[$0] == nil }
                if uncached.isEmpty {
                    var out: [String: CursorSummary] = [:]
                    for id in unique {
                        if let entry = hit.entries[id], let summary = entry { out[id] = summary }
                    }
                    return out
                }
                missing = uncached
                return nil
            }
            missing = unique
            return nil
        }
        if let cachedHit { return cachedHit }

        guard let loaded = Self.readDB(sessionIds: missing, at: dbURL) else {
            // Transient SQLite failure (e.g. SQLITE_BUSY): return stale cache without poisoning stamp.
            return lock.withLock {
                guard let hit = caches[key] else { return [:] }
                var out: [String: CursorSummary] = [:]
                for id in unique {
                    if let entry = hit.entries[id], let summary = entry { out[id] = summary }
                }
                return out
            }
        }

        return lock.withLock {
            // Avoid clobbering a newer stamp cached concurrently on another thread.
            if let hit = caches[key], !stamp.isAtLeastAsNew(as: hit.stamp) {
                var out: [String: CursorSummary] = [:]
                for id in unique {
                    if let entry = hit.entries[id], let summary = entry { out[id] = summary }
                    else if let summary = loaded[id] { out[id] = summary }
                }
                return out
            }
            var entries: [String: CursorSummary?] = (caches[key]?.stamp == stamp) ? caches[key]!.entries : [:]
            for id in missing {
                entries[id] = .some(loaded[id])
            }
            caches[key] = Cache(stamp: stamp, entries: entries)
            var out: [String: CursorSummary] = [:]
            for id in unique {
                if let entry = entries[id], let summary = entry { out[id] = summary }
            }
            return out
        }
    }

    /// Queries single `composerData:<id>` rows from `cursorDiskKV` using one JSON parse per row.
    /// Returns `nil` only on transient SQLite errors (open/prepare/`SQLITE_BUSY`/`SQLITE_LOCKED`)
    /// so malformed/non-JSON rows never poison the batch or cache stamp.
    public static func readDB(sessionIds: [String], at url: URL) -> [String: CursorSummary]? {
        guard !sessionIds.isEmpty else { return [:] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let sql = """
            SELECT json_extract(
                CAST(value AS TEXT),
                '$.name',
                '$.status',
                '$.contextTokensUsed',
                '$.contextTokenLimit',
                '$.workspaceIdentifier.uri.fsPath'
            )
            FROM cursorDiskKV
            WHERE key = ? AND json_valid(CAST(value AS TEXT));
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var out: [String: CursorSummary] = [:]
        for sid in sessionIds {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            let kvKey = "composerData:\(sid)"
            guard sqlite3_bind_text(stmt, 1, kvKey, -1, transient) == SQLITE_OK else { continue }
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard sqlite3_column_type(stmt, 0) != SQLITE_NULL,
                      let raw = sqlite3_column_text(stmt, 0),
                      let parsed = JSONValue.parse(Data(String(cString: raw).utf8)),
                      let arr = parsed.array, arr.count >= 5 else { continue }
                let summary = CursorSummary(
                    title: TranscriptPeek.clip(arr[0].string),
                    status: cleanString(arr[1]),
                    contextTokensUsed: safeInt(arr[2]),
                    contextTokenLimit: safeInt(arr[3]),
                    workspacePath: cleanString(arr[4])
                )
                if summary != CursorSummary() { out[sid] = summary }
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                return nil
            }
        }
        return out
    }

    // MARK: Workspace migration (`move_agent_to_root`)

    /// True when a Cursor tool call moved the chat to a workspace root (which replaces its
    /// `conversation_id` with a fresh session in the target workspace).
    public static func isMoveToRootTool(_ name: String) -> Bool {
        name == "move_agent_to_root" || name.hasSuffix(":move_agent_to_root")
    }

    /// Finds live, unpinned Cursor sessions superseded by a `move_agent_to_root` migration into a
    /// newly created Cursor session (e.g. `empty-window` -> workspace root).
    public static func migratedPredecessors(among sessions: [SessionState],
                                            pinned: Set<String> = []) -> [(oldId: String, replacedAt: Date)] {
        let liveCursor = sessions
            .filter { $0.agent == .cursor && $0.dismissedAt == nil && $0.parentId == nil }
            .sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
        guard liveCursor.count >= 2 else { return [] }

        // First collect eligible migrated predecessors so two aborted sessions cannot mutually dismiss.
        var candidates: [(session: SessionState, moveAt: Date)] = []
        for old in liveCursor {
            guard !pinned.contains(old.id),
                  old.status == .idle || old.status == .ended,
                  old.turns.last?.interrupted == true || old.status == .ended,
                  let moveIdx = old.tools.lastIndex(where: { isMoveToRootTool($0.name) })
            else { continue }

            let moveAt = old.tools[moveIdx].startedAt
            // Respect explicit user restore after the migration occurred.
            if let restored = old.restoredAt, restored >= moveAt { continue }
            // No non-migration tool after the migration index and no new turn started after it.
            let laterTools = old.tools[(moveIdx + 1)...].contains { !isMoveToRootTool($0.name) }
            let laterTurns = old.turns.contains { $0.startedAt > moveAt }
            guard !laterTools, !laterTurns else { continue }
            candidates.append((old, moveAt))
        }
        guard !candidates.isEmpty else { return [] }
        let candidateIds = Set(candidates.map(\.session.id))

        var out: [(oldId: String, replacedAt: Date)] = []
        for (old, moveAt) in candidates {
            let oldTitle = old.peek?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let oldHasTitle = oldTitle.map { !$0.isEmpty } ?? false

            let eligible = liveCursor.filter { newer in
                guard newer.id != old.id, !candidateIds.contains(newer.id),
                      newer.startedAt > old.startedAt else { return false }
                let delta = newer.startedAt.timeIntervalSince(moveAt)
                return delta >= -5 && delta <= 60
            }

            // Prefer an exact title match when both titles are known; otherwise fall back only
            // to Cursor's empty-prompt resume turn in a different workspace so unrelated chats
            // whose titles haven't loaded yet are never falsely matched.
            let titleMatch = eligible.first { newer in
                guard oldHasTitle,
                      let nt = newer.peek?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !nt.isEmpty else { return false }
                return nt == oldTitle
            }
            let fallbackMatch = eligible.first { newer in
                let nt = newer.peek?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let newHasTitle = nt.map { !$0.isEmpty } ?? false
                if oldHasTitle && newHasTitle { return false }
                return newer.cwd != old.cwd && newer.turns.first?.prompt.isEmpty == true
            }
            if let replacement = titleMatch ?? fallbackMatch {
                out.append((oldId: old.id, replacedAt: replacement.startedAt))
            }
        }
        return out
    }

    // MARK: Helpers

    private static func fileStamp(for dbURL: URL) -> Stamp? {
        guard let dbMtime = dbURL.currentModificationDate else { return nil }
        var wal = URL(fileURLWithPath: dbURL.path + "-wal")
        wal.removeAllCachedResourceValues()
        let rv = try? wal.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return Stamp(dbMtime: dbMtime, walMtime: rv?.contentModificationDate, walSize: rv?.fileSize)
    }

    private static func cleanString(_ v: JSONValue) -> String? {
        guard let s = v.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func safeInt(_ v: JSONValue) -> Int? {
        guard let n = v.number, n.isFinite, n >= Double(Int.min), n < Double(Int.max) else { return nil }
        return Int(n)
    }
}
