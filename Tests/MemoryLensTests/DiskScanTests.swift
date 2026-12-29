import AppKit
import LensWire
import Testing
@testable import MemoryLens
@testable import MemoryLensCore
@testable import MemoryLensFleet

@MainActor @Suite(.serialized) struct DiskScanTests {
    @Test func onlyKnownVolumeSizesGiveAnEstimate() {
        let gib: UInt64 = 1 << 30
        for expected: UInt64? in [0, nil] {
            let reading = DiskScanProgress(allocated: gib, expected: expected)
            #expect(reading.fraction == nil)
            #expect(reading.amount == Format.diskBytes(gib))
        }
        let volume = DiskScanProgress(allocated: gib, expected: 4 * gib)
        #expect(volume.fraction == 0.25)
        #expect(volume.amount.contains(" из "))
        let over = DiskScanProgress(allocated: gib * 5, expected: gib * 4)
        #expect(over.fraction == 0.99)
        #expect(!over.amount.contains(" из "))
    }

    /// Drive the same partial frames the disk worker sends, without touching an actual disk.
    @Test func partialResultsExplainNavigationAndRestoreItAfterCompletion() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = try Fleet(storage: FleetStorage(directory: dir), deviceName: "Viewer")
        let machine = RemoteMachine(host: .init(key: [1], name: "Test", port: 7717, addresses: []))
        let controller = DiskViewController(monitor: RemoteMonitor(machine: machine, fleet: fleet), machine: machine)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 980, height: 610), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 980, height: 610))
        let view = controller.view
        func find<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
            if let match = root as? T { return match }
            for child in root.subviews {
                if let match = find(type, in: child) { return match }
            }
            return nil
        }
        func button(_ title: String, in root: NSView) -> NSButton? {
            if let match = root as? NSButton, match.title == title { return match }
            for child in root.subviews {
                if let match = button(title, in: child) { return match }
            }
            return nil
        }
        controller.activate()
        let request = try #require(machine.browsing)
        request.handler(.volumes([.init(path: "/", name: "Mac", total: 160 << 30, free: 32 << 30)],
                                 home: "/Users/test", places: [], lacksAccess: ""))
        let places = try #require(find(DiskPlacesView.self, in: view))
        places.onChoose?(.init(title: "Весь диск", detail: "", symbol: "internaldrive", path: "/", used: 0.8))
        let browse = try #require(machine.browsing)
        let gib: UInt64 = 1 << 30
        let items: [DiskReply.Item] = [
            .init(name: "Users", isFolder: true, allocated: 56 * gib, files: 840_000,
                  inside: [.init(name: "test", isFolder: true, allocated: 56 * gib, files: 840_000)]),
            .init(name: "private", isFolder: true, allocated: 24 * gib, files: 18_000),
            .init(name: "Applications", isFolder: true, allocated: 16 * gib, files: 400_000),
            .init(name: "System", isFolder: true, allocated: 5 * gib, files: 205_000),
            .init(name: "Library", isFolder: true, allocated: 3 * gib, files: 162_000)
        ]
        let files = items.reduce(UInt64(0)) { $0 + $1.files }
        browse.handler(.scanning(files: 23, allocated: 4096, soFar: []))
        browse.handler(.scanning(files: files, allocated: 104 * gib, soFar: items))
        view.layoutSubtreeIfNeeded()
        let scan = try #require(find(DiskScanView.self, in: view))
        let map = try #require(find(TreemapView.self, in: view))
        let table = try #require(find(HoverTableView.self, in: view))
        #expect(!scan.isHidden && !map.opensFolders && !table.canOpen(0))
        #expect(scan.bounds.width > 500 && scan.bounds.height > 8)
        #expect(map.bounds.height > 200 && table.numberOfRows == 5)
        let center = map.convert(NSPoint(x: map.bounds.width * 0.2, y: map.bounds.midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: center, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        map.mouseUp(with: click)
        view.layoutSubtreeIfNeeded()
        let tip = try #require(find(DiskScanHint.self, in: view))
        #expect(tip.bounds.width > 160 && tip.bounds.height > 20)
        #expect(tip.hitTest(.zero) == nil)
        #expect(machine.browsing?.path == "/")
        browse.handler(.scanning(files: 1_700_000, allocated: 105 * gib, soFar: []))
        #expect(!scan.isHidden && table.numberOfRows == 5)
        table.selectRowIndexes([1], byExtendingSelection: false)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        table.keyDown(with: key)
        #expect(machine.browsing?.path == "/")
        #expect(tip.superview != nil)
        let folder = DiskReply.Folder(path: "/", scannedAt: 1, allocated: 104 * gib, files: files, unreadable: 0,
                                      isPartial: false, items: items, omitted: 0, omittedBytes: 0)
        browse.handler(.folder(folder))
        view.layoutSubtreeIfNeeded()
        #expect(scan.isHidden && tip.superview == nil)
        #expect(map.opensFolders && table.canOpen(0))

        // A recount leaves the previous map navigable and Stop restores its counters.
        controller.rescan()
        let recount = try #require(machine.browsing)
        recount.handler(.scanning(files: 500, allocated: gib, soFar: items))
        view.layoutSubtreeIfNeeded()
        #expect(!scan.isHidden && map.opensFolders && table.canOpen(0))
        let messages = scan.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(messages.contains("Показаны предыдущие размеры"))
        let stop = try #require(button("Остановить", in: view))
        stop.performClick(nil)
        #expect(scan.isHidden && machine.browsing == nil)
        #expect(map.opensFolders && table.numberOfRows == 5)

        table.selectRowIndexes([1], byExtendingSelection: false)
        table.keyDown(with: key)
        #expect(machine.browsing?.path == "/private")

        // No estimated total. Partial items may arrive with the very first update.
        let child = try #require(machine.browsing)
        let partial = [DiskReply.Item(name: "var", isFolder: true, allocated: 8 * gib, files: 4)]
        child.handler(.scanning(files: 4, allocated: 8 * gib, soFar: partial))
        view.layoutSubtreeIfNeeded()
        #expect(!scan.isHidden && !map.opensFolders && !table.canOpen(0))
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: key)
        #expect(tip.superview != nil)
        stop.performClick(nil)
        #expect(scan.isHidden && tip.superview == nil && machine.browsing == nil)
        child.handler(.scanning(files: 8, allocated: 9 * gib, soFar: partial))
        #expect(scan.isHidden)
    }
}
