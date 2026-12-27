#if DEBUG
import AppKit
import LensWire
import MemoryLensFleet
import MemoryLensCore

/// Debug builds only: `MEMORY_LENS_CAPTURE=/path/prefix` writes PNGs of the app's own window,
/// so the UI can be reviewed without Screen Recording permission.
/// `MEMORY_LENS_APPEARANCE=dark|light` forces an appearance.
@MainActor
enum DebugCapture {
    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    static func install(window: NSWindow) {
        let environment = ProcessInfo.processInfo.environment
        switch environment["MEMORY_LENS_APPEARANCE"] {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        guard let prefix = environment["MEMORY_LENS_CAPTURE"] else { return }
        if environment["MEMORY_LENS_TOUR"] != nil {
            Task {
                if environment["MEMORY_LENS_FLEET"] == nil, !Fleet.isDemo, let controller = window.windowController as? MainWindowController {
                    await tour(controller, prefix: prefix)
                    NSApp.terminate(nil)
                }
            }
            return
        }
        for (index, delay) in [8.0, 18.0].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                capture(window, to: "\(prefix)-\(index).png")
                if index == 1 { NSApp.terminate(nil) }
            }
        }
    }

    /// `MEMORY_LENS_TOUR=1` captures every section of a window. The disk section starts a scan of
    /// `MEMORY_LENS_FOLDER`.
    static func tour(_ controller: MainWindowController, prefix: String) async {
        // `MEMORY_LENS_COST=15` measures what each section costs instead, over that many seconds.
        if let seconds = ProcessInfo.processInfo.environment["MEMORY_LENS_COST"].flatMap(Double.init) {
            for section in MachineSection.allCases {
                controller.show(section)
                try? await Task.sleep(for: .seconds(4))
                let before = cpuSeconds()
                try? await Task.sleep(for: .seconds(seconds))
                NSLog("cost of section %d: %.2f%% of a core", section.rawValue, (cpuSeconds() - before) / seconds * 100)
            }
            return
        }
        for section in MachineSection.allCases {
            controller.show(section)
            try? await Task.sleep(for: .seconds(section == .disk ? 2 : 5))
            if section == .disk, let folder = ProcessInfo.processInfo.environment["MEMORY_LENS_FOLDER"] {
                if let window = controller.window { capture(window, to: "\(prefix)-start.png") }
                if ProcessInfo.processInfo.environment["MEMORY_LENS_LIMITED"] != nil, let window = controller.window {
                    controller.openAccess()
                    for name in ["remote", "local"] {
                        if name == "local" { DiskAccessPanel.showLocal(over: window) {} }
                        try? await Task.sleep(for: .seconds(2))
                        guard let sheet = window.attachedSheet else { continue }
                        capture(sheet, to: "\(prefix)-access-\(name).png")
                        window.endSheet(sheet)
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                controller.openFolder(folder)
                try? await Task.sleep(for: .seconds(2))
                if let window = controller.window { capture(window, to: "\(prefix)-scan.png") }
                try? await Task.sleep(for: .seconds(10))
            }
            if let window = controller.window {
                NSLog("section \(section.rawValue): window \(window.frame.size), wants \(controller.widest())")
                capture(window, to: "\(prefix)-\(section.rawValue).png")
            }
        }
    }

    /// `MEMORY_LENS_FLEET=link link…` pairs with agents, then captures the overview, and
    /// `MEMORY_LENS_SELECT=name` one machine's window. Use a scratch `HOME`.
    static func showFleet(_ coordinator: FleetCoordinator) {
        let environment = ProcessInfo.processInfo.environment
        coordinator.showOverview()
        if Fleet.isDemo, environment["MEMORY_LENS_TOUR"] != nil, let window = NSApp.windows.first(where: { $0.windowController is FleetWindowController }) {
            window.setContentSize(NSSize(width: 1120, height: 690))
        }
        Task {
            for text in (environment["MEMORY_LENS_FLEET"] ?? "").split(separator: " ") {
                do {
                    if let address = SSHAddress(String(text)) { try await coordinator.fleet.pair(over: address) }
                    if let link = PairingLink(String(text)) { try await coordinator.fleet.pair(link) }
                } catch { NSLog("pairing failed: \(error)") }
            }
            try? await Task.sleep(for: .seconds(4))
            guard let prefix = environment["MEMORY_LENS_CAPTURE"] else { return }
            if let window = NSApp.windows.first(where: { $0.windowController is FleetWindowController }) {
                capture(window, to: "\(prefix)-fleet.png")
                if environment["MEMORY_LENS_FOCUS"] != nil {
                    await focusTour(window, prefix: prefix)
                    return NSApp.terminate(nil)
                }
            }
            guard let machine = coordinator.fleet.machines.first(where: { $0.name == environment["MEMORY_LENS_SELECT"] }) else { return }
            coordinator.open(machine)
            if Fleet.isDemo, let window = NSApp.windows.first(where: { ($0.windowController as? MainWindowController)?.machine === machine }) {
                window.setFrame(NSRect(x: 60, y: 60, width: 1280, height: 800), display: true)
                window.makeKeyAndOrderFront(nil)
            }
            if environment["MEMORY_LENS_TOUR"] != nil,
               let controller = NSApp.windows.lazy.compactMap({ $0.windowController as? MainWindowController }).first(where: { $0.machine === machine }) {
                await tour(controller, prefix: "\(prefix)-remote")
                return NSApp.terminate(nil)
            }
            try? await Task.sleep(for: .seconds(5))
            if let window = NSApp.windows.first(where: { ($0.windowController as? MainWindowController)?.machine === machine }) {
                capture(window, to: "\(prefix)-machine.png")
            }
        }
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return [usage.ru_utime, usage.ru_stime].reduce(0) { $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1e6 }
    }

    static func capture(_ window: NSWindow, to path: String) {
        // Off-screen render of the view tree: works while the window is covered, without glass.
        if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            let viewsPath = path.replacingOccurrences(of: ".png", with: "-views.png")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: viewsPath))
        }
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow = 8, kCGWindowImageBoundsIgnoreFraming = 1
        guard let image = create(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue() else {
            NSLog("capture failed")
            return
        }
        let bitmap = NSBitmapImageRep(cgImage: image)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif
