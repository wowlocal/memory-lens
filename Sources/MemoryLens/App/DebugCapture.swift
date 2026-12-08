#if DEBUG
import AppKit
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
        for (index, delay) in [8.0, 12.0].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                capture(window, to: "\(prefix)-\(index).png")
                if index == 1 { NSApp.terminate(nil) }
            }
        }
    }

    private static func capture(_ window: NSWindow, to path: String) {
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
