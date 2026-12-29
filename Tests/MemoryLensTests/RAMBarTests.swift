import AppKit
import Testing
@testable import MemoryLens
@testable import MemoryLensCore

@MainActor @Suite(.serialized) struct RAMBarTests {
    private func memory(_ value: UInt64) throws -> PhysicalMemory {
        try #require(PhysicalMemory(total: 1000, anonymous: value, compressed: 20,
                                    wired: 80, files: 400, free: 500 - value))
    }

    @Test func firstReadingAfterEmptyLayoutRevealsOnlyWidth() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let bar = RAMBarView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        window.contentView?.addSubview(bar)
        bar.layoutSubtreeIfNeeded()
        bar.update(try memory(300))
        let track = try #require(bar.layer?.sublayers?.first)
        #expect(track.anchorPoint == .zero)
        #expect(track.bounds.size == bar.bounds.size)
        let slices = try #require(track.sublayers)
        #expect(slices.count == RAMSegment.all.count)
        for part in slices {
            #expect(part.frame.minY == 0 && part.frame.height == 30)
            #expect(part.animationKeys()?.isEmpty != false)
        }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let start = try #require(track.animation(forKey: "bounds.size.width") as? CABasicAnimation)
            #expect(start.keyPath == "bounds.size.width")
            #expect((start.fromValue as? NSNumber)?.doubleValue == 0)
            #expect((start.toValue as? NSNumber)?.doubleValue == 500)
        }
        bar.update(try memory(350))
        #expect(slices[0].frame.width == 173)
        for part in slices {
            let keys = part.animationKeys() ?? []
            #expect(keys.allSatisfy { $0 == "bounds.size.width" || $0 == "position.x" })
            #expect(part.frame.height == 30)
        }
        bar.frame.size = CGSize(width: 350, height: 18)
        bar.needsLayout = true
        bar.layoutSubtreeIfNeeded()
        #expect(track.bounds.size == bar.bounds.size)
        #expect(track.animationKeys()?.isEmpty != false)
        for part in slices {
            #expect(part.frame.height == 18)
            #expect(part.animationKeys()?.isEmpty != false)
        }
    }

    @Test func processUsageNeverAnimatesHeightOrVerticalPosition() throws {
        _ = NSApplication.shared
        let bar = ShareBarView(frame: NSRect(x: 0, y: 0, width: 120, height: 4))
        bar.setFraction(0.7, animated: true)
        let fill = try #require(bar.layer?.sublayers?.first)
        #expect(fill.frame == NSRect(x: 0, y: 0, width: 84, height: 4))
        let keys = fill.animationKeys() ?? []
        #expect(keys.allSatisfy { $0 == "bounds.size.width" })
        bar.setFraction(0.1, animated: false)
        #expect(fill.frame == NSRect(x: 0, y: 0, width: 12, height: 4))
        #expect(fill.animationKeys()?.isEmpty != false)
    }
}
