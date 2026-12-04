import Darwin
import Foundation
import Testing
@testable import YaaCore

@Suite struct DeepSeekIndexTests {
    private let t0 = Date(timeIntervalSince1970: 1_796_372_000)

    private func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-dsh-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func parsesSessionProjectionCache() throws {
        let json = """
        {
          "version": 7,
          "record": {
            "identity": { "cwd": "/Users/artrix/GitHub", "createdAt": 1796300000000 },
            "rows": {
              "title": { "ver": 1, "seq": 202, "val": "复盘pi对话与othtok项目问题" },
              "turnBoundary": { "ver": 2, "seq": 202, "val": { "openTurnStartSeq": 16, "lastTurn": 1 } },
              "turnOutline": {
                "ver": 2,
                "seq": 202,
                "val": {
                  "turns": [{ "turn": 1, "seq": 16, "prompt": "你看下pi的这个对话", "response": "" }],
                  "draft": "数据齐了，最后核对代码。"
                }
              },
              "tokenUsage": {
                "ver": 2,
                "seq": 202,
                "val": {
                  "totals": { "uncachedInputTokens": 228089, "outputTokens": 9477, "cacheReadTokens": 597760, "cacheWriteTokens": 120 }
                }
              },
              "contextPressure": {
                "ver": 5,
                "seq": 202,
                "val": { "surfaceTokens": 40819, "contextWindow": 1048576, "pressureTokens": 65942 }
              },
              "userQuestions": {
                "ver": 2,
                "seq": 202,
                "val": { "questions": { "active": [{"callId": "c1"}], "settled": [] } }
              }
            }
          }
        }
        """
        let s = try #require(DeepSeekIndex.parse(Data(json.utf8)))
        #expect(s.title == "复盘pi对话与othtok项目问题")
        #expect(s.lastPrompt == "你看下pi的这个对话")
        #expect(s.lastReply == "数据齐了，最后核对代码。")
        #expect(s.turnOpen == true)
        #expect(s.inputTokens == 228089)
        #expect(s.outputTokens == 9477)
        #expect(s.cacheReadTokens == 597760)
        #expect(s.cacheWriteTokens == 120)
        #expect(s.totalTokens == 228089 + 9477 + 597760 + 120)
        #expect(s.contextUsed == 65942)
        #expect(s.contextWindow == 1048576)
        #expect(s.hasActiveQuestion == true)
        #expect(s.cwd == "/Users/artrix/GitHub")
        #expect(s.createdAt == Date(timeIntervalSince1970: 1_796_300_000))
    }

    @Test func indexCachesByFileStampAndRejectsUnsafeIds() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sid = "session-abc"
        let file = dir.appendingPathComponent("\(sid).json")
        try #"{"record":{"rows":{"title":{"val":"First title"}}}}"#.write(to: file, atomically: true, encoding: .utf8)

        let idx = DeepSeekIndex()
        let first = idx.summaries(for: [sid, "../escape", "a/b"], in: dir)
        #expect(first.keys.sorted() == [sid])
        #expect(first[sid]?.title == "First title")
        #expect(first[sid]?.modifiedAt != nil)

        // Updated file with different size invalidates stamp and returns new title.
        try #"{"record":{"rows":{"title":{"val":"Updated longer title"}}}}"#.write(to: file, atomically: true, encoding: .utf8)
        let second = idx.summaries(for: [sid], in: dir)
        #expect(second[sid]?.title == "Updated longer title")
    }

    @Test func runtimeSelectsAliveWebInstanceAndOrigins() throws {
        let h = try tempDir()
        defer { try? FileManager.default.removeItem(at: h) }
        let rtDir = h.appendingPathComponent(".dsh/yaakanban")
        try FileManager.default.createDirectory(at: rtDir, withIntermediateDirectories: true)
        let payload = """
        {
          "instances": {
            "100": { "pid": 100, "profile": "web", "webUrl": "http://127.0.0.1:3080/", "authenticatedUrl": "http://127.0.0.1:3080/?token=abc", "updatedAt": 10 },
            "200": { "pid": 200, "profile": "web", "webUrl": "http://127.0.0.1:3090/", "authenticatedUrl": "http://127.0.0.1:3090/?token=def", "updatedAt": 20 },
            "300": { "pid": 300, "profile": "web", "webUrl": "file:///etc/passwd", "updatedAt": 30 }
          }
        }
        """
        try payload.write(to: DeepSeekRuntime.runtimeURL(home: h), atomically: true, encoding: .utf8)

        let alive: (Int32) -> Bool = { $0 == 100 || $0 == 200 }
        let exact = DeepSeekRuntime.instance(forPid: 100, home: h, isAlive: alive)
        #expect(exact?.pid == 100)
        #expect(exact?.openURL?.absoluteString == "http://127.0.0.1:3080/?token=abc")

        let latest = DeepSeekRuntime.instance(forPid: 999, home: h, isAlive: alive)
        #expect(latest?.pid == 200)
        #expect(DeepSeekRuntime.hasLiveWebServer(home: h, isAlive: alive))
        #expect(!DeepSeekRuntime.hasLiveWebServer(home: h, isAlive: { _ in false }))

        let evil = DeepSeekRuntimeInstance(pid: 300, profile: "web", webUrl: "file:///etc/passwd")
        #expect(evil.openURL == nil)
        let hostless = DeepSeekRuntimeInstance(pid: 301, profile: "web", webUrl: "http:///no-host")
        #expect(hostless.openURL == nil)
        let fallback = DeepSeekRuntimeInstance(pid: 302, profile: "web", webUrl: "http://127.0.0.1:3080/", authenticatedUrl: "javascript:alert(1)")
        #expect(fallback.openURL?.absoluteString == "http://127.0.0.1:3080/")

        #expect(DeepSeekRuntime.matchingOrigins(for: "http://127.0.0.1:3080/") == ["http://127.0.0.1:3080", "http://localhost:3080"])
        #expect(DeepSeekRuntime.matchingOrigins(for: "http://localhost:3080") == ["http://localhost:3080", "http://127.0.0.1:3080", "http://[::1]:3080"])
        #expect(DeepSeekRuntime.matchingOrigins(for: "http://[::1]:3080/") == ["http://[::1]:3080", "http://localhost:3080", "http://127.0.0.1:3080"])
    }

    @Test func deepseekNativeSchemaNormalizesEventsAndInteractiveTools() throws {
        func env(_ event: String, _ payload: [String: JSONValue], at: Date? = nil) -> HookEnvelope {
            HookEnvelope(agent: .deepseek, event: event, receivedAt: at ?? t0, agentPid: 700, cwd: "/repo",
                         payload: .object(payload))
        }

        var s: SessionState?
        for e in Normalizer.normalize(env("prompt", ["session_id": .string("s1"), "prompt": .string("Do work")])) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.status == .running)
        #expect(s?.turns.last?.prompt == "Do work")

        // Live assistant reply preview & usage delta.
        for e in Normalizer.normalize(env("reply", ["session_id": .string("s1"), "message": .string("Checking files now.")], at: t0.addingTimeInterval(2))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.lastReply == "Checking files now.")
        for e in Normalizer.normalize(env("usage", ["session_id": .string("s1"), "input": .number(1000), "output": .number(250), "cache_read": .number(5000)], at: t0.addingTimeInterval(3))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.usage?.input == 1000)
        #expect(s?.usage?.output == 250)
        #expect(s?.usage?.cacheRead == 5000)
        #expect(s?.usage?.context == 6000)

        // Title event updates session title.
        for e in Normalizer.normalize(env("title", ["session_id": .string("s1"), "title": .string("Real dsh title")], at: t0.addingTimeInterval(4))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.title == "Real dsh title")

        // exit_plan_mode enters needsInput with plan heading and never triggers stuck.
        let planInput: JSONValue = .object(["plan": .string("# OthTok Execution Plan\n\nStep 1")])
        for e in Normalizer.normalize(env("tool_start", ["session_id": .string("s1"), "id": .string("call-plan"), "tool": .string("exit_plan_mode"), "input": planInput], at: t0.addingTimeInterval(5))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.status == .needsInput)
        #expect(s?.needsInputMessage?.contains("OthTok Execution Plan") == true)
        #expect(StuckDetector.evaluate(s!, now: t0.addingTimeInterval(3600), config: StuckConfig(), isAlive: { _ in true }) == nil)

        // attention_notice from user-questions/request must not overwrite the specific plan heading.
        for e in Normalizer.normalize(env("attention_notice", ["session_id": .string("s1"), "message": .string("Approve this plan and leave plan mode?")], at: t0.addingTimeInterval(6))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.needsInputMessage?.contains("OthTok Execution Plan") == true)

        // Subagent start/stop fold under parent.
        for e in Normalizer.normalize(env("subagent_start", ["session_id": .string("s1"), "subagent_id": .string("child-1"), "type": .string("spawn")], at: t0.addingTimeInterval(7))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.subagents.count == 1)
        for e in Normalizer.normalize(env("subagent_stop", ["session_id": .string("s1"), "subagent_id": .string("child-1")], at: t0.addingTimeInterval(8))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.subagents.isEmpty == true)

        // ask_user_question triggers needsInput too.
        let askInput: JSONValue = .object(["questions": .array([.object(["id": .string("q1"), "question": .string("Which port?")])])])
        for e in Normalizer.normalize(env("tool_start", ["session_id": .string("s1"), "id": .string("call-ask"), "tool": .string("ask_user_question"), "input": askInput], at: t0.addingTimeInterval(9))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.status == .needsInput)
        #expect(s?.needsInputMessage == "Which port?")

        // Turn end settles cleanly with final reply.
        for e in Normalizer.normalize(env("turn_end", ["session_id": .string("s1"), "message": .string("All done.")], at: t0.addingTimeInterval(10))) {
            s = SessionReducer.apply(e, to: s)
        }
        #expect(s?.status == .idle)
        #expect(s?.turns.last?.lastMessage == "All done.")

        // Legacy Claude-shaped payloads still normalize for backward compatibility.
        let legacy = Normalizer.normalize(env("PreToolUse", [
            "session_id": .string("s2"), "hook_event_name": .string("PreToolUse"),
            "tool_name": .string("exit_plan_mode"), "tool_use_id": .string("t1"), "tool_input": planInput
        ]))
        #expect(legacy.count == 2)
    }

    @Test func stuckDetectorHealsPreexistingStuckExitPlanMode() {
        var s = SessionState(agent: .deepseek, sessionId: "s-stuck", at: t0)
        s.hooked = true
        s.agentPid = 700
        s.status = .stuck
        s.stuckReason = "exit_plan_mode has been running for 26 min"
        s.turns = [Turn(id: 1, prompt: "plan", startedAt: t0, toolCount: 1)]
        s.tools = [ToolCall(id: "c1", name: "exit_plan_mode", summary: "# Plan",
                            input: ##"{"plan":"# Detailed Plan\nDetails"}"##,
                            output: nil, isError: false, startedAt: t0, endedAt: nil)]

        let healed = StuckDetector.evaluate(s, now: t0.addingTimeInterval(1600), config: StuckConfig(), isAlive: { _ in true })
        #expect(healed?.status == .needsInput)
        #expect(healed?.stuckReason == nil)
        #expect(healed?.needsInputMessage?.contains("Detailed Plan") == true)

        // Once answered and running past ask.startedAt, StuckDetector must NOT ping-pong back to needsInput.
        var resumed = healed!
        resumed.status = .running
        resumed.needsInputMessage = nil
        resumed.needsInputSince = nil
        resumed.inputRequestedAt = nil
        resumed.lastEventAt = t0.addingTimeInterval(1700)
        #expect(StuckDetector.evaluate(resumed, now: t0.addingTimeInterval(1705), config: StuckConfig(), isAlive: { _ in true }) == nil)

        // Subagent ask tool must never heal the root session into needsInput.
        var subStuck = s
        subStuck.tools[0].subagentId = "child-1"
        let subResult = StuckDetector.evaluate(subStuck, now: t0.addingTimeInterval(1600), config: StuckConfig(), isAlive: { _ in true })
        #expect(subResult?.status == .running)
        #expect(subResult?.needsInputMessage == nil)
    }

    @Test func claudeExitPlanModeRemainsInteractivePermission() {
        #expect(!Normalizer.askTools.contains("exitplanmode"))
        let env = HookEnvelope(
            agent: .claudeCode,
            event: "PermissionRequest",
            receivedAt: t0,
            agentPid: 700,
            cwd: "/repo",
            payload: .object([
                "session_id": .string("cc-1"),
                "hook_event_name": .string("PermissionRequest"),
                "tool_name": .string("ExitPlanMode"),
                "tool_use_id": .string("tu-1"),
                "tool_input": .object(["plan": .string("# Plan")]),
                Normalizer.awaitingKey: .bool(true)
            ])
        )
        let events = Normalizer.normalize(env)
        #expect(events.count == 1)
        if case .permission(let req) = events.first?.kind {
            #expect(req.tool == "ExitPlanMode")
            #expect(req.awaitingDecision == true)
        } else {
            Issue.record("Expected .permission for Claude Code ExitPlanMode, got \(String(describing: events.first?.kind))")
        }
    }

    @Test func deepseekWebSessionStaysLiveAcrossServerRestarts() {
        var s = SessionState(agent: .deepseek, sessionId: "s-web", at: t0)
        s.agentPid = 111
        s.status = .idle
        // Old PID dead, but a new dsh web server is running: not gone.
        #expect(!s.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        // Neither old PID nor web server running: gone.
        #expect(s.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { false }))
    }

    @Test func processUtilDetectsListeningPortAndConnectedPeerPid() throws {
        // Bind an ephemeral loopback TCP listener inside the test process.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(fd, 4) == 0)

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &addrLen)
            }
        }
        #expect(gotName == 0)
        let port = UInt16(bigEndian: boundAddr.sin_port)
        #expect(port > 0)

        let me = getpid()
        #expect(ProcessUtil.listeningLocalPorts(of: me).contains(port))
        #expect(ProcessUtil.path(of: me)?.isEmpty == false)
        #expect(ProcessUtil.arguments(of: me)?.isEmpty == false)

        // Connect a short-lived child process to our listener and verify peer discovery.
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        client.arguments = ["-c", "import socket,sys,time; s=socket.create_connection(('127.0.0.1', \(port))); sys.stdout.write('OK\\n'); sys.stdout.flush(); time.sleep(10)"]
        let pipe = Pipe()
        client.standardOutput = pipe
        client.standardError = FileHandle.nullDevice
        try client.run()
        defer {
            if client.isRunning { client.terminate() }
            client.waitUntilExit()
        }

        let connFd = accept(fd, nil, nil)
        #expect(connFd >= 0)
        defer { if connFd >= 0 { close(connFd) } }
        // Wait for child to finish connect() and write OK so its socket is ESTABLISHED.
        _ = pipe.fileHandleForReading.readData(ofLength: 3)

        let peers = ProcessUtil.tcpPeerPids(connectedToServerPid: me, ports: [port])
        #expect(peers.contains(client.processIdentifier))
    }

    @Test func dshWebCommandMatcher() {
        #expect(ProcessUtil.isDshWebCommand(["node", "/Users/a/.npm-global/bin/dsh", "web"]))
        #expect(ProcessUtil.isDshWebCommand(["node", "/x/dsh", "--profile", "web", "--port", "3080"]))
        #expect(!ProcessUtil.isDshWebCommand(["node", "/x/dsh", "headless", "hello"]))
        #expect(!ProcessUtil.isDshWebCommand(["node", "/x/server.js", "web"]))
    }
}
