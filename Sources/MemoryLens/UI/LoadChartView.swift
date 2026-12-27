import AppKit
import MemoryLensCore

/// Load over time as one filled line from 0 to 100 %. A break in the line means there is no
/// record: the machine slept, was off, or nobody was measuring.
final class LoadChartView: NSView {
    struct Point {
        /// Seconds since 1970, at the end of the period.
        let time: TimeInterval
        let value: Double
        let peak: Double?
    }

    var color = NSColor.systemBlue { didSet { needsDisplay = true } }
    /// Called with the point under the pointer, or nil when it leaves.
    var onHover: ((Int?) -> Void)?

    private var points: [Point] = []
    private var range: ClosedRange<TimeInterval> = 0...1
    private var longestStep: TimeInterval = 1
    private var hovered: Int?

    private static let axisHeight: CGFloat = 15
    private static let labelWidth: CGFloat = 34

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `longestStep` is the longest distance between neighbors that still belong together.
    func update(_ points: [Point], range: ClosedRange<TimeInterval>, longestStep: TimeInterval) {
        self.points = points
        self.range = range
        self.longestStep = longestStep
        hovered = hovered.flatMap { points.indices.contains($0) ? $0 : nil }
        needsDisplay = true
    }

    private var plot: NSRect {
        NSRect(x: 0, y: Self.axisHeight, width: max(1, bounds.width - Self.labelWidth), height: max(1, bounds.height - Self.axisHeight - 6))
    }

    private func position(_ time: TimeInterval, _ value: Double) -> NSPoint {
        let plot = plot
        return NSPoint(x: plot.minX + plot.width * (time - range.lowerBound) / (range.upperBound - range.lowerBound),
                       y: plot.minY + plot.height * min(1, max(0, value)))
    }

    override func draw(_ dirtyRect: NSRect) {
        let plot = plot
        let text: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                                   .foregroundColor: NSColor.tertiaryLabelColor]
        for (share, label) in [(0.0, "0 %"), (0.5, "50 %"), (1.0, "100 %")] {
            let y = plot.minY + plot.height * share
            NSColor.separatorColor.setFill()
            NSRect(x: plot.minX, y: y.rounded() - 0.5, width: plot.width, height: 1).fill()
            label.draw(at: NSPoint(x: plot.maxX + 5, y: y - 7), withAttributes: text)
        }
        drawTimes(text)

        // Many points can fall on one pixel. The path would hide them, not lose time on them.
        let line = NSBezierPath(), peaks = NSBezierPath()
        line.lineWidth = 2
        line.lineJoinStyle = .round
        var start: NSPoint?, last: Point?
        func close(at point: Point?) {
            guard let start, let point else { return }
            let end = position(point.time, 0)
            guard let area = (segment.copy() as? NSBezierPath) else { return }
            area.line(to: end)
            area.line(to: NSPoint(x: start.x, y: plot.minY))
            area.close()
            color.withAlphaComponent(0.16).setFill()
            area.fill()
        }
        var segment = NSBezierPath()
        for point in points {
            let place = position(point.time, point.value)
            if let previous = last, point.time - previous.time <= longestStep {
                segment.line(to: place)
            } else {
                close(at: last)
                line.append(segment)
                segment = NSBezierPath()
                segment.move(to: place)
                start = place
            }
            if let peak = point.peak, peak > point.value + 0.02 {
                peaks.move(to: position(point.time, point.value))
                peaks.line(to: position(point.time, peak))
            }
            last = point
        }
        close(at: last)
        line.append(segment)
        color.withAlphaComponent(0.35).setStroke()
        peaks.lineWidth = 1
        peaks.stroke()
        color.setStroke()
        line.stroke()

        if let hovered {
            let point = points[hovered], place = position(point.time, point.value)
            NSColor.secondaryLabelColor.setFill()
            NSRect(x: place.x.rounded() - 0.5, y: plot.minY, width: 1, height: plot.height).fill()
            let dot = NSBezierPath(ovalIn: NSRect(x: place.x - 4, y: place.y - 4, width: 8, height: 8))
            color.setFill()
            dot.fill()
            NSColor.windowBackgroundColor.setStroke()
            dot.lineWidth = 2
            dot.stroke()
        }
    }

    private func drawTimes(_ attributes: [NSAttributedString.Key: Any]) {
        let length = range.upperBound - range.lowerBound
        let calendar = Calendar.current
        let (component, count): (Calendar.Component, Int) = length > 3 * 86_400 ? (.day, 5) : length > 7200 ? (.hour, 4) : (.minute, 2)
        // Round moments of the person's own day, not multiples since 1970.
        var date = calendar.dateInterval(of: component == .day ? .day : component == .hour ? .day : .hour, for: Date(timeIntervalSince1970: range.lowerBound))?.start ?? .now
        while date.timeIntervalSince1970 < range.upperBound {
            defer { date = calendar.date(byAdding: component, value: count, to: date) ?? .distantFuture }
            let time = date.timeIntervalSince1970
            guard time >= range.lowerBound else { continue }
            let label = component == .day ? Format.day(date) : Format.clock(date)
            let size = label.size(withAttributes: attributes), x = position(time, 0).x
            guard x + size.width / 2 < plot.maxX, x - size.width / 2 > 0 else { continue }
            label.draw(at: NSPoint(x: x - size.width / 2, y: 0), withAttributes: attributes)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let plot = plot, x = convert(event.locationInWindow, from: nil).x
        guard !points.isEmpty, x <= plot.maxX else { return hover(nil) }
        let time = range.lowerBound + (range.upperBound - range.lowerBound) * Double((x - plot.minX) / plot.width)
        let next = points.partitioningIndex { $0.time >= time }
        let nearest = [next - 1, next].filter(points.indices.contains).min { abs(points[$0].time - time) < abs(points[$1].time - time) }
        // Over a gap there is nothing to tell.
        hover(nearest.flatMap { abs(points[$0].time - time) <= max(longestStep, (range.upperBound - range.lowerBound) / 100) ? $0 : nil })
    }

    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(_ index: Int?) {
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
        onHover?(index)
    }
}

extension Array {
    /// The first index whose element satisfies a condition that holds from there to the end.
    func partitioningIndex(where condition: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if condition(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
