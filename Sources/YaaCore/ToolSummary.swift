import Foundation

/// One-line, human-readable summary of a tool call input, agent-agnostic.
public enum ToolSummary {
    public static let maxLength = 120

    public static func summarize(tool: String, input: JSONValue) -> String {
        let raw = full(tool: tool, input: input)
        let oneLine = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = oneLine.trimmingCharacters(in: .whitespaces)
        return trimmed.count > maxLength ? String(trimmed.prefix(maxLength - 1)) + "…" : trimmed
    }

    /// The untruncated text a summary is cut from.
    public static func full(tool: String, input: JSONValue) -> String {
        pick(tool: tool.lowercased(), input: input) ?? firstString(input) ?? ""
    }

    /// Full text when the summary hides part of it, for approval prompts.
    public static func detail(tool: String, input: JSONValue) -> String? {
        let f = full(tool: tool, input: input).trimmingCharacters(in: .whitespacesAndNewlines)
        return f == summarize(tool: tool, input: input) ? nil : f
    }

    private static func pick(tool: String, input: JSONValue) -> String? {
        func s(_ keys: String...) -> String? {
            for k in keys { if let v = input[k]?.string, !v.isEmpty { return v } }
            return nil
        }
        switch tool {
        case "bash", "shell", "exec_command", "local_shell", "run_terminal_cmd", "shell_command", "run_command":
            if let parts = input["command"]?.array {
                return parts.compactMap(\.string).joined(separator: " ")
            }
            return s("command", "cmd", "CommandLine")
        case "apply_patch":
            let patch = s("input", "patch") ?? input.string ?? ""
            for line in patch.split(separator: "\n") {
                for marker in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where line.hasPrefix(marker) {
                    return String(line.dropFirst(marker.count))
                }
            }
            return nil
        case "read", "write", "edit", "multiedit", "notebookedit", "view", "create", "str_replace", "delete_file",
             "read_file", "view_file", "write_file", "write_to_file", "edit_file", "replace_file_content",
             "multi_replace_file_content":
            return s("file_path", "filePath", "path", "Path", "AbsolutePath", "TargetFile", "target_file", "notebook_path").map(shortPath)
        case "list_dir", "list_directory":
            return s("DirectoryPath", "path", "Path").map(shortPath)
        case "grep", "glob", "search", "codebase_search", "grep_search", "find", "find_by_name":
            return s("pattern", "Pattern", "query", "Query", "glob")
        case "webfetch", "fetch", "read_url_content":
            return s("url", "Url")
        case "websearch", "web_search", "search_web":
            return s("query", "Query")
        case "task", "agent", "invoke_subagent":
            if let first = input["Subagents"]?.array?.first {
                if let role = first["Role"]?.string, !role.isEmpty { return role }
                if let prompt = first["Prompt"]?.string, !prompt.isEmpty { return prompt }
            }
            return s("description", "prompt", "Role", "Prompt")
        case "todowrite":
            return "update todos"
        default:
            return s("command", "cmd", "CommandLine", "file_path", "path", "Path", "TargetFile", "AbsolutePath",
                     "url", "Url", "query", "Query", "pattern", "Pattern", "description", "Description")
        }
    }

    private static func firstString(_ input: JSONValue) -> String? {
        guard let o = input.object else { return input.string }
        for k in o.keys.sorted() { if let v = o[k]?.string, !v.isEmpty { return v } }
        return nil
    }

    static func shortPath(_ p: String) -> String {
        let home = NSHomeDirectory()
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }
}
