import Foundation
import YaaCore

/// Antigravity (App, CLI `agy`, IDE, and IDE extensions): global hooks live in
/// `~/.gemini/config/hooks.json`, where each top-level key is a named hook object.
/// `PreToolUse` and `PostToolUse` use matcher-grouped arrays; `SessionStart`, `PreInvocation`
/// and `Stop` use flat handler arrays. Antigravity's protojson hook runner requires JSON on
/// stdout (`{"decision":"allow"}` for `PreToolUse`/`Stop`, `{}` otherwise), so each command
/// includes a fallback if `yaak` is missing or exits non-zero.
public struct AntigravityIntegration: Integration {
    public let agent = AgentKind.antigravity
    public init() {}

    public static let hookName = "yaakanban"
    static let flatEvents = ["SessionStart", "PreInvocation", "Stop"]
    static let toolEvents = ["PreToolUse", "PostToolUse"]
    public static let events = ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"]

    public var postInstallNote: String? {
        String(localized: "Antigravity has no separate permission-request hook, so tool approvals stay in Antigravity (questions still show as needs input). Start a new conversation or restart Antigravity for hooks to take effect.")
    }

    func file(_ home: URL) -> URL { home.appendingPathComponent(".gemini/config/hooks.json") }

    /// Detects Antigravity App, CLI (`agy`), or IDE without colliding with Gemini CLI's bare `~/.gemini`.
    public func isDetected(home: URL) -> Bool {
        [".gemini/antigravity", ".gemini/antigravity-cli", ".gemini/antigravity-ide", ".local/bin/agy"]
            .contains { FileManager.default.fileExists(atPath: home.appendingPathComponent($0).path) }
    }

    public func isInstalled(home: URL) -> Bool {
        let url = file(home)
        guard let text = Installer.read(url) else { return false }
        if let root = try? JSONFile.load(url).root {
            guard let hook = root[Self.hookName] as? [String: Any] else { return false }
            return Self.containsOurs(hook)
        }
        // Unparseable JSON (e.g., user added comments): still surface as installed -> outdated
        // only when both our named key and a yaak hook command are present.
        return text.contains("\"\(Self.hookName)\"") && HookCommand.isOurs(text)
    }

    public func pendingSteps(home: URL) -> [String] {
        guard let root = try? JSONFile.load(file(home)).root,
              let hook = root[Self.hookName] as? [String: Any],
              Self.containsOurs(hook),
              hook["enabled"] as? Bool == false else { return [] }
        return [String(localized: "YaaKanban's hook is disabled in Antigravity (~/.gemini/config/hooks.json)."),
                String(localized: "Re-enable it in Antigravity under Customizations → Hooks (or set \"enabled\": true), then come back here.")]
    }

    static func command(for event: String, yaak: String) -> String {
        let base = HookCommand.make(yaak: yaak, agent: .antigravity, event: event)
        switch event {
        case "PreToolUse", "Stop":
            return base + #" || printf '{"decision":"allow"}\n'"#
        default:
            return base + " || echo '{}'"
        }
    }

    /// All command strings declared inside a single named hook entry.
    private static func commands(in hook: [String: Any]) -> [String] {
        var out: [String] = []
        for (key, val) in hook where key != "enabled" {
            guard let list = val as? [[String: Any]] else { continue }
            for item in list {
                if let c = item["command"] as? String { out.append(c) }
                for nested in item["hooks"] as? [[String: Any]] ?? [] {
                    if let c = nested["command"] as? String { out.append(c) }
                }
            }
        }
        return out
    }

    private static func containsOurs(_ hook: [String: Any]) -> Bool {
        commands(in: hook).contains(where: HookCommand.isOurs)
    }

    private static func isExclusivelyOurs(_ hook: [String: Any]) -> Bool {
        let cmds = commands(in: hook)
        return !cmds.isEmpty && cmds.allSatisfy(HookCommand.isOurs)
    }

    private static func hookSpec(yaak: String, enabled: Bool) -> [String: Any] {
        var spec: [String: Any] = ["enabled": enabled]
        for e in flatEvents {
            spec[e] = [["type": "command", "command": command(for: e, yaak: yaak), "timeout": 5]]
        }
        for e in toolEvents {
            spec[e] = [["matcher": "*", "hooks": [["type": "command", "command": command(for: e, yaak: yaak), "timeout": 5]]]]
        }
        return spec
    }

    public func plan(install: Bool, home: URL, yaak: String) throws -> [FileChange] {
        let url = file(home)
        let (text, before) = try JSONFile.load(url)
        if let existing = before[Self.hookName] {
            guard let dict = existing as? [String: Any], Self.isExclusivelyOurs(dict) else {
                throw IntegrationError.refused("\(Self.hookName) in \(url.path) is not managed by YaaKanban; refusing to edit it")
            }
        }
        let wasDisabled = (before[Self.hookName] as? [String: Any])?["enabled"] as? Bool == false

        var after = before
        if install {
            after[Self.hookName] = Self.hookSpec(yaak: yaak, enabled: !wasDisabled)
        } else {
            after[Self.hookName] = nil
        }

        if NSDictionary(dictionary: before).isEqual(to: after) { return [] }
        if !install && after.isEmpty {
            return [FileChange(path: url, before: text, after: nil)]
        }
        return [FileChange(path: url, before: text, after: try JSONFile.render(after))]
    }
}
