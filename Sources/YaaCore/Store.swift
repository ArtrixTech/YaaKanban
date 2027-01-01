import Darwin
import Foundation
import SQLite3

/// SQLite history. Each session is stored as a JSON snapshot keyed by `SessionState.id`.
public final class Store {
    private var db: OpaquePointer?
    /// Full tool input/output is dropped from sessions older than this.
    public static let detailRetention: TimeInterval = 30 * 24 * 3600

    public init(path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(path.path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw StoreError.open
        }
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS sessions (
              id TEXT PRIMARY KEY,
              agent TEXT NOT NULL,
              status TEXT NOT NULL,
              last_event_at REAL NOT NULL,
              slim INTEGER NOT NULL DEFAULT 0,
              json BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS sessions_last ON sessions(last_event_at);
            CREATE TABLE IF NOT EXISTS activity (
              at REAL NOT NULL,
              session TEXT NOT NULL,
              kind TEXT NOT NULL,
              value REAL NOT NULL DEFAULT 0,
              text TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS activity_at ON activity(at);
            CREATE INDEX IF NOT EXISTS activity_lane ON activity(kind, session, at);
            -- Covers `awayEnd`, which the panel asks on most redraws: without it every absence row
            -- is a random read of the table, many of them misses.
            CREATE INDEX IF NOT EXISTS activity_kind_at ON activity(kind, at, value);
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value REAL NOT NULL);
            """)
    }

    deinit { sqlite3_close(db) }

    /// A second connection to a history another `Store` has opened, for reading only: a reader on
    /// another thread (WAL lets it read while the main connection writes, seeing what was committed).
    public init(readingFrom path: URL) throws {
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw StoreError.open
        }
    }

    public enum StoreError: Error { case open, sql(String) }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            defer { sqlite3_free(err) }
            throw StoreError.sql(err.map { String(cString: $0) } ?? "?")
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// What goes to disk: the Wave JWT is a live credential, so it is dropped once it is no
    /// longer needed to resume the session (see `SessionState.dropsWaveToken`).
    public static func persistable(_ s: SessionState, now: Date = Date()) -> SessionState {
        guard s.terminal?.waveJWT != nil, s.dropsWaveToken(now: now) else { return s }
        var out = s
        out.terminal?.waveJWT = nil
        return out
    }

    public func save(_ s: SessionState) throws {
        try save(s, json: Self.encode(s))
    }

    public static func encode(_ s: SessionState) throws -> Data {
        try JSONEncoder().encode(persistable(s))
    }

    private func transaction(_ write: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try write()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func check(_ result: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        guard result == expected else { throw StoreError.sql(String(cString: sqlite3_errmsg(db))) }
    }

    private func write(_ sql: String, bind: (OpaquePointer?) throws -> Void) throws {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        defer { sqlite3_finalize(stmt) }
        try bind(stmt)
        try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
    }

    private func save(_ s: SessionState, json data: Data) throws {
        let sql = "INSERT OR REPLACE INTO sessions (id, agent, status, last_event_at, slim, json) VALUES (?,?,?,?,0,?)"
        try write(sql) { stmt in
            try check(sqlite3_bind_text(stmt, 1, s.id, -1, Self.transient))
            try check(sqlite3_bind_text(stmt, 2, s.agent.rawValue, -1, Self.transient))
            try check(sqlite3_bind_text(stmt, 3, s.status.rawValue, -1, Self.transient))
            try check(sqlite3_bind_double(stmt, 4, s.lastEventAt.timeIntervalSince1970))
            try check(data.withUnsafeBytes { sqlite3_bind_blob64(stmt, 5, $0.baseAddress, UInt64(data.count), Self.transient) })
        }
    }

    /// The directory lock serializes readers through commit. Hook writers never take it.
    public final class Replay {
        fileprivate var files: [URL] = []
        public var count: Int { files.count }
        private var directory: Int32

        fileprivate init?(paths: Paths) throws {
            directory = open(paths.spool.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if directory < 0 {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if flock(directory, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                release()
                if code == EWOULDBLOCK { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }

        fileprivate func release() {
            if directory >= 0 { close(directory); directory = -1 }
        }

        deinit { release() }
    }

    /// The receipt survives a crash between SQLite commit and unlink. Only delete
    /// files found in this spool, never a path constructed from the database.
    public func replaySpool(paths: Paths, _ handle: (WireRequest) -> Void) throws -> Replay? {
        guard let replay = try Replay(paths: paths) else { return nil }
        let files = try Wire.spoolFiles(paths: paths)
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, "SELECT key FROM meta WHERE key GLOB 'spool:*'", -1, &stmt, nil))
        defer { sqlite3_finalize(stmt) }
        var committed = Set<String>()
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            committed.insert(String(cString: sqlite3_column_text(stmt, 0)))
            result = sqlite3_step(stmt)
        }
        try check(result, expecting: SQLITE_DONE)
        var obsolete = committed
        let pending = files.filter { file in
            let key = "spool:" + file.lastPathComponent
            guard committed.contains(key) else { return true }
            do { try FileManager.default.removeItem(at: file) }
            catch { obsolete.remove(key) }
            return false
        }
        if !obsolete.isEmpty {
            try? transaction { for key in obsolete { deleteMeta(key) } }
        }
        replay.files = Wire.readSpool(pending, handle)
        return replay.files.isEmpty ? nil : replay
    }

    public func save(_ batch: [(SessionState, Data)], replay: Replay? = nil, activity: [ActivityRow] = [],
                     meta: [String: Double] = [:]) throws {
        guard !batch.isEmpty || replay != nil || !activity.isEmpty || !meta.isEmpty else { return }
        try transaction {
            for (s, data) in batch { try save(s, json: data) }
            try insert(activity, meta: meta)
            for file in replay?.files ?? [] { try writeMeta("spool:" + file.lastPathComponent, 1) }
        }
        for file in replay?.files ?? [] { try? FileManager.default.removeItem(at: file) }
        replay?.release()
    }

    public func loadAll() throws -> [SessionState] {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, "SELECT json FROM sessions ORDER BY last_event_at DESC", -1, &stmt, nil))
        defer { sqlite3_finalize(stmt) }
        var out: [SessionState] = []
        let dec = JSONDecoder()
        while true {
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return out }
            try check(result, expecting: SQLITE_ROW)
            guard let p = sqlite3_column_blob(stmt, 0) else { continue }
            let data = Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 0)))
            if let s = try? dec.decode(SessionState.self, from: data) { out.append(s) }
        }
    }

    /// Activity stays so past days keep their numbers.
    public func delete(id: String) throws {
        try write("DELETE FROM sessions WHERE id = ?") { st in
            try check(sqlite3_bind_text(st, 1, id, -1, Self.transient))
        }
    }

    // MARK: Activity

    /// Efficiency rows are kept this long (two weeks are compared, with room to look back).
    public static let activityRetention: TimeInterval = 90 * 24 * 3600

    private func run(_ sql: String, bind: (OpaquePointer?) -> Void) {
        query(sql, bind: bind) { _ in }
    }

    private func query(_ sql: String, bind: (OpaquePointer?) -> Void, row: (OpaquePointer?) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }

    public func record(_ rows: [ActivityRow], meta: [String: Double] = [:]) {
        guard !rows.isEmpty || !meta.isEmpty else { return }
        try? transaction { try insert(rows, meta: meta) }
    }

    private func insert(_ rows: [ActivityRow], meta: [String: Double]) throws {
        for (key, value) in meta { try writeMeta(key, value) }
        for r in rows {
            try write("INSERT INTO activity (at, session, kind, value, text) VALUES (?,?,?,?,?)") { st in
                try check(sqlite3_bind_double(st, 1, r.at.timeIntervalSince1970))
                try check(sqlite3_bind_text(st, 2, r.session, -1, Self.transient))
                try check(sqlite3_bind_text(st, 3, r.kind.rawValue, -1, Self.transient))
                try check(sqlite3_bind_double(st, 4, r.value))
                try check(sqlite3_bind_text(st, 5, r.text, -1, Self.transient))
            }
        }
    }

    /// Rows from `start` until `end`, and away rows that began earlier but reach into the range,
    /// or into the wait of a reply in it (a wait can start before the range).
    public func activity(from start: Date, to end: Date) -> [ActivityRow] {
        var out: [ActivityRow] = []
        let sql = """
            SELECT at, session, kind, value, text FROM activity
            WHERE at < ?2 AND (at >= ?1 OR (kind = 'away' AND at + value > MIN(?1, COALESCE(
                (SELECT MIN(at - value) FROM activity WHERE kind = 'reply' AND at >= ?1 AND at < ?2), ?1))))
            ORDER BY at
            """
        query(sql, bind: { st in
            sqlite3_bind_double(st, 1, start.timeIntervalSince1970)
            sqlite3_bind_double(st, 2, end.timeIntervalSince1970)
        }) { st in
            guard let kind = ActivityRow.Kind(rawValue: String(cString: sqlite3_column_text(st, 2))) else { return }
            out.append(ActivityRow(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 0)),
                                   session: String(cString: sqlite3_column_text(st, 1)), kind: kind,
                                   value: sqlite3_column_double(st, 3), text: String(cString: sqlite3_column_text(st, 4))))
        }
        return out
    }

    /// One session's lane and reply rows, oldest first (its detail page's timeline).
    public func activity(session: String) -> [ActivityRow] {
        var out: [ActivityRow] = []
        let sql = """
            SELECT at, session, kind, value, text FROM activity
            WHERE kind IN ('lane', 'reply') AND session = ?1 ORDER BY at, rowid
            """
        query(sql, bind: { st in sqlite3_bind_text(st, 1, session, -1, Self.transient) }) { st in
            guard let kind = ActivityRow.Kind(rawValue: String(cString: sqlite3_column_text(st, 2))) else { return }
            out.append(ActivityRow(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 0)),
                                   session: String(cString: sqlite3_column_text(st, 1)), kind: kind,
                                   value: sqlite3_column_double(st, 3), text: String(cString: sqlite3_column_text(st, 4))))
        }
        return out
    }

    /// Each session's last lane row before ?1, as `last.r`: its rowid. Looked up once per session
    /// from the index, not once per lane row: tested against every lane row in the table, this
    /// took ~25 ms on a 33k-row history, run on the main thread while the panel's figures drew.
    private static let lastLaneRows = """
        (SELECT (SELECT rowid FROM activity b WHERE b.kind = 'lane' AND b.session = s.session AND b.at < ?1
                 ORDER BY b.at DESC, b.rowid DESC LIMIT 1) AS r
         FROM (SELECT DISTINCT session FROM activity WHERE kind = 'lane') s) last
        """

    /// Each session's last recorded lane before `date` (sessions that had left the lanes omitted).
    public func lanes(before date: Date = .distantFuture) -> [String: Lane] {
        var out: [String: Lane] = [:]
        // Ties on `at` resolve to the later insert.
        let sql = """
            SELECT a.session, a.text FROM \(Self.lastLaneRows) JOIN activity a ON a.rowid = last.r
            """
        query(sql, bind: { sqlite3_bind_double($0, 1, min(date.timeIntervalSince1970, 1e12)) }) { st in
            if let lane = Lane(rawValue: String(cString: sqlite3_column_text(st, 1))) {
                out[String(cString: sqlite3_column_text(st, 0))] = lane
            }
        }
        return out
    }

    /// Sessions whose last lane row before `date` holds them for background work, and since when.
    public func held(before date: Date) -> [String: Date] {
        var out: [String: Date] = [:]
        let sql = """
            SELECT a.session, a.at, a.value, a.text FROM \(Self.lastLaneRows) JOIN activity a ON a.rowid = last.r
            """
        query(sql, bind: { sqlite3_bind_double($0, 1, min(date.timeIntervalSince1970, 1e12)) }) { st in
            let id = String(cString: sqlite3_column_text(st, 0))
            let row = ActivityRow(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)), session: id, kind: .lane,
                                  value: sqlite3_column_double(st, 2), text: String(cString: sqlite3_column_text(st, 3)))
            if let since = row.heldSince { out[id] = since }
        }
        return out
    }

    /// Where a recorded absence that began before `date` and reaches past it ends.
    public func awayEnd(across date: Date) -> Date? {
        var t: Date?
        query("SELECT max(at + value) FROM activity WHERE kind = 'away' AND at < ?1 AND at + value > ?1",
              bind: { sqlite3_bind_double($0, 1, date.timeIntervalSince1970) }) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { t = Date(timeIntervalSince1970: sqlite3_column_double($0, 0)) }
        }
        return t
    }

    /// When the oldest recorded row was written.
    public func firstActivity() -> Date? {
        var t: Date?
        query("SELECT min(at) FROM activity", bind: { _ in }) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { t = Date(timeIntervalSince1970: sqlite3_column_double($0, 0)) }
        }
        return t
    }

    public func purgeActivity(now: Date = Date()) {
        run("DELETE FROM activity WHERE at < ?") {
            sqlite3_bind_double($0, 1, now.addingTimeInterval(-Self.activityRetention).timeIntervalSince1970)
        }
    }

    public func deleteMeta(_ key: String) {
        run("DELETE FROM meta WHERE key = ?") { sqlite3_bind_text($0, 1, key, -1, Self.transient) }
    }

    /// Small named values that outlive a launch (the last heartbeat).
    public func meta(_ key: String) -> Double? {
        var v: Double?
        query("SELECT value FROM meta WHERE key = ?", bind: { sqlite3_bind_text($0, 1, key, -1, Self.transient) }) {
            v = sqlite3_column_double($0, 0)
        }
        return v
    }

    public func setMeta(_ key: String, _ value: Double) {
        try? writeMeta(key, value)
    }

    private func writeMeta(_ key: String, _ value: Double) throws {
        try write("INSERT OR REPLACE INTO meta (key, value) VALUES (?,?)") { st in
            try check(sqlite3_bind_text(st, 1, key, -1, Self.transient))
            try check(sqlite3_bind_double(st, 2, value))
        }
    }

    /// Apply retention to the snapshot being loaded, retaining tool metadata.
    public static func purgeDetails(_ session: inout SessionState, now: Date) -> Bool {
        guard now.timeIntervalSince(session.lastEventAt) > detailRetention,
              session.tools.contains(where: { !$0.input.isEmpty || $0.output != nil }) else { return false }
        for i in session.tools.indices {
            session.tools[i].input = ""
            session.tools[i].output = nil
        }
        return true
    }
}
