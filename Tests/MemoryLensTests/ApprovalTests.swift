import AppKit
import LensWire
import Testing
@testable import MemoryLens
@testable import MemoryLensFleet

@MainActor @Suite(.serialized) struct ApprovalTests {
    @Test func copiedCommandsContainOnlyTheCodeAndTheSelectedDuration() {
        let pending = ControlPermission.pending(code: "0123aBCd4567")
        #expect(ApprovalCommand.hour.text(for: pending) == "tyto-agent control allow 0123abcd4567")
        #expect(ApprovalCommand.always.text(for: pending) == "tyto-agent control allow 0123abcd4567 --always")
        #expect(ApprovalCommand.code.text(for: pending) == "0123abcd4567")
        for option in ApprovalCommand.allCases {
            for invalid in [ControlPermission.off, .denied, .allowed(until: 0), .pending(code: "0123456789ab\n"),
                            .pending(code: "ab12;echo hi"), .pending(code: "a1b2"), .pending(code: "abcdefg00000")] {
                #expect(option.text(for: invalid) == nil)
            }
            #expect(option.text(for: nil) == nil)
        }
    }

    @Test func inboxShowsOnlyLivePendingRequests() {
        let rows = """
        [{"id":"000000000001","scope":2,"decision":"pending","name":"iPad","until":1599},
         {"id":"000000000002","scope":1,"decision":"allowed","name":"Mac","until":0},
         {"id":"000000000003","scope":1,"decision":"pending","name":"Phone","until":1010},
         {"id":"000000000004","scope":2,"decision":"denied","name":"Other","until":1010},
         {"id":"000000000005","scope":1,"decision":"pending","name":"Late","until":1000},
         {"id":"000000000006","scope":1,"decision":"pending","name":"Future","until":1601},
         {"id":"nothex123456","scope":1,"decision":"pending","name":"Invalid","until":1010}]
        """
        let data = Data(rows.utf8)
        let items = LocalControlInbox.pending(in: data, now: 1000)
        #expect(items.map(\.scope) == [.processes, .files])
        #expect(items.map(\.name) == ["Phone", "iPad"])
        #expect(LocalControlInbox.pending(in: data, now: 1601).isEmpty)
        #expect(LocalControlInbox.pending(in: Data("invalid".utf8), now: 1000).isEmpty)
    }

    @Test func localToolbarHasAnAccessibleControlEntry() throws {
        _ = NSApplication.shared
        let controller = MainWindowController()
        let toolbar = try #require(controller.window?.toolbar)
        let button = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "remoteControl" })
        #expect(button.label == "Доступ к этому Mac")
        #expect(button.target === controller.localInbox)
        #expect(button.badge == nil)
    }
}
