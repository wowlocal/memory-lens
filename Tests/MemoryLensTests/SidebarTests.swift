import AppKit
import Testing
@testable import MemoryLens
@testable import MemoryLensCore
@testable import MemoryLensFleet

@MainActor @Suite(.serialized) struct SidebarTests {
    @Test func overviewAndProgramsRememberDifferentChoices() throws {
        _ = NSApplication.shared
        let suite = "TytoSidebarTests." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        func sidebar(of controller: MainWindowController) throws -> NSSplitViewItem {
            let split = try #require(controller.window?.contentViewController as? NSSplitViewController)
            return try #require(split.splitViewItems.first)
        }

        let window = MainWindowController(preferences: prefs)
        let item = try sidebar(of: window)
        var connections = 0
        window.fleetCoordinator = { connections += 1; return nil }
        #expect(item.isCollapsed)
        window.show(.memory)
        #expect(!item.isCollapsed)
        item.isCollapsed = true
        window.show(.overview)
        #expect(item.isCollapsed)
        item.isCollapsed = false
        window.show(.cpu)
        #expect(item.isCollapsed)
        window.show(.overview)
        #expect(!item.isCollapsed)
        #expect(connections == 0)  // changes in a window not on screen never activate the fleet

        let restored = MainWindowController(preferences: prefs)
        let restoredItem = try sidebar(of: restored)
        #expect(!restoredItem.isCollapsed)
        restoredItem.isCollapsed = true
        let hidden = MainWindowController(preferences: prefs)
        #expect(try sidebar(of: hidden).isCollapsed)
    }

    @Test func summariesShareDemandAndKeepOnlyNeededHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fleet = try Fleet(storage: FleetStorage(directory: directory), deviceName: "Test")
        fleet.discoversMachines = false
        let coordinator = FleetCoordinator(fleet: fleet, linger: .milliseconds(50))
        let a = NSObject(), b = NSObject()
        #expect(!fleet.isActive && !fleet.showsOverview)
        coordinator.sidebarVisibility(true, owner: ObjectIdentifier(a))
        #expect(fleet.isActive && fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.overviewVisibility(.all)
        coordinator.sidebarVisibility(true, owner: ObjectIdentifier(b))
        #expect(fleet.overviewShowsLoad)
        coordinator.overviewVisibility(nil)
        coordinator.sidebarVisibility(false, owner: ObjectIdentifier(a))
        #expect(fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.sidebarVisibility(false, owner: ObjectIdentifier(b))
        #expect(fleet.isActive && !fleet.showsOverview)
        coordinator.overviewVisibility(.memory)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fleet.isActive && fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.overviewVisibility(nil)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!fleet.isActive && !fleet.showsOverview)
    }
}
