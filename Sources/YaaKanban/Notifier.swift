import AppKit
import UserNotifications
import YaaCore

/// System notifications, with Allow/Deny actions for permission requests the app can decide.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    enum Action { case open, allow, deny }
    enum NewAgentAction { case install([AgentKind]), openSettings }
    /// (session key, permission request id if any, action)
    var onAction: ((String, String?, Action) -> Void)?
    var onNewAgentAction: ((NewAgentAction) -> Void)?

    private static let newAgentNotificationId = "new-agents-detected"

    private nonisolated var center: UNUserNotificationCenter? {
        // UNUserNotificationCenter crashes outside an app bundle (e.g. `swift run`).
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    /// Actions and delegate; asks for nothing (the setup guide asks with an explanation).
    func setUp() {
        guard let center else { return }
        center.delegate = self
        let allow = UNNotificationAction(identifier: "allow", title: String(localized: "Allow once"))
        let deny = UNNotificationAction(identifier: "deny", title: String(localized: "Deny"), options: [.destructive])
        let installHook = UNNotificationAction(identifier: "install_hooks", title: String(localized: "Install Hook"))
        let installAll = UNNotificationAction(identifier: "install_hooks", title: String(localized: "Install All"))
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "permission", actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: "session", actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: "new_agent", actions: [installHook], intentIdentifiers: []),
            UNNotificationCategory(identifier: "new_agents", actions: [installAll], intentIdentifiers: []),
        ])
    }

    /// Shows the system prompt once; later calls only report the answer.
    func requestAuthorization(_ done: (@Sendable (Bool) -> Void)? = nil) {
        guard let center else { done?(false); return }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in done?(ok) }
    }

    /// nil while the user has not been asked yet.
    func isAuthorized() async -> Bool? {
        guard let center else { return false }
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: return nil
        case .denied: return false
        default: return true
        }
    }

    func post(_ alert: Alert, for s: SessionState, settings: Preferences, agentName: String? = nil) {
        guard let center else { return }
        if settings.suppressWhenWaveFrontmost, s.terminal?.isWave == true,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == TerminalJumper.waveBundleId { return }

        let c = UNMutableNotificationContent()
        let where_ = [agentName ?? s.agent.displayName, s.projectName].compactMap { $0 }.joined(separator: " · ")
        c.userInfo = ["key": s.id]
        c.categoryIdentifier = "session"
        switch alert {
        case .needsInput(let msg):
            c.title = String(localized: "Needs input — \(where_)")
            c.body = msg
            c.sound = .default
            c.interruptionLevel = .timeSensitive
            // Never offer Allow from a banner that cannot show the whole command.
            if let p = s.pendingPermission, p.awaitingDecision {
                c.userInfo["request"] = p.id
                if p.isTruncated { c.body = String((p.detail ?? msg).prefix(400)) } else { c.categoryIdentifier = "permission" }
            }
        case .done(let last):
            c.title = String(localized: "To review — \(where_)")
            c.body = last.map { String($0.prefix(200)) } ?? s.title
            c.sound = .default
        case .stuck(let reason):
            c.title = String(localized: "Maybe stuck — \(where_)")
            c.body = reason
        }
        center.add(UNNotificationRequest(identifier: "\(s.id)#\(UUID().uuidString)", content: c, trigger: nil))
    }

    /// Removes delivered banners for a session, e.g. once its permission request is resolved.
    func withdraw(key: String) {
        guard let center else { return }
        center.getDeliveredNotifications { list in
            let ids = list.filter { $0.request.content.userInfo["key"] as? String == key && $0.request.content.categoryIdentifier == "permission" }
                .map(\.request.identifier)
            self.center?.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Notifies the user once when supported agent(s) are newly found on this Mac without hooks.
    func postNewAgents(_ agents: [AgentKind]) {
        guard let center, !agents.isEmpty else { return }
        let c = UNMutableNotificationContent()
        if agents.count == 1, let a = agents.first {
            c.title = String(localized: "New agent detected — \(a.displayName)")
            c.body = String(localized: "\(a.displayName) was found on this Mac. Install its YaaKanban hook to track sessions?")
            c.categoryIdentifier = "new_agent"
        } else {
            let names = agents.map(\.displayName).formatted(.list(type: .and))
            c.title = String(localized: "\(agents.count) new agents detected")
            c.body = String(localized: "\(names) were found on this Mac. Update hooks in Settings to track their sessions?")
            c.categoryIdentifier = "new_agents"
        }
        c.sound = .default
        c.userInfo = ["newAgents": agents.map(\.rawValue)]
        center.add(UNNotificationRequest(identifier: Self.newAgentNotificationId, content: c, trigger: nil))
    }

    /// Clears the delivered new-agent reminder banner once handled or dismissed.
    func withdrawNewAgentNotice() {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.newAgentNotificationId])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let content = response.notification.request.content
        let info = content.userInfo
        if content.categoryIdentifier == "new_agent" || content.categoryIdentifier == "new_agents" {
            let agents = (info["newAgents"] as? [String] ?? []).compactMap(AgentKind.init(rawValue:))
            let action: NewAgentAction = response.actionIdentifier == "install_hooks" && !agents.isEmpty
                ? .install(agents) : .openSettings
            nonisolated(unsafe) let finish = done
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.onNewAgentAction?(action)
                    finish()
                }
            }
            return
        }
        let key = info["key"] as? String ?? ""
        let request = info["request"] as? String
        let action: Action = switch response.actionIdentifier {
        case "allow": .allow
        case "deny": .deny
        default: .open
        }
        nonisolated(unsafe) let finish = done
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.onAction?(key, request, action)
                finish()
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }
}
