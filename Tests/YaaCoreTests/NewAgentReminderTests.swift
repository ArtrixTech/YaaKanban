import Foundation
import Testing
@testable import YaaCore

@Suite struct NewAgentReminderTests {
    @Test func firstRunSkipsReminderUntilSetupGuideFinishes() {
        // Before installing any agent in Setup Guide:
        let r1 = NewAgentDetector.evaluate(
            detected: [.claudeCode, .antigravity],
            uninstalled: [.claudeCode, .antigravity],
            known: nil,
            setupDone: false,
            remindEnabled: true
        )
        #expect(r1.known == nil && r1.pending.isEmpty)

        // Mid-Setup Guide after installing the first agent (still setupDone == false):
        // must NOT fire a new-agent reminder for the remaining agents in the guide.
        let r2 = NewAgentDetector.evaluate(
            detected: [.claudeCode, .antigravity],
            uninstalled: [.antigravity],
            known: nil,
            setupDone: false,
            remindEnabled: true
        )
        #expect(r2.known == nil && r2.pending.isEmpty)
    }

    @Test func existingUserUpgradeSurfacesUninstalledAgentsOnce() {
        // Existing user upgrading from an older version (known == nil, setupDone == true):
        // Claude is already installed, Antigravity was found unhooked.
        let r1 = NewAgentDetector.evaluate(
            detected: [.claudeCode, .antigravity],
            uninstalled: [.antigravity],
            known: nil,
            setupDone: true,
            remindEnabled: true
        )
        #expect(r1.known == ["claude-code"])
        #expect(r1.pending == [.antigravity])

        // User installs Antigravity hook: disappears from pending and enters known.
        let r2 = NewAgentDetector.evaluate(
            detected: [.claudeCode, .antigravity],
            uninstalled: [],
            known: r1.known,
            setupDone: true,
            remindEnabled: true
        )
        #expect(r2.known == ["claude-code", "antigravity"])
        #expect(r2.pending.isEmpty)
    }

    @Test func newlyInstalledAgentTriggersAndDismissRemembers() {
        // Baseline: Claude installed, Cursor dismissed earlier.
        let known: Set<String> = ["claude-code", "cursor"]
        let steady = NewAgentDetector.evaluate(
            detected: [.claudeCode, .cursor],
            uninstalled: [.cursor],
            known: known,
            setupDone: true,
            remindEnabled: true
        )
        #expect(steady.pending.isEmpty)

        // User installs Antigravity on their Mac.
        let found = NewAgentDetector.evaluate(
            detected: [.claudeCode, .cursor, .antigravity],
            uninstalled: [.cursor, .antigravity],
            known: steady.known,
            setupDone: true,
            remindEnabled: true
        )
        #expect(found.pending == [.antigravity])

        // User dismisses Antigravity reminder: remembered in known, never nags again.
        let ack = NewAgentDetector.acknowledge([.antigravity], known: found.known, pending: found.pending)
        #expect(ack.pending.isEmpty)
        #expect(ack.known.contains("antigravity"))

        let afterDismiss = NewAgentDetector.evaluate(
            detected: [.claudeCode, .cursor, .antigravity],
            uninstalled: [.cursor, .antigravity],
            known: ack.known,
            setupDone: true,
            remindEnabled: true
        )
        #expect(afterDismiss.pending.isEmpty)
    }

    @Test func uninstalledThenReinstalledAgentRemindsAgain() {
        let removed = NewAgentDetector.evaluate(
            detected: [.claudeCode],
            uninstalled: [],
            known: ["claude-code", "antigravity"],
            setupDone: true,
            remindEnabled: true
        )
        #expect(removed.known == ["claude-code"])

        let reinstalled = NewAgentDetector.evaluate(
            detected: [.claudeCode, .antigravity],
            uninstalled: [.antigravity],
            known: removed.known,
            setupDone: true,
            remindEnabled: true
        )
        #expect(reinstalled.pending == [.antigravity])
    }

    @Test func disabledPreferenceSuppressesReminders() {
        let r = NewAgentDetector.evaluate(
            detected: [.claudeCode, .antigravity],
            uninstalled: [.antigravity],
            known: ["claude-code"],
            setupDone: true,
            remindEnabled: false
        )
        #expect(r.pending.isEmpty)
        #expect(r.known == ["claude-code", "antigravity"])
    }
}
