import Foundation

/// Turns a raw hook envelope into agent-neutral events.
///
/// Claude Code, Codex, Qwen Code, Droid, ZCode and Kiro CLI share the Claude hook schema; Gemini CLI,
/// Copilot CLI and Kimi Code are renamed into it. Cursor, Hermes, Cline, Windsurf and Antigravity have
/// their own. OpenCode, pi, omp and DeepSeek dsh run YaaKanban's own plugin, which emits the "yaak" schema
/// (see `Plugins.swift` and `DeepSeek.swift`).
public enum Normalizer {
    /// Payload key the CLI adds when it is blocking on a permission decision.
    public static let awaitingKey = "_yaak_awaiting"

    /// Tools that are themselves a question or review gate waiting on the user (not interactive
    /// hook-approved permissions like Claude Code's `ExitPlanMode`).
    public static let askTools: Set<String> = ["askuserquestion", "ask_user_question", "request_user_input",
                                               "ask_user", "askquestion", "ask_question", "ask_followup_question",
                                               "ask_permission", "exit_plan_mode"]

    public static func normalize(_ env: HookEnvelope) -> [AgentEvent] {
        switch env.agent {
        case .claudeCode, .codex, .qwen, .droid, .kiro: return claudeSchema(env)
        case .deepseek: return deepseekSchema(env)
        case .zcode: return claudeSchema(withoutTranscript(env))
        case .gemini: return claudeSchema(geminiAsClaude(env))
        case .copilot: return claudeSchema(copilotAsClaude(env))
        case .kimi: return kimiSchema(env)
        case .hermes: return hermesSchema(env)
        case .cursor: return cursorSchema(env)
        case .cline: return clineSchema(env)
        case .windsurf: return windsurfSchema(env)
        case .antigravity: return antigravitySchema(env)
        case .opencode, .pi, .omp: return yaakSchema(env)
        case .custom: return customSchema(env)
        }
    }

    // MARK: Claude Code / Codex

    /// Cursor 3.25+ executes `~/.claude/settings.json` hooks alongside `~/.cursor/hooks.json`,
    /// stamping `cursor_version` on the stdin JSON. Ignore those in the `claude-code` hook path so
    /// Cursor sessions never duplicate under Claude Code.
    public static func isCursorSpoofedClaudeHook(agent: AgentKind, payload: JSONValue) -> Bool {
        agent == .claudeCode && payload["cursor_version"]?.string != nil
    }

    static func claudeSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        if isCursorSpoofedClaudeHook(agent: env.agent, payload: p) { return [] }
        guard let sid = p["session_id"]?.string else { return [] }
        if isCodexBackground(env.agent, transcriptPath: p["transcript_path"]?.string) { return [] }
        let subagent = p["agent_id"]?.string
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: env.agent, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: p["cwd"]?.string ?? env.cwd, transcriptPath: p["transcript_path"]?.string,
                       agentPid: env.agentPid, terminal: env.terminal, subagentId: subagent,
                       customAgentId: env.customAgentId)
        }
        let tool = p["tool_name"]?.string ?? "tool"
        let input = p["tool_input"] ?? .null
        let (toolId, resultId) = toolIds(p["tool_use_id"]?.string, tool, input)

        switch p["hook_event_name"]?.string ?? env.event {
        case "SessionStart": return [ev(.sessionStart)]
        case "UserPromptSubmit":
            let prompt = p["prompt"]?.string ?? ""
            return [ev(.promptSubmitted(prompt))] + notifiedTasks(prompt).map { ev(.backgroundEnd(id: $0)) }
        case "PreToolUse":
            var out = [ev(.toolStart(id: toolId, name: tool, input: input))]
            if askTools.contains(tool.lowercased()) { out.append(ev(.needsInput(askText(input, tool: tool)))) }
            return out
        case "PostToolUse", "PostToolUseFailure":
            let resp = p["tool_response"]
            let failed = p["hook_event_name"]?.string == "PostToolUseFailure"
                || resp?["is_error"]?.bool == true || p["error"] != nil
            let text = resp.map(\.text) ?? p["error"]?.string
            var out = [ev(.toolEnd(id: resultId, name: tool, output: text, isError: failed, input: input))]
            // Only the main agent's: a sub-agent's own background children report to it, not to us.
            // A resumed agent (SendMessage) notifies again under the same id.
            if env.agent == .claudeCode, subagent == nil, let id = backgroundLaunch(tool, resp) {
                out.append(ev(.backgroundStart(id: id)))
            }
            // A stop that finds no such task ("No task found with ID") also means it is over.
            if env.agent == .claudeCode, subagent == nil, !failed || text?.contains("No task found") == true,
               let id = backgroundStop(tool, input, resp) {
                out.append(ev(.backgroundEnd(id: id)))
            }
            return out
        case "PermissionRequest":
            // Claude routes AskUserQuestion / ExitPlanMode through the permission flow; it is a question/review, not a tool approval.
            if askTools.contains(tool.lowercased()) { return [ev(.needsInput(askText(input, tool: tool)))] }
            let req = PermissionRequest(id: toolId, tool: tool,
                                        summary: ToolSummary.summarize(tool: tool, input: input),
                                        awaitingDecision: p[awaitingKey]?.bool == true,
                                        detail: ToolSummary.detail(tool: tool, input: input))
            return [ev(.permission(req))]
        case "Notification":
            switch p["notification_type"]?.string {
            case nil, "permission_prompt", "elicitation_dialog":
                return [ev(.attentionNotice(p["message"]?.string ?? "Needs your input"))]
            case "idle_prompt":
                // Usually follows Stop (no-op then); after an interrupt it is the only "turn over" signal.
                return [ev(.statusSnapshot(.idle))]
            default:
                return [] // auth_success and other informational types
            }
        // An API error ends the turn too; it is not the user's doing.
        case "Stop", "StopFailure":
            // What is still in flight as the turn ends, from Claude's own task registry: a task we
            // count as out but it no longer lists has ended, whatever notice we missed.
            let inFlight = env.agent == .claudeCode && subagent == nil
                ? p["background_tasks"]?.array.map { $0.compactMap { $0["id"]?.string } } : nil
            return (inFlight.map { [ev(.backgroundInFlight(ids: $0))] } ?? [])
                + [ev(.turnEnd(lastMessage: p["last_assistant_message"]?.string))]
        case "SubagentStart":
            return [ev(.subagentStart(id: subagent ?? toolId, type: p["agent_type"]?.string))]
        case "SubagentStop":
            return [ev(.subagentStop(id: subagent ?? ""))]
        case "SessionEnd": return [ev(.sessionEnd)]
        default: return []
        }
    }

    /// The Codex app runs its own model calls (next-message suggestions, their safety check,
    /// memory consolidation) as threads that fire hooks but have no rollout file. A user's thread,
    /// and its sub-agents, always have one.
    public static func isCodexBackground(_ agent: AgentKind, transcriptPath: String?) -> Bool {
        agent == .codex && (transcriptPath ?? "").isEmpty
    }

    static func backgroundLaunch(_ tool: String, _ resp: JSONValue?) -> String? {
        switch tool.lowercased() {
        case "agent", "task": return resp?["isAsync"]?.bool == true ? resp?["agentId"]?.string : nil
        // A finished agent the message started again (resumed, or revived from its transcript).
        case "sendmessage": return resp?["success"]?.bool == true ? (resp?["resumedAgentId"] ?? resp?["revivedAgentId"])?.string : nil
        // A watch whose script runs in the background, reporting each line it prints.
        case "monitor": return resp?["taskId"]?.string
        default:
            // A shell run in (or moved to) the background. One that is killed with the final
            // response never notifies, so it is not waited for.
            guard resp?["backgroundEndsWithFinalResponse"]?.bool != true else { return nil }
            return resp?["backgroundTaskId"]?.string
        }
    }

    /// A background task the agent stopped itself (TaskStop, formerly KillShell).
    static func backgroundStop(_ tool: String, _ input: JSONValue?, _ resp: JSONValue?) -> String? {
        guard ["taskstop", "killshell"].contains(tool.lowercased()) else { return nil }
        return resp?["task_id"]?.string ?? input?["task_id"]?.string ?? input?["shell_id"]?.string
    }

    /// A prompt Claude Code's harness hands in rather than the user typing it: a background
    /// task's report, a message or idle notice from another session.
    public static func isInjectedPrompt(_ prompt: String) -> Bool {
        ["<task-notification>", "<cross-session-message", "[Cross-session idle notice]"].contains { prompt.hasPrefix($0) }
    }

    /// Claude Code tells the main agent a background task stopped by sending it a prompt that
    /// starts with `<task-notification>`; returns the ids of the tasks it reports finished. Only
    /// a finished task's notice has a `<status>`: a Monitor's event (a line its script printed)
    /// has none, and the watch keeps running. A Monitor that times out says so in an event of its
    /// own, `[Monitor expired after 30m …]`, still without a `<status>`; that watch is over too.
    static func notifiedTasks(_ prompt: String) -> [String] {
        guard prompt.hasPrefix("<task-notification>") else { return [] }
        return prompt.components(separatedBy: "<task-notification>").dropFirst().compactMap { notice in
            guard notice.contains("<status>") || notice.contains("<event>[Monitor expired"),
                  let open = notice.range(of: "<task-id>"),
                  let close = notice.range(of: "</task-id>", range: open.upperBound..<notice.endIndex) else { return nil }
            return String(notice[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
    }

    // MARK: Gemini CLI / Copilot CLI (renamed into the Claude schema)

    /// Gemini's events carry Claude's fields under its own event names.
    static func geminiAsClaude(_ env: HookEnvelope) -> HookEnvelope {
        guard var o = env.payload.object else { return env }
        let names = ["BeforeAgent": "UserPromptSubmit", "BeforeTool": "PreToolUse", "AfterTool": "PostToolUse",
                     "AfterAgent": "Stop"]
        let event = o["hook_event_name"]?.string ?? env.event
        o["hook_event_name"] = .string(names[event] ?? event)
        switch event {
        case "AfterTool":
            // tool_response is {llmContent, returnDisplay, error?}; returnDisplay may be a diff object.
            let r = o["tool_response"]
            if let err = r?["error"], err != .null { o["error"] = err["message"] ?? .string(err.text) }
            o["tool_response"] = r?["llmContent"]?.string.map(JSONValue.string) ?? r?["returnDisplay"] ?? r?["llmContent"]
        case "AfterAgent":
            o["last_assistant_message"] = o["prompt_response"]
        case "Notification":
            // The only type today is ToolPermission: the user is being asked to confirm a tool.
            o["notification_type"] = .string("permission_prompt")
        default: break
        }
        var e = env
        e.payload = .object(o)
        return e
    }

    /// Copilot's camelCase hooks: `sessionId`, `toolName`, `toolArgs` (a JSON string), `toolResult`.
    static func copilotAsClaude(_ env: HookEnvelope) -> HookEnvelope {
        guard var o = env.payload.object else { return env }
        let names = ["sessionStart": "SessionStart", "sessionEnd": "SessionEnd", "userPromptSubmitted": "UserPromptSubmit",
                     "preToolUse": "PreToolUse", "postToolUse": "PostToolUse", "postToolUseFailure": "PostToolUseFailure",
                     "permissionRequest": "PermissionRequest", "agentStop": "Stop", "notification": "Notification"]
        let event = o["hook_event_name"]?.string ?? env.event
        o["hook_event_name"] = .string(names[event] ?? event)
        for (camel, snake) in [("sessionId", "session_id"), ("transcriptPath", "transcript_path"), ("toolName", "tool_name"),
                               ("toolUseId", "tool_use_id"), ("toolCallId", "tool_use_id"),
                               ("notificationType", "notification_type"), ("workingDirectory", "cwd")] where o[snake] == nil {
            o[snake] = o[camel]
        }
        if o["tool_input"] == nil, let args = o["toolArgs"] {
            o["tool_input"] = args.string.flatMap { JSONValue.parse(Data($0.utf8)) } ?? args
        }
        if o["tool_response"] == nil, let r = o["toolResult"] {
            o["tool_response"] = r["textResultForLlm"] ?? r
            if ["failure", "error", "denied", "rejected"].contains(r["resultType"]?.string ?? "") {
                o["hook_event_name"] = .string("PostToolUseFailure")
            }
        }
        if case .object(let err)? = o["error"] { o["error"] = err["message"] ?? .string("error") }
        var e = env
        e.payload = .object(o)
        return e
    }

    /// ZCode's `transcript_path` is a temporary file it deletes after the hook runs.
    static func withoutTranscript(_ env: HookEnvelope) -> HookEnvelope {
        guard var o = env.payload.object else { return env }
        o["transcript_path"] = nil
        var e = env
        e.payload = .object(o)
        return e
    }

    // MARK: Kimi Code

    /// Kimi's external hooks use Claude's event names with `tool_call_id`, `tool_output` and an error
    /// object. Its PermissionRequest is fire-and-forget; PermissionResult reports the user's answer.
    static func kimiSchema(_ env: HookEnvelope) -> [AgentEvent] {
        guard var o = env.payload.object else { return [] }
        let event = o["hook_event_name"]?.string ?? env.event
        switch event {
        case "PermissionResult":
            guard let sid = o["session_id"]?.string else { return [] }
            return [AgentEvent(agent: .kimi, sessionId: sid, at: env.receivedAt, kind: .inputAnswered,
                               cwd: o["cwd"]?.string ?? env.cwd, transcriptPath: nil,
                               agentPid: env.agentPid, terminal: env.terminal)]
        // Sub-agent events carry only a name; it pairs start with stop well enough for display.
        case "SubagentStart", "SubagentStop":
            o["agent_id"] = o["agent_name"]
            o["agent_type"] = o["agent_name"]
            o["hook_event_name"] = .string(event)
        // An interrupted or failed turn fires these instead of Stop.
        case "Interrupt":
            guard let sid = o["session_id"]?.string else { return [] }
            return [AgentEvent(agent: .kimi, sessionId: sid, at: env.receivedAt, kind: .interrupted(lastMessage: nil),
                               cwd: o["cwd"]?.string ?? env.cwd, transcriptPath: nil,
                               agentPid: env.agentPid, terminal: env.terminal)]
        case "StopFailure": o["hook_event_name"] = .string("Stop")
        default: o["hook_event_name"] = .string(event)
        }
        // The prompt is a list of content parts; keep the text ones.
        if case .array(let parts)? = o["prompt"] {
            let text = parts.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }
            o["prompt"] = .string(text.joined(separator: " "))
        }
        if o["tool_use_id"] == nil { o["tool_use_id"] = o["tool_call_id"] }
        if o["tool_response"] == nil { o["tool_response"] = o["tool_output"] }
        if case .object(let err)? = o["error"] { o["error"] = err["message"] ?? .string("error") }
        o[awaitingKey] = nil
        var e = env
        e.payload = .object(o)
        return claudeSchema(e)
    }

    // MARK: Cursor

    static func cursorSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = p["conversation_id"]?.string ?? p["session_id"]?.string else { return [] }
        let cwd = p["workspace_roots"]?.array?.first?.string ?? env.cwd
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: .cursor, sessionId: sid, at: env.receivedAt, kind: kind, cwd: cwd,
                       transcriptPath: p["transcript_path"]?.string, agentPid: env.agentPid, terminal: env.terminal)
        }
        let tool = p["tool_name"]?.string ?? "tool"
        let input = p["tool_input"] ?? .null
        let (toolId, resultId) = toolIds(p["tool_use_id"]?.string, tool, input)

        switch p["hook_event_name"]?.string ?? env.event {
        case "sessionStart": return [ev(.sessionStart)]
        case "beforeSubmitPrompt": return [ev(.promptSubmitted(p["prompt"]?.string ?? ""))]
        case "preToolUse":
            var out = [ev(.toolStart(id: toolId, name: tool, input: input))]
            if askTools.contains(tool.lowercased()) { out.append(ev(.needsInput(askText(input, tool: tool)))) }
            return out
        case "postToolUse":
            let out = (p["tool_output"] ?? p["tool_response"]).map(\.text)
            return [ev(.toolEnd(id: resultId, name: tool, output: out, isError: false, input: input))]
        case "postToolUseFailure":
            let err = p["error_message"]?.string ?? p["error"]?["message"]?.string ?? p["error"]?.text
            return [ev(.toolEnd(id: resultId, name: tool, output: err, isError: true, input: input))]
        case "stop":
            var out: [AgentEvent] = []
            let rawInput = nonNegativeInt(p["input_tokens"])
            let output = nonNegativeInt(p["output_tokens"])
            let cacheRead = nonNegativeInt(p["cache_read_tokens"])
            let cacheWrite = nonNegativeInt(p["cache_write_tokens"])
            if rawInput > 0 || output > 0 || cacheRead > 0 || cacheWrite > 0 {
                // Cursor's `input_tokens` includes cached tokens on OpenAI/Grok-style models;
                // subtract only when `rawInput >= cached` so exclusive Anthropic payloads stay intact.
                let cached = cacheRead + cacheWrite
                let uncached = rawInput >= cached ? rawInput - cached : rawInput
                out.append(ev(.usageDelta(input: uncached, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)))
            }
            out.append(ev(p["status"]?.string == "aborted" ? .interrupted(lastMessage: nil) : .turnEnd(lastMessage: nil)))
            return out
        case "sessionEnd": return [ev(.sessionEnd)]
        default: return []
        }
    }

    // MARK: Hermes

    /// Hermes shell hooks: `{hook_event_name, session_id, tool_name, tool_input, cwd, extra}`, the
    /// event's other arguments in `extra`.
    static func hermesSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = p["session_id"]?.string, !sid.isEmpty else { return [] }
        let x = p["extra"] ?? .null
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: .hermes, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: p["cwd"]?.string ?? env.cwd, transcriptPath: nil, agentPid: env.agentPid, terminal: env.terminal)
        }
        let tool = p["tool_name"]?.string ?? "tool"
        let input = p["tool_input"] ?? .null
        let (toolId, resultId) = toolIds(x["tool_call_id"]?.string, tool, input)

        switch p["hook_event_name"]?.string ?? env.event {
        case "pre_llm_call":
            var out = x["is_first_turn"]?.bool == true ? [ev(.sessionStart)] : []
            out.append(ev(.promptSubmitted(x["user_message"]?.string ?? "")))
            return out
        case "pre_tool_call":
            var out = [ev(.toolStart(id: toolId, name: tool, input: input))]
            if tool == "clarify" || askTools.contains(tool.lowercased()) { out.append(ev(.needsInput(askText(input, tool: tool)))) }
            return out
        case "post_tool_call":
            let status = x["status"]?.string ?? "ok"
            let output = status == "ok" ? x["result"].map(\.text) : (x["error_message"]?.string ?? x["result"].map(\.text))
            return [ev(.toolEnd(id: resultId, name: tool, output: output, isError: status != "ok", input: input))]
        case "post_llm_call": return [ev(.turnEnd(lastMessage: x["assistant_response"]?.string))]
        // Ends every turn, interrupted ones included (they skip post_llm_call); post_llm_call may
        // already have carried the reply.
        case "on_session_end":
            return [ev(x["interrupted"]?.bool == true ? .interrupted(lastMessage: nil) : .turnEnd(lastMessage: nil))]
        case "on_session_finalize": return [ev(.sessionEnd)]
        default: return []
        }
    }

    // MARK: Cline

    /// The CLI and the VS Code extension run the same hook files with different payloads: the CLI
    /// sends `tool_call`/`tool_result` with ids and a session id, the extension only `taskId` and
    /// per-event objects. The event is the hook file's name.
    static func clineSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = p["sessionContext"]?["rootSessionId"]?.string ?? p["taskId"]?.string, !sid.isEmpty else { return [] }
        // A sub-agent's hooks carry its parent; its own task events are not the session's.
        let subagent = p["parent_agent_id"]?.string == nil ? nil : p["agent_id"]?.string
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: .cline, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: p["workspaceRoots"]?.array?.first?.string ?? env.cwd, transcriptPath: nil,
                       agentPid: env.agentPid, terminal: env.terminal, subagentId: subagent)
        }
        let call = p["tool_call"] ?? p["tool_result"]
        let use = p["preToolUse"] ?? p["postToolUse"]
        let tool = call?["name"]?.string ?? use?["toolName"]?.string ?? "tool"
        let input = call?["input"] ?? use?["parameters"] ?? .null
        let (toolId, resultId) = toolIds(call?["id"]?.string, tool, input)

        switch env.event {
        case "PreToolUse":
            var out = [ev(.toolStart(id: toolId, name: tool, input: input))]
            if askTools.contains(tool.lowercased()) { out.append(ev(.needsInput(askText(input, tool: tool)))) }
            return out
        case "PostToolUse":
            let failed: Bool, output: String?
            if let r = p["tool_result"] {
                failed = r["error"]?.string != nil
                output = r["error"]?.string ?? r["output"]?.text
            } else {
                // ts-proto drops default values, so a failure arrives without `success`.
                failed = use?["success"]?.bool != true
                output = use?["result"]?.string
            }
            return [ev(.toolEnd(id: resultId, name: tool, output: output, isError: failed, input: input))]
        case _ where subagent != nil: return []
        case "TaskStart", "TaskResume": return [ev(.sessionStart)]
        case "UserPromptSubmit": return [ev(.promptSubmitted(p["userPromptSubmit"]?["prompt"]?.string ?? ""))]
        case "TaskComplete":
            let last = p["turn"]?["outputText"]?.string ?? p["taskComplete"]?["taskMetadata"]?["result"]?.string
            return [ev(.turnEnd(lastMessage: last))]
        case "TaskCancel": return [ev(.interrupted(lastMessage: nil))]
        case "TaskError": return [ev(.turnEnd(lastMessage: nil))]
        default: return []
        }
    }

    // MARK: Windsurf

    /// Cascade hooks name the action, not a tool, and carry no tool id: start and end pair through
    /// the synthetic id of the same input. The trajectory is the conversation.
    static func windsurfSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = p["trajectory_id"]?.string, !sid.isEmpty else { return [] }
        let info = p["tool_info"] ?? .null
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: .windsurf, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: info["cwd"]?.string ?? env.cwd, transcriptPath: nil,
                       agentPid: env.agentPid, terminal: env.terminal)
        }
        let event = p["agent_action_name"]?.string ?? env.event
        let action = event.replacingOccurrences(of: "pre_", with: "").replacingOccurrences(of: "post_", with: "")
        let tool: String
        let input: JSONValue
        switch action {
        case "read_code", "write_code":
            tool = action == "read_code" ? "read" : "edit"
            input = info["file_path"]?.string.map { .object(["file_path": .string($0)]) } ?? .null
        case "run_command":
            tool = "bash"
            input = info["command_line"]?.string.map { .object(["command": .string($0)]) } ?? .null
        case "mcp_tool_use":
            tool = "mcp__\(info["mcp_server_name"]?.string ?? "mcp")__\(info["mcp_tool_name"]?.string ?? "tool")"
            input = info["mcp_tool_arguments"] ?? .null
        case "user_prompt": return [ev(.promptSubmitted(info["user_prompt"]?.string ?? ""))]
        case "cascade_response": return [ev(.turnEnd(lastMessage: info["response"]?.string))]
        default: return []
        }
        let (id, resultId) = toolIds(nil, tool, input)
        if event.hasPrefix("pre_") { return [ev(.toolStart(id: id, name: tool, input: input))] }
        return [ev(.toolEnd(id: resultId, name: tool, output: info["mcp_result"].map(\.text), isError: false, input: input))]
    }

    // MARK: Antigravity

    /// Antigravity hooks (`~/.gemini/config/hooks.json`, camelCase protojson):
    /// `conversationId`, `workspacePaths`, `cwd`, `transcriptPath`, `lastUserInput`,
    /// `toolCall.{id, name, args}`, `error`, `terminationReason`.
    static func antigravitySchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = p["conversationId"]?.string, !sid.isEmpty else { return [] }
        // Antigravity runs global hooks with cwd set to `~/.gemini/config`; ignore that fallback.
        let hookCwd = env.cwd.flatMap { $0.hasSuffix("/.gemini/config") ? nil : $0 }
        let cwd = p["cwd"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            ?? p["workspacePaths"]?.array?.compactMap(\.string).first { !$0.isEmpty }
            ?? hookCwd
        let transcript = p["transcriptPath"]?.string.flatMap {
            $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath
        }
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: .antigravity, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: cwd, transcriptPath: transcript, agentPid: env.agentPid, terminal: env.terminal)
        }
        let call = p["toolCall"] ?? .null
        let tool = call["name"]?.string ?? "tool"
        let args = call["args"] ?? .null
        let (toolId, resultId) = toolIds(call["id"]?.string, tool, args)

        switch p["hookEventName"]?.string ?? env.event {
        case "SessionStart":
            return [ev(.sessionStart)]
        case "PreInvocation":
            return [ev(.invocationStart(prompt: p["lastUserInput"]?.string))]
        case "PreToolUse":
            var out = [ev(.toolStart(id: toolId, name: tool, input: args))]
            let lower = tool.lowercased()
            if lower == "ask_permission" {
                out.append(ev(.needsInput(antigravityPermissionText(args))))
            } else if askTools.contains(lower) {
                out.append(ev(.needsInput(askText(args, tool: tool))))
            }
            return out
        case "PostToolUse":
            let err = p["error"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            return [ev(.toolEnd(id: resultId, name: tool, output: err, isError: err != nil, input: args))]
        case "Stop":
            let reason = p["terminationReason"]?.string?.lowercased() ?? ""
            let canceled = ["user_canceled", "user_cancelled", "canceled", "cancelled"].contains(reason)
            return [ev(canceled ? .interrupted(lastMessage: nil) : .turnEnd(lastMessage: nil))]
        default:
            return []
        }
    }

    static func antigravityPermissionText(_ input: JSONValue) -> String {
        if let reason = input["Reason"]?.string ?? input["reason"]?.string, !reason.isEmpty { return reason }
        let parts = [input["Action"]?.string ?? input["action"]?.string,
                     input["Target"]?.string ?? input["target"]?.string]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
        if !parts.isEmpty { return parts.joined(separator: ": ") }
        return String(localized: "Needs your input")
    }

    // MARK: YaaKanban plugins (OpenCode, pi, omp)

    static func yaakSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = p["session_id"]?.string else { return [] }
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: env.agent, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: p["cwd"]?.string ?? env.cwd, transcriptPath: p["transcript_path"]?.string,
                       agentPid: env.agentPid, terminal: env.terminal, subagentId: p["subagent_id"]?.string,
                       customAgentId: env.customAgentId)
        }
        let tool = p["tool"]?.string ?? "tool"
        let input = p["input"] ?? .null
        let (toolId, resultId) = toolIds(p["id"]?.string, tool, input)

        switch env.event {
        case "session_start": return [ev(.sessionStart)]
        case "prompt": return [ev(.promptSubmitted(p["prompt"]?.string ?? ""))]
        case "tool_start":
            var out = [ev(.toolStart(id: toolId, name: tool, input: input))]
            if askTools.contains(tool.lowercased()) { out.append(ev(.needsInput(askText(input, tool: tool)))) }
            return out
        case "tool_end":
            return [ev(.toolEnd(id: resultId, name: tool, output: p["output"]?.text, isError: p["is_error"]?.bool == true, input: input))]
        case "permission":
            let summary = p["title"]?.string ?? ToolSummary.summarize(tool: tool, input: input)
            return [ev(.permission(PermissionRequest(id: toolId, tool: tool, summary: summary,
                                                     awaitingDecision: p[awaitingKey]?.bool == true,
                                                     detail: ToolSummary.detail(tool: tool, input: input))))]
        case "needs_input": return [ev(.needsInput(p["message"]?.string ?? "Needs your input"))]
        case "input_answered": return [ev(.inputAnswered)]
        case "turn_end":
            let last = p["message"]?.string
            return [ev(p["interrupted"]?.bool == true ? .interrupted(lastMessage: last) : .turnEnd(lastMessage: last))]
        case "session_end": return [ev(.sessionEnd)]
        case "title": return [ev(.titleChanged(p["title"]?.string))]
        default: return []
        }
    }

    // MARK: DeepSeek Harness (`dsh`)

    /// Legacy `@deepseek-ai/dsh-hooks-claude-code` reports the child subagent's own session ID as
    /// both `session_id` and `agent_id` on `SubagentStart` / `SubagentStop`. Returns that child ID
    /// so the app can mark it as a subagent immediately without attaching it to itself.
    public static func legacyDeepSeekSubagentId(_ env: HookEnvelope) -> String? {
        guard env.agent == .deepseek else { return nil }
        let p = env.payload
        let evName = p["hook_event_name"]?.string ?? env.event
        guard evName == "SubagentStart" || evName == "SubagentStop" else { return nil }
        guard let sid = p["session_id"]?.string, !sid.isEmpty,
              p["agent_id"]?.string == sid else { return nil }
        return sid
    }

    /// DeepSeek dsh native Cordis plugin emits `yaak`-shaped events (plus `reply`, `usage`,
    /// `subagent_start`, `subagent_stop`). Legacy Claude-shaped events from the old hooks bridge
    /// still route to `claudeSchema` so spooled or mid-upgrade events never drop.
    static func deepseekSchema(_ env: HookEnvelope) -> [AgentEvent] {
        if legacyDeepSeekSubagentId(env) != nil { return [] }
        let p = env.payload
        if p["hook_event_name"] != nil || claudeEventNames.contains(env.event) {
            return claudeSchema(env)
        }
        guard let sid = p["session_id"]?.string, !sid.isEmpty else { return [] }
        let subagent = p["subagent_id"]?.string
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: env.agent, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: p["cwd"]?.string ?? env.cwd, transcriptPath: p["transcript_path"]?.string,
                       agentPid: env.agentPid, terminal: env.terminal, subagentId: subagent,
                       customAgentId: env.customAgentId)
        }
        switch env.event {
        case "reply":
            guard let msg = p["message"]?.string, !msg.isEmpty else { return [] }
            return [ev(.replyPreview(msg))]
        case "usage":
            let input = nonNegativeInt(p["input"])
            let output = nonNegativeInt(p["output"])
            let cacheRead = nonNegativeInt(p["cache_read"])
            let cacheWrite = nonNegativeInt(p["cache_write"])
            guard input > 0 || output > 0 || cacheRead > 0 || cacheWrite > 0 else { return [] }
            return [ev(.usageDelta(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite))]
        case "subagent_start":
            let id = subagent ?? p["id"]?.string ?? "subagent"
            let kind = p["type"]?.string
            return [ev(.subagentStart(id: id, type: kind))]
        case "subagent_stop", "subagent_end":
            let id = subagent ?? p["id"]?.string ?? ""
            return [ev(.subagentStop(id: id))]
        case "attention_notice":
            return [ev(.attentionNotice(p["message"]?.string ?? String(localized: "Needs your input")))]
        default:
            return yaakSchema(env)
        }
    }

    // MARK: Custom agents (generic neutral schema + Claude hooks compatible mode)

    /// Claude hook event names recognized for automatic Claude-schema detection on custom agents.
    public static let claudeEventNames: Set<String> = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
        "PermissionRequest", "Notification", "Stop", "SubagentStart", "SubagentStop", "SessionEnd"
    ]

    /// Generic permission event names recognized for custom agents.
    public static let genericPermissionEvents: Set<String> = [
        "permission", "permission_request", "permission-request"
    ]

    /// Routes `.custom` envelopes to either Claude Code hooks schema or the neutral generic schema.
    static func customSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let useClaude: Bool
        if let explicit = env.customFormat {
            useClaude = (explicit == .claude)
        } else {
            let evName = env.payload["hook_event_name"]?.string ?? env.event
            useClaude = env.payload["hook_event_name"] != nil || claudeEventNames.contains(evName)
        }
        if useClaude { return claudeSchema(env) }
        return genericCustomSchema(env)
    }

    /// Neutral custom agent schema: accepts both `snake_case` and `kebab-case` event names and
    /// common field aliases so integrations are easy to author from any language or shell script.
    static func genericCustomSchema(_ env: HookEnvelope) -> [AgentEvent] {
        let p = env.payload
        guard let sid = (p["session_id"] ?? p["sessionId"])?.string, !sid.isEmpty else { return [] }
        let subagent = (p["subagent_id"] ?? p["subagentId"] ?? p["agent_id"])?.string
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(agent: env.agent, sessionId: sid, at: env.receivedAt, kind: kind,
                       cwd: p["cwd"]?.string ?? env.cwd,
                       transcriptPath: (p["transcript_path"] ?? p["transcriptPath"])?.string,
                       agentPid: env.agentPid, terminal: env.terminal, subagentId: subagent,
                       customAgentId: env.customAgentId)
        }
        let tool = (p["tool"] ?? p["tool_name"] ?? p["toolName"])?.string ?? "tool"
        let input = p["input"] ?? p["tool_input"] ?? p["toolInput"] ?? .null
        let (toolId, resultId) = toolIds((p["id"] ?? p["tool_use_id"] ?? p["toolUseId"] ?? p["tool_call_id"])?.string, tool, input)
        let event = env.event.lowercased().replacingOccurrences(of: "-", with: "_")

        switch event {
        case "session_start": return [ev(.sessionStart)]
        case "prompt", "user_prompt", "prompt_submitted":
            return [ev(.promptSubmitted(p["prompt"]?.string ?? ""))]
        case "tool_start":
            var out = [ev(.toolStart(id: toolId, name: tool, input: input))]
            if askTools.contains(tool.lowercased()) { out.append(ev(.needsInput(askText(input, tool: tool)))) }
            return out
        case "tool_end":
            let outVal = p["output"] ?? p["tool_response"] ?? p["tool_output"] ?? p["error"]
            let failed = (p["is_error"] ?? p["isError"])?.bool == true || p["error"] != nil
            return [ev(.toolEnd(id: resultId, name: tool, output: outVal?.text, isError: failed, input: input))]
        case "permission", "permission_request":
            if askTools.contains(tool.lowercased()) { return [ev(.needsInput(askText(input, tool: tool)))] }
            let summary = (p["title"] ?? p["summary"] ?? p["message"])?.string
                ?? ToolSummary.summarize(tool: tool, input: input)
            return [ev(.permission(PermissionRequest(id: toolId, tool: tool, summary: summary,
                                                     awaitingDecision: p[awaitingKey]?.bool == true,
                                                     detail: ToolSummary.detail(tool: tool, input: input))))]
        case "needs_input":
            return [ev(.needsInput((p["message"] ?? p["question"])?.string ?? "Needs your input"))]
        case "input_answered":
            return [ev(.inputAnswered)]
        case "turn_end", "stop":
            let last = (p["message"] ?? p["last_assistant_message"] ?? p["response"])?.string
            return [ev(p["interrupted"]?.bool == true ? .interrupted(lastMessage: last) : .turnEnd(lastMessage: last))]
        case "interrupted":
            let last = (p["message"] ?? p["last_assistant_message"])?.string
            return [ev(.interrupted(lastMessage: last))]
        case "subagent_start":
            let id = subagent ?? p["id"]?.string ?? "subagent"
            let kind = (p["type"] ?? p["agent_type"] ?? p["subagent_type"])?.string
            return [ev(.subagentStart(id: id, type: kind))]
        case "subagent_stop":
            let id = subagent ?? p["id"]?.string ?? "subagent"
            return [ev(.subagentStop(id: id))]
        case "title", "title_changed":
            return [ev(.titleChanged(p["title"]?.string))]
        case "session_end":
            return [ev(.sessionEnd)]
        default:
            return []
        }
    }

    // MARK: helpers

    private static func toolIds(_ id: String?, _ tool: String, _ input: JSONValue) -> (start: String, end: String?) {
        if let id, !id.isEmpty { return (id, id) }
        return (syntheticToolId(tool, input), nil)
    }

    /// Stable across processes (pre and post hooks run in different `yaak` processes).
    static func syntheticToolId(_ tool: String, _ input: JSONValue) -> String { syntheticToolId(tool, input.text) }

    /// Same id from the stored `ToolCall.input` text.
    static func syntheticToolId(_ tool: String, _ inputText: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in inputText.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return "\(tool):\(String(h, radix: 16))"
    }

    static func askText(_ input: JSONValue, tool: String? = nil) -> String {
        func nonEmpty(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        if let qs = input["questions"]?.array,
           let q = nonEmpty(qs.first?["question"]?.string) ?? nonEmpty(qs.first?["prompt"]?.string) {
            return qs.count > 1 ? String(localized: "\(q) (\(qs.count) questions)") : q
        }
        if let plan = nonEmpty(input["plan"]?.string) {
            if let heading = firstPlanHeading(plan) {
                return String(localized: "Review plan: \(heading)")
            }
            return String(localized: "Plan ready for review")
        }
        if let text = nonEmpty(input["question"]?.string) ?? nonEmpty(input["prompt"]?.string) ?? nonEmpty(input["title"]?.string) {
            return text
        }
        if let t = tool?.lowercased(), t == "exit_plan_mode" || t == "exitplanmode" {
            return String(localized: "Plan ready for review")
        }
        return String(localized: "Agent asked a question")
    }

    private static func firstPlanHeading(_ plan: String) -> String? {
        for line in plan.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let stripped = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty {
                return stripped.count > 80 ? String(stripped.prefix(79)) + "…" : stripped
            }
        }
        return nil
    }

    static func nonNegativeInt(_ v: JSONValue?) -> Int {
        guard let n = v?.number, n.isFinite, n > 0, n < Double(Int.max) else { return 0 }
        return Int(n)
    }
}
