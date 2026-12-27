#if DEBUG
import AppKit
import MemoryLensFleet

extension DebugCapture {
    /// `MEMORY_LENS_FOCUS=900x560` captures the overview with every focus at that size, twice
    /// during a change and once with a row chosen from the keyboard.
    static func focusTour(_ window: NSWindow, prefix: String) async {
        guard let controller = window.windowController as? FleetWindowController else { return }
        let size = (ProcessInfo.processInfo.environment["MEMORY_LENS_FOCUS"] ?? "").split(separator: "x").compactMap { Double($0) }
        if size.count == 2 { window.setFrame(NSRect(x: 80, y: 120, width: size[0], height: size[1]), display: true) }
        for focus in OverviewFocus.allCases {
            controller.setFocus(focus)
            try? await Task.sleep(for: .seconds(1.5))
            capture(window, to: "\(prefix)-focus-\(focus).png")
        }
        controller.setFocus(.cpu)
        for step in 1...2 {
            try? await Task.sleep(for: .milliseconds(90))
            capture(window, to: "\(prefix)-change-\(step).png")
        }
        controller.selectForCapture()
        try? await Task.sleep(for: .seconds(1))
        capture(window, to: "\(prefix)-selected.png")
    }
}
#endif
