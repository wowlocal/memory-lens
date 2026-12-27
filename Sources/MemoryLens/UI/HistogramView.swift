import AppKit
import MemoryLensFleet

/// The load of the last ten minutes, a bar for every few seconds, from 0 to 100 %. The pale part
/// is what was free; where there is nothing at all, nobody measured.
final class HistogramView: NSView {
    var bars = LoadBars.empty { didSet { if bars != oldValue { fit() } } }
    var color = NSColor.systemBlue { didSet { needsDisplay = true } }
    private var fitted: [Double?] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // While a column widens, the finished picture stretches instead of being drawn every frame.
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        let isNew = newSize != frame.size
        super.setFrameSize(newSize)
        guard isNew else { return }
        needsDisplay = true
        fit()
    }

    /// Draws again only if a bar really looks different.
    private func fit() {
        let next = bars.fitted(to: bounds.width)
        guard next != fitted else { return }
        fitted = next
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !fitted.isEmpty else { return }
        let pitch = bounds.width / CGFloat(fitted.count), width = max(1, pitch - max(1, (pitch * 0.25).rounded()))
        let radius = min(2, width / 2)
        let tracks = NSBezierPath(), fills = NSBezierPath()
        for (index, value) in fitted.enumerated() {
            guard let value else { continue }
            var bar = NSRect(x: CGFloat(index) * pitch, y: 0, width: width, height: bounds.height)
            tracks.appendRoundedRect(bar, xRadius: radius, yRadius: radius)
            // An idle machine is still there.
            bar.size.height = max(1.5, bounds.height * min(1, value))
            fills.appendRoundedRect(bar, xRadius: min(radius, bar.height / 2), yRadius: min(radius, bar.height / 2))
        }
        color.withAlphaComponent(0.13).setFill()
        tracks.fill()
        color.setFill()
        fills.fill()
    }
}
