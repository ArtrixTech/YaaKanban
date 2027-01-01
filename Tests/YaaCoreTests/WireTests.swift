import Foundation
import SQLite3
import Testing
@testable import YaaCore

private func tempPaths() -> Paths {
    // Short base keeps the socket path under the sun_path limit.
    let dir = "/tmp/yaak-\(UUID().uuidString.prefix(8))"
    return Paths(environment: ["YAAK_HOME": dir])
}

@Suite struct WireTests {
    @Test func roundTripWithReply() throws {
        let paths = tempPaths()
        try FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true)
        let server = SocketServer(path: paths.socket.path) { line, reply in
            let req = Wire.decode(WireRequest.self, line)
            let decision: PermissionDecision? = req?.kind == .permission ? .allow : nil
            reply(Wire.encode(WireReply(decision: decision)))
        }
        try server.start()
        defer { server.stop() }

        let env = HookEnvelope(agent: .claudeCode, event: "PermissionRequest", payload: .object(["session_id": .string("s")]))
        let r = UnixSocket.send(Wire.encode(WireRequest(kind: .permission, envelope: env, timeout: 2)),
                                to: paths.socket.path, replyTimeout: 2)
        #expect(r.sent)
        #expect(r.reply.flatMap { Wire.decode(WireReply.self, $0) }?.decision == .allow)
    }

    /// A line cut short (no newline) was spooled by the sender; the server must not handle it too.
    @Test func serverIgnoresUnterminatedLine() throws {
        let paths = tempPaths()
        try FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true)
        let seen = OnceFlag()
        let server = SocketServer(path: paths.socket.path) { _, reply in _ = seen.claim(); reply(nil) }
        try server.start()
        defer { server.stop() }
        #expect(UnixSocket.send(Data("{\"x\":1}".utf8), to: paths.socket.path).sent)
        usleep(100_000)
        #expect(seen.claim()) // handler never ran
    }

    @Test func noListenerFailsFast() {
        let paths = tempPaths()
        let start = Date()
        let r = UnixSocket.send(Data("x\n".utf8), to: paths.socket.path)
        #expect(!r.sent)
        #expect(Date().timeIntervalSince(start) < 0.1)
    }

    /// A listener that accepts but never reads must not hold a hook past its deadline.
    @Test func sendGivesUpAtDeadline() throws {
        let paths = tempPaths()
        try FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true)
        guard var addr = UnixSocket.address(paths.socket.path) else { Issue.record("path too long"); return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd); unlink(paths.socket.path) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0 && listen(fd, 1) == 0)

        let start = Date()
        let r = UnixSocket.send(Data(repeating: 0x61, count: 8 << 20), to: paths.socket.path,
                                deadline: start + 0.05)
        #expect(!r.sent)
        #expect(Date().timeIntervalSince(start) < 0.15)
    }

    /// An agent that keeps stdin open must not hold the hook either.
    @Test func readAllStopsAtDeadlineAndLimit() {
        var p: [Int32] = [0, 0]
        #expect(pipe(&p) == 0)
        defer { close(p[0]); close(p[1]) }
        _ = Data("{\"a\":1}".utf8).withUnsafeBytes { write(p[1], $0.baseAddress!, $0.count) }

        let start = Date()
        let d = UnixSocket.readAll(p[0], deadline: start + 0.05, limit: 1 << 20)
        #expect(d == Data("{\"a\":1}".utf8))
        #expect(Date().timeIntervalSince(start) < 0.15)

        _ = Data(repeating: 0x62, count: 100).withUnsafeBytes { write(p[1], $0.baseAddress!, $0.count) }
        #expect(UnixSocket.readAll(p[0], deadline: Date() + 1, limit: 10).count == 10)
    }

    @Test func spoolDrainsInOrder() throws {
        let paths = tempPaths()
        for i in 0..<3 {
            let env = HookEnvelope(agent: .pi, event: "e\(i)", receivedAt: Date(timeIntervalSince1970: Double(1000 + i)))
            try Wire.spool(WireRequest(kind: .event, envelope: env), paths: paths)
        }
        var drained: [String] = []
        let store = try Store(path: paths.database)
        let files = try store.replaySpool(paths: paths) { drained.append($0.envelope.event) }
        #expect(files?.count == 3)
        try store.save([], replay: files)
        #expect(drained == ["e0", "e1", "e2"])
        #expect(try store.replaySpool(paths: paths) { _ in } == nil)
    }

    @Test func interruptedReplayCommitsHistoryAndActivityOnce() throws {
        let paths = tempPaths()
        defer { try? FileManager.default.removeItem(at: paths.base) }
        for (offset, event) in ["UserPromptSubmit", "Stop"].enumerated() {
            let envelope = HookEnvelope(agent: .claudeCode, event: event,
                                        receivedAt: Date(timeIntervalSince1970: 1000 + Double(offset)),
                                        payload: .object(["session_id": .string("one"), "prompt": .string("hello")]))
            try Wire.spool(WireRequest(kind: .event, envelope: envelope), paths: paths)
        }
        let store = try Store(path: paths.database)
        let files = try Wire.spoolFiles(paths: paths)
        let leftover = try #require(files.first)
        let bytes = try Data(contentsOf: leftover)
        var session: SessionState?
        var rows: [ActivityRow] = []
        let replay = try #require(store.replaySpool(paths: paths) { req in
            for event in Normalizer.normalize(req.envelope) {
                let next = SessionReducer.apply(event, to: session)
                rows += Activity.rows(old: session, new: next, now: event.at)
                session = next
            }
        })
        let finished = try #require(session)
        let batch = [(finished, try Store.encode(finished))]
        let peer = try Store(path: paths.database)
        #expect(try peer.replaySpool(paths: paths) { _ in Issue.record("replayed in flight") } == nil)

        var locker: OpaquePointer?
        try #require(sqlite3_open(paths.database.path, &locker) == SQLITE_OK)
        defer { sqlite3_close(locker) }
        try #require(sqlite3_exec(locker, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        #expect(throws: Store.StoreError.self) { try store.save(batch, replay: replay, activity: rows) }
        #expect(try Wire.spoolFiles(paths: paths) == files)
        try #require(sqlite3_exec(locker, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        let fail = "CREATE TRIGGER stop_activity BEFORE INSERT ON activity BEGIN SELECT RAISE(ABORT,'busy'); END"
        try #require(sqlite3_exec(locker, fail, nil, nil, nil) == SQLITE_OK)
        #expect(throws: Store.StoreError.self) { try store.save(batch, replay: replay, activity: rows) }
        #expect(try peer.loadAll().isEmpty)
        #expect(try Wire.spoolFiles(paths: paths) == files)
        try #require(sqlite3_exec(locker, "DROP TRIGGER stop_activity", nil, nil, nil) == SQLITE_OK)
        try store.save(batch, replay: replay, activity: rows)
        #expect(try Wire.spoolFiles(paths: paths).isEmpty)

        // Simulate a crash after commit but before unlinking the first hook.
        try bytes.write(to: leftover)
        let reopened = try Store(path: paths.database)
        #expect(try reopened.replaySpool(paths: paths) { _ in Issue.record("repeated after commit") } == nil)
        #expect(try Wire.spoolFiles(paths: paths).isEmpty)
        #expect(try reopened.loadAll().first?.turns.map(\.prompt) == ["hello"])
        #expect(reopened.activity(from: .distantPast, to: .distantFuture).filter { $0.kind == .turn }.count == 1)
    }

    @Test func storeSaveLoadPurge() throws {
        let paths = tempPaths()
        let store = try Store(path: paths.database)
        var s = SessionState(agent: .codex, sessionId: "x", at: Date(timeIntervalSince1970: 0))
        s.tools = [ToolCall(id: "1", name: "Bash", summary: "ls", input: "{}", output: "out", isError: false, startedAt: s.startedAt)]
        try store.save(s)
        #expect(try store.loadAll() == [s])
        var snapshot = try #require(store.loadAll().first)
        let cutoff = s.lastEventAt.addingTimeInterval(Store.detailRetention)
        #expect(!Store.purgeDetails(&snapshot, now: cutoff))
        #expect(snapshot.tools.first?.output == "out")
        if Store.purgeDetails(&snapshot, now: cutoff.addingTimeInterval(1)) { try store.save(snapshot) }
        let purged = try #require(Store(path: paths.database).loadAll().first)
        #expect(purged.tools[0].input.isEmpty)
        #expect(purged.tools[0].summary == "ls")
        #expect(purged.tools[0].output == nil)
    }

    @Test func storeSavesEncodedBatch() throws {
        let store = try Store(path: tempPaths().database)
        let a = SessionState(agent: .codex, sessionId: "a", at: Date(timeIntervalSince1970: 0))
        var b = SessionState(agent: .claudeCode, sessionId: "b", at: Date(timeIntervalSince1970: 10))
        try store.save([(a, Store.encode(a)), (b, Store.encode(b))])
        b.customName = "renamed"
        try store.save([(b, Store.encode(b))])
        #expect(try store.loadAll() == [b, a])
        try store.save([])
        #expect(try store.loadAll().count == 2)
    }
}
