import Foundation

/// Pure state transition for spotting newly installed supported agents on this Mac that do not yet
/// have YaaKanban hooks installed, so the app can remind the user once without nagging.
public enum NewAgentDetector {
    public struct State: Equatable, Sendable {
        /// Raw values of built-in agents already accounted for (installed, dismissed, or seen in setup).
        /// `nil` before the first evaluation after setup completes.
        public var known: Set<String>?
        /// Detected built-in agents waiting for the user to install or dismiss hooks.
        public var pending: [AgentKind]

        public init(known: Set<String>?, pending: [AgentKind]) {
            self.known = known
            self.pending = pending
        }
    }

    /// Evaluates the currently detected built-in agents against the persisted `known` baseline.
    /// - Parameters:
    ///   - detected: Built-in agents detected on disk right now, in display order.
    ///   - uninstalled: Subset of `detected` whose hooks are not installed.
    ///   - known: Persisted raw values of previously accounted-for agents (`nil` if never initialized).
    ///   - setupDone: Whether the first-run setup guide has finished or been skipped.
    ///   - remindEnabled: Whether the user wants reminders for newly detected agents.
    public static func evaluate(detected: [AgentKind], uninstalled: Set<AgentKind>, known: Set<String>?,
                                setupDone: Bool, remindEnabled: Bool) -> State {
        // First-run setup guide already lists every detected agent; don't double-remind while it is open.
        if !setupDone {
            return State(known: known, pending: [])
        }
        let detectedRaw = Set(detected.map(\.rawValue))
        let installedRaw = Set(detected.filter { !uninstalled.contains($0) }.map(\.rawValue))

        // First evaluation for an existing user (upgrading from a build without tracking):
        // mark installed agents as known, and surface any detected-but-uninstalled agents once.
        var nextKnown: Set<String>
        if let known {
            // Drop agents removed from this Mac so reinstalling them later triggers a fresh reminder.
            nextKnown = known.intersection(detectedRaw).union(installedRaw)
        } else {
            nextKnown = installedRaw
        }

        if !remindEnabled {
            nextKnown.formUnion(detectedRaw)
            return State(known: nextKnown, pending: [])
        }

        let pending = detected.filter { uninstalled.contains($0) && !nextKnown.contains($0.rawValue) }
        return State(known: nextKnown, pending: pending)
    }

    /// Marks `agents` as handled (dismissed or seen) and removes them from `pending`.
    public static func acknowledge(_ agents: [AgentKind], known: Set<String>?, pending: [AgentKind]) -> (known: Set<String>, pending: [AgentKind]) {
        var nextKnown = known ?? []
        let dropped = Set(agents)
        for a in dropped { nextKnown.insert(a.rawValue) }
        return (nextKnown, pending.filter { !dropped.contains($0) })
    }
}
