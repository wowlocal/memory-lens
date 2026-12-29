import AppKit
import LensWire
import Testing
@testable import MemoryLens
@testable import MemoryLensCore
@testable import MemoryLensFleet

@MainActor @Suite(.serialized) struct SidebarTests {
    @Test func quickReturnsAndImminentTicksReuseAValidReadingOnly() {
        let now = Date.now
        func wait(_ age: TimeInterval?, _ due: TimeInterval) -> Bool {
            MemoryMonitor.canWaitForTimer(lastReading: age.map { now.addingTimeInterval(-$0) },
                                          next: now.addingTimeInterval(due), now: now)
        }
        #expect(!wait(nil, 0.1))
        #expect(wait(0.5, 2.2))
        #expect(wait(3.2, 0.25))
        #expect(!wait(3.2, 2.2))
        #expect(!wait(30, 0.01))
        #expect(!wait(-1, 0.01))
    }

    @Test func sectionEntryMovesOnlyTheIncomingRowsAlongWithTheCards() throws {
        _ = NSApplication.shared
        let backdrop = AmbientBackgroundView()
        let card = NSView()
        card.wantsLayer = true
        backdrop.addSubview(card)
        let rows = CALayer()
        let key = "sectionEntry"
        for forward in [true, false] {
            backdrop.enter(fromTrailing: forward, programRows: rows)
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                #expect(rows.animation(forKey: key) == nil)
                #expect(card.layer?.animation(forKey: key) == nil)
                continue
            }
            let list = try #require(rows.animation(forKey: key) as? CABasicAnimation)
            let content = try #require(card.layer?.animation(forKey: key) as? CABasicAnimation)
            let amount = try #require(list.fromValue as? Double)
            let distance = try #require(content.fromValue as? Double)
            #expect(amount * distance > 0 && abs(amount) < abs(distance))
            #expect((amount > 0) == ((backdrop.userInterfaceLayoutDirection == .leftToRight) == forward))
            #expect(list.duration == content.duration && list.isAdditive)
            #expect(rows.animationKeys() == [key])
            #expect(rows.transform.m41 == 0)
        }
    }

    @Test func switchingResourcesKeepsEachTableWithItsOwnSelection() async throws {
        _ = NSApplication.shared
        let detail = DetailViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 820),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentViewController = detail
        let snapshot = try ProcessSnapshot.build([
            ProcessRecord(pid: 70, parent: 1, path: "/bin/first", name: "first", footprint: 700, compressed: 0, cpu: 3),
            ProcessRecord(pid: 80, parent: 1, path: "/bin/second", name: "second", footprint: 500, compressed: 0, cpu: 1, gpu: 0.9),
        ])
        let gpu = SidebarViewController()
        let cpu = SidebarViewController()
        for (page, list, expected) in [(MachineSection.cpu, cpu, Int32(70)), (.gpu, gpu, 80)] {
            detail.show(page)
            let scroll = try #require(list.view as? NSScrollView)
            let table = try #require(scroll.documentView as? NSTableView)
            scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 540)
            list.waiting("Ждём первый замер…")
            scroll.layoutSubtreeIfNeeded()
            #expect(table.numberOfRows == 2 && table.selectedRow == -1)
            let value = await ProgramList.prepare(snapshot, memory: nil, load: nil, metric: try #require(page.metric),
                                                  query: "", keeping: nil, request: nil)
            let reading = try #require(value)
            let group = try #require(reading.groups.first)
            #expect(group.processes.first?.id == expected)
            list.update(reading, selectedID: group.id, reveal: true)
            detail.processPanel.show(group: group, snapshot: snapshot, query: "", peak: nil, privilegedError: nil)
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(detail.processPanel.revealProcess(expected))
            #expect(table.selectedRow == 1)
            #expect((table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? GroupCellView)?.textField?.stringValue == group.name)
        }
        let previous = detail.processPanel
        for page in [MachineSection.cpu, .memory, .gpu, .cpu, .gpu] {
            detail.show(page)
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(!detail.processPanel.isHidden)
            #expect((detail.processPanel === previous) == (page == .gpu))
            if page != .memory {
                let expected: Int32 = page == .cpu ? 70 : 80
                let list = page == .cpu ? cpu : gpu
                #expect(list.reading?.metric == page.metric)
                #expect(list.displayedSelectionID == snapshot.groupID(containing: expected))
                #expect(detail.processPanel.terminationTargets?.processes.first?.id == expected)
            }
        }
    }

    @Test func toolbarCanReopenTheSidebarWithoutAResponderInsideIt() throws {
        _ = NSApplication.shared
        let suite = "TytoToggleTests." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let controller = MainWindowController(preferences: prefs)
        let window = try #require(controller.window)
        let split = try #require(window.contentViewController as? NSSplitViewController)
        let sidebar = try #require(split.splitViewItems.first)
        let item = try #require(window.toolbar?.items.first { $0.action == #selector(MainWindowController.toggleList(_:)) })
        let action = try #require(item.action)
        #expect(item.target === controller)
        var connections = 0
        controller.fleetCoordinator = { connections += 1; return nil }
        for page in [MachineSection.overview, .cpu, .memory, .gpu, .overview] {
            controller.show(page)
            for _ in 0..<2 {
                let old = sidebar.isCollapsed
                window.makeFirstResponder(nil)
                window.toolbar?.validateVisibleItems()
                #expect(item.isEnabled)
                // Invoke the item's actual action, not the controller method.
                #expect(NSApp.sendAction(action, to: item.target, from: item))
                #expect(sidebar.isCollapsed != old)
            }
        }
        #expect(sidebar.isCollapsed)
        #expect(connections == 0)
    }

    @Test func statusUsesTheOpenResourceAndReportsTheWorstKnownConditionInOverview() {
        let gb: UInt64 = 1_000_000_000
        var sample = SystemSample(uptimeMilliseconds: 10, total: 1000, anonymous: 700, compressed: 20,
                                  wired: 30, files: 100, free: 150, pressure: 1, cpu: 800, diskTotal: 1000 * gb,
                                  diskFree: 30 * gb, diskReclaimable: 300 * gb, gpus: [.init(name: "Graphics", utilization: 95)])
        func status(_ page: MachineSection, work: WorkReport? = nil) -> MachineStatus {
            MachineStatus.reading(page, sample: sample, memory: SystemMemory(sample), terms: .mac, work: work)
        }
        #expect(status(.memory).level == .normal)
        #expect(status(.cpu).level == .elevated)
        #expect(status(.gpu).level == .critical)
        #expect(status(.overview).title == status(.gpu).title)
        #expect(status(.disk).level == .normal)
        sample.diskReclaimable = 70 * gb
        #expect(status(.disk).level == .elevated)
        sample.diskReclaimable = nil
        #expect(status(.disk).level == .critical)
        sample.gpus = []
        #expect(status(.gpu).level == nil)
        #expect(status(.overview).title == status(.disk).title)
        sample.diskFree = 300 * gb
        sample.cpu = nil
        #expect(status(.overview).level == nil)
        sample.cpu = 799
        #expect(status(.overview).level == .normal)
        sample.pressure = 4
        #expect(status(.overview).level == .critical)
        #expect(status(.cpu).level == .normal)
        #expect(status(.agents).level == nil)
        var work = WorkReport(sessions: [.init(kind: "agent"), .init(kind: "agent", state: .ended)])
        #expect(status(.agents, work: work).title == "1 агент")
        work.claims = [.init(id: 1, state: .waiting, resources: [], task: "Build",
                             owner: .init(pid: 8, started: 1), since: 1, expiresAt: 60)]
        #expect(status(.agents, work: work).level == .elevated)
    }

    @Test func programListsKeepTheRequestedPIDWhileFilteringInactiveGroups() async throws {
        let snapshot = try ProcessSnapshot.build([
            ProcessRecord(pid: 222, parent: 1, path: "/bin/quiet", name: "quiet", footprint: 600, compressed: 10, cpu: 0),
            ProcessRecord(pid: 333, parent: 1, path: "/bin/busy", name: "busy", footprint: 300, compressed: 50, cpu: 1)
        ])
        let quiet = try #require(snapshot.groupID(containing: 222))
        let memory = try #require(PhysicalMemory(total: 1400, anonymous: 900, compressed: 100, wired: 100, files: 120, free: 180))
        let cpu = await ProgramList.prepare(snapshot, memory: memory, load: 1, metric: .cpu,
                                            query: "", keeping: quiet, request: "222")
        #expect(cpu?.requestedID == quiet)
        #expect(cpu?.byID[quiet]?.processes.first?.id == 222)
        #expect(cpu?.bands.isEmpty == true)
        let ram = await ProgramList.prepare(snapshot, memory: memory, load: 1, metric: .physical,
                                            query: "", keeping: nil, request: nil)
        #expect(memory.used == 1100)
        #expect(ram?.total == 900)
        #expect(ram?.groups.count == 2)
        #expect(ram?.bands.first?.bytes == 900)
        #expect(ram?.bands.first?.processCount == 2)
        let search = await ProgramList.prepare(snapshot, memory: memory, load: nil, metric: .cpu,
                                               query: "222", keeping: nil, request: nil)
        #expect(search?.groups.map(\.id) == [quiet])
    }

    @Test func memoryCardSeparatesCachedFilesFromMemoryUsed() throws {
        _ = NSApplication.shared
        let gib: UInt64 = 1 << 30
        let memory = try #require(PhysicalMemory(total: 128 * gib, anonymous: 44 * gib, compressed: 0, wired: 7 * gib,
                                                 files: 48 * gib, free: 28 * gib, purgeable: 3 * gib, reusable: 20 * gib))
        let card = RAMCardView()
        card.update(memory)
        func labels(_ view: NSView) -> [String] {
            if let text = view as? NSTextField { return [text.stringValue] }
            return view.subviews.flatMap { labels($0) }
        }
        let lines = labels(card)
        #expect(lines.contains("Занято 52,00 из 128,0 ГиБ"))
        #expect(lines.contains("48,0 ГиБ"))
        #expect(lines.contains { $0.contains("Кэш macOS") && $0.contains("51,00 ГиБ") })
        let older = try #require(PhysicalMemory(total: memory.total, anonymous: memory.anonymous, compressed: 0,
                                                wired: memory.wired, files: memory.files, free: memory.free))
        card.update(older)
        #expect(!labels(card).contains { $0.contains("51,00 ГиБ") })
    }

    @Test func openingAResourceDirectlyDoesNotConstructTheOverview() throws {
        _ = NSApplication.shared
        let suite = "TytoDirectTests." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let controller = MainWindowController(preferences: prefs)
        let split = try #require(controller.window?.contentViewController as? NSSplitViewController)
        let content = try #require(split.splitViewItems.last?.viewController)
        controller.show(.cpu)
        #expect(content.children.count == 1)
        #expect(content.children.first is DetailViewController)
        controller.show(.overview)
        let page = try #require(content.children.first { $0 is OverviewViewController })
        #expect(!page.view.isHidden)
        controller.show(.memory)
        #expect(page.view.isHidden && content.children.count == 2)
    }

    @Test func missingRemoteApplicationsShareOneIcon() {
        _ = NSApplication.shared
        func icon(_ name: String) -> NSImage {
            let path = "/nonexistent/\(name).app"
            return Icons.icon(for: ProcessGroup(id: path, name: name, kind: .app(bundlePath: path), processes: []))
        }
        #expect(icon("One") === icon("Two"))
    }

    @Test func aNewGroupStartsBelowColumnHeadersButLiveReadingsKeepTheScrollPosition() throws {
        _ = NSApplication.shared
        let panel = ProcessPanelView(frame: NSRect(x: 0, y: 0, width: 900, height: 450))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = panel
        panel.setMetric(.cpu)
        let snapshot = try ProcessSnapshot.build((2...41).map { pid in
            let name = pid == 2 ? "single" : "batch"
            return ProcessRecord(pid: Int32(pid), parent: 1, path: "/bin/" + name, name: name,
                                 footprint: 1024, compressed: 0, cpu: 1)
        })
        let single = try #require(snapshot.groups.first { $0.processes.count == 1 })
        let batch = try #require(snapshot.groups.first { $0.processes.count == 39 })
        let scroll = try #require(panel.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try #require(scroll.documentView as? NSTableView)
        let header = try #require(table.headerView)
        func show(_ group: ProcessGroup) {
            panel.show(group: group, snapshot: snapshot, query: "", peak: nil, privilegedError: nil)
            panel.layoutSubtreeIfNeeded()
        }
        func firstRowIsVisible() -> Bool {
            let row = table.convert(table.rect(ofRow: 0), to: panel)
            return row.maxY <= header.convert(header.bounds, to: panel).minY && row.minY >= scroll.frame.minY
        }
        show(single)
        #expect(firstRowIsVisible())
        show(batch)
        #expect(firstRowIsVisible())
        table.scrollRowToVisible(25)
        let offset = scroll.contentView.bounds.origin.y
        #expect(offset > 0)
        show(batch)
        #expect(scroll.contentView.bounds.origin.y == offset)
        show(single)
        #expect(firstRowIsVisible())
        // 640 pt detail pane, minus the card's outer and inner margins.
        window.setContentSize(NSSize(width: 576, height: 450))
        window.contentView?.layoutSubtreeIfNeeded()
        show(batch)
        let last = table.rect(ofColumn: table.numberOfColumns - 1)
        #expect(last.maxX <= table.visibleRect.maxX)
        panel.setMetric(.physical)
        show(single)
        #expect(firstRowIsVisible())
        panel.setMetric(.gpu)
        show(batch)
        #expect(firstRowIsVisible())
    }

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

    @Test func sidebarPickerRestoresItsOwnFocusAndHandlesInvalidValues() throws {
        _ = NSApplication.shared
        let suite = "TytoFocusTests." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let key = "test.sidebar.focus"
        prefs.set(OverviewFocus.disk.rawValue, forKey: OverviewFocus.key)
        func sidebar() -> FleetSidebarViewController {
            FleetSidebarViewController(preferences: prefs, focusKey: key)
        }
        let page = sidebar()
        #expect(page.focus == .all)
        let picker = try #require(page.view.subviews.compactMap { $0 as? GlassSegmentedControl }.first)
        let segments = try #require(picker.accessibilityChildren() as? [NSButton])
        #expect(segments.map(\.title) == OverviewFocus.allCases.map(\.title))
        #expect(picker.selected == 0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 290, height: 750),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = page.view
        for width in [CGFloat(290), 420, 325] {
            window.setContentSize(NSSize(width: width, height: 750))
            page.view.layoutSubtreeIfNeeded()
            for segment in segments {
                let frame = segment.convert(segment.bounds, to: picker)
                #expect(frame.width >= ceil(segment.attributedTitle.size().width) + 6)
                #expect(frame.minX >= 0 && frame.maxX <= picker.bounds.width)
            }
        }
        try #require(segments.count == OverviewFocus.allCases.count)
        for mode in [OverviewFocus.memory, .cpu, .gpu, .disk, .all] {
            let button = segments[mode.place]
            #expect(button.accessibilityPerformPress())
            #expect(picker.selected == mode.place)
            #expect(page.focus == mode && sidebar().focus == mode)
            #expect(prefs.integer(forKey: OverviewFocus.key) == OverviewFocus.disk.rawValue)
        }
        picker.isEnabled = false
        #expect(!segments[1].accessibilityPerformPress())
        #expect(page.focus == .all)
        prefs.set(999, forKey: key)
        #expect(sidebar().focus == .all)
    }

    @Test func summariesShareDemandAndKeepOnlyNeededHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fleet = try Fleet(storage: FleetStorage(directory: directory), deviceName: "Test")
        fleet.discoversMachines = false
        let coordinator = FleetCoordinator(fleet: fleet, linger: .milliseconds(50))
        let a = NSObject(), b = NSObject()
        #expect(!fleet.isActive && !fleet.showsOverview)
        coordinator.sidebarVisibility(.all, owner: ObjectIdentifier(a))
        #expect(fleet.isActive && fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.sidebarVisibility(.cpu, owner: ObjectIdentifier(a))
        #expect(fleet.overviewShowsLoad)
        coordinator.sidebarVisibility(.gpu, owner: ObjectIdentifier(b))
        coordinator.sidebarVisibility(.disk, owner: ObjectIdentifier(a))
        #expect(fleet.overviewShowsLoad)
        coordinator.sidebarVisibility(.memory, owner: ObjectIdentifier(b))
        #expect(fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.overviewVisibility(.all)
        coordinator.sidebarVisibility(.all, owner: ObjectIdentifier(b))
        #expect(fleet.overviewShowsLoad)
        coordinator.overviewVisibility(nil)
        coordinator.sidebarVisibility(nil, owner: ObjectIdentifier(a))
        #expect(fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.sidebarVisibility(nil, owner: ObjectIdentifier(b))
        #expect(fleet.isActive && !fleet.showsOverview)
        coordinator.overviewVisibility(.memory)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fleet.isActive && fleet.showsOverview && !fleet.overviewShowsLoad)
        coordinator.overviewVisibility(nil)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!fleet.isActive && !fleet.showsOverview)
    }
}
