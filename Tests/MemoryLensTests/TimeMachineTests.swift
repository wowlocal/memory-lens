import AppKit
import Testing
@testable import MemoryLens

/// All operations including reads are substituted. The test target can
/// never invoke tmutil or touch the Mac's actual restore points.
private final class FakeSnapshots: @unchecked Sendable {
    let first = "com.apple.TimeMachine.2026-12-27-121500.local"
    let next = "com.apple.TimeMachine.2026-12-28-113700.local"
    let lock = NSLock()
    var pending = false
    var status = "Running = 0;"
    var count = 2
    var different = false
    var denied = false
    var date = "2026-12-28-100401"
    var loseReport = false
    var changes: [[String]] = []
    var tool: TimeMachine {
        TimeMachine(run: { [self] arguments in
            try lock.withLock {
                let result: String
                switch arguments {
                case ["status"]:
                    if loseReport && !changes.isEmpty { throw TimeMachine.Problem.unavailable }
                    result = "Backup session status:\n{\n  \(pending ? "Running = 1;" : status)\n}"
                case ["latestbackup", "-t"]: result = date
                case ["listlocalsnapshots", "/"]:
                    let names = different ? [next, "com.apple.TimeMachine.2026-12-28-113800.local"] : [first, next]
                    result = "Snapshots for volume group containing disk /:\ncom.apple.os.update-test\n"
                        + names.prefix(count).joined(separator: "\n")
                default:
                    changes.append(arguments)
                    if denied { return .init(status: 80, text: "Operation not permitted") }
                    count = arguments.first == "thinlocalsnapshots" ? 1 : 0
                    result = ""
                }
                return .init(status: 0, text: result + "\n")
            }
        }, readFree: { 41 << 30 })
    }
}

@Test func timeMachineGoalsAreLocalAndLimitedToKnownArguments() throws {
    let fake = FakeSnapshots(), tool = fake.tool
    let review = try tool.review()
    #expect(review.snapshots == [fake.first, fake.next])
    #expect(tool.lastBackup() != nil && fake.changes.isEmpty)
    for goal in TimeMachine.Goal.allCases where goal != .all {
        #expect(goal.arguments == ["thinlocalsnapshots", "/", String(UInt64(goal.rawValue) << 30), "1"])
    }
    let after = try tool.clean(.hundred, confirmed: review)
    #expect(after.snapshots.count == 1)
    #expect(fake.changes == [["thinlocalsnapshots", "/", "107374182400", "1"]])
    let empty = try tool.clean(.all, confirmed: after)
    #expect(empty.snapshots.isEmpty && fake.changes.last == ["deletelocalsnapshots", "/"])
    #expect(throws: TimeMachine.Problem.changed) { try tool.clean(.all, confirmed: empty) }
    #expect(fake.changes.count == 2)
}

@Test func timeMachineRejectsNewSnapshotsBusyOrUnknownBackups() throws {
    let fake = FakeSnapshots(), tool = fake.tool
    let review = try tool.review()
    fake.pending = true
    #expect(throws: TimeMachine.Problem.backupInProgress) { try tool.clean(.all, confirmed: review) }
    fake.pending = false
    fake.different = true
    #expect(throws: TimeMachine.Problem.changed) { try tool.clean(.all, confirmed: review) }
    fake.status = "Unclear"
    #expect(throws: TimeMachine.Problem.unavailable) { try tool.clean(.ten, confirmed: review) }
    fake.date = "Unknown"
    #expect(tool.lastBackup() == nil && fake.changes.isEmpty)
}

@Test func timeMachineDoesNotRetryAnUncertainOperation() throws {
    for denied in [true, false] {
        let fake = FakeSnapshots(), tool = fake.tool
        let review = try tool.review()
        fake.denied = denied
        fake.loseReport = !denied
        let error = denied ? TimeMachine.Problem.denied : .unavailableAfterCleanup
        #expect(throws: error) { try tool.clean(.all, confirmed: review) }
        #expect(fake.changes.count == 1)
    }
}

@MainActor @Test func timeMachineConfirmationDefaultsToCancelAndNamesTheMac() {
    _ = NSApplication.shared
    for choice in [TimeMachine.Goal.ten, .all] {
        let alert = TimeMachinePanel.confirmation(for: choice, count: 3, name: "Mac Studio")
        #expect(alert.messageText.contains("Mac Studio"))
        #expect(alert.buttons.count == 2)
        #expect(alert.buttons.first?.title == "Отмена" && alert.buttons.first?.keyEquivalent == "\r")
        #expect(alert.buttons.last?.hasDestructiveAction == true && alert.buttons.last?.keyEquivalent == "")
        #expect(alert.window.defaultButtonCell === alert.buttons.first?.cell)
    }
}
