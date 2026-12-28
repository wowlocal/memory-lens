#if os(iOS)
import MemoryLensCore
import SwiftUI
import UIKit

/// One path per continuous piece of the recording. The cursor is a separate
/// layer, so dragging over a day of readings never redraws the plot itself.
struct UsagePlot: UIViewRepresentable {
    struct Point: Equatable {
        let time: TimeInterval
        let value: Double
        var segment = 0
    }

    /// A month has thousands of points, and a phone some hundreds of pixels. The lowest and the
    /// highest of neighbors stay, so that no peak is lost.
    private static func drawn(_ points: [Point], atMost limit: Int = 320) -> [Point] {
        guard points.count > limit else { return points }
        let size = (points.count * 2 + limit - 1) / limit
        return stride(from: 0, to: points.count, by: size).flatMap { start -> [Point] in
            let part = points[start..<min(start + size, points.count)]
            // The ends of a gap must stay where they are.
            guard let first = part.first, let last = part.last, first.segment == last.segment else { return Array(part) }
            guard let low = part.min(by: { $0.value < $1.value }), let high = part.max(by: { $0.value < $1.value }), low.time != high.time else { return [first] }
            return low.time < high.time ? [low, high] : [high, low]
        }
    }

    /// Selection uses the original recording, including points between the
    /// extrema drawn on a small screen.
    static func nearest(_ time: TimeInterval, in points: [Point]) -> Int? {
        guard !points.isEmpty else { return nil }
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        if lo == 0 { return 0 }
        if lo == points.count || time - points[lo - 1].time <= points[lo].time - time { return lo - 1 }
        return lo
    }

    enum Scale { case compact, minutes, day, month }
    let points: [Point]
    let range: ClosedRange<TimeInterval>
    let scale: Scale
    let color: Color
    let label: String
    @Binding var selected: TimeInterval?

    func makeUIView(context: Context) -> PlotView { PlotView(frame: .zero) }

    func updateUIView(_ view: PlotView, context: Context) {
        view.update(self)
    }

    final class PlotView: UIView, UIGestureRecognizerDelegate {
        private let cursor = CALayer()
        private var plot: UsagePlot?
        private var lastSelection: TimeInterval?
        private var gridColor: UIColor { .separator }
        private var chart: CGRect {
            let compact = plot?.scale == .compact
            return CGRect(x: 0, y: compact ? 2 : 8, width: max(1, bounds.width - (compact ? 5 : 42)),
                          height: max(1, bounds.height - (compact ? 4 : 32)))
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            contentMode = .redraw
            isAccessibilityElement = true
            accessibilityTraits = [.adjustable, .updatesFrequently]
            cursor.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
            layer.addSublayer(cursor)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(point(_:))))
            let pan = UIPanGestureRecognizer(target: self, action: #selector(point(_:)))
            pan.delegate = self
            addGestureRecognizer(pan)
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (self: PlotView, _) in
                self.setNeedsDisplay()
                self.setNeedsLayout()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func update(_ next: UsagePlot) {
            let changed = plot?.range != next.range || plot?.scale != next.scale || plot?.color != next.color || plot?.points != next.points
            plot = next
            if changed { setNeedsDisplay() }
            if changed || lastSelection != next.selected {
                lastSelection = next.selected
                accessibilityLabel = next.label
                accessibilityValue = nearest(next.selected ?? next.range.upperBound).map { Format.percent($0.value) } ?? "Нет данных"
                setNeedsLayout()
            }
        }

        private func nearest(_ time: TimeInterval) -> Point? {
            guard let plot, let index = UsagePlot.nearest(time, in: plot.points) else { return nil }
            return plot.points[index]
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: self)
            return abs(velocity.x) > abs(velocity.y)
        }

        @objc private func point(_ gesture: UIGestureRecognizer) {
            guard let plot else { return }
            let fraction = min(1, max(0, gesture.location(in: self).x / chart.width))
            let time = plot.range.lowerBound + fraction * (plot.range.upperBound - plot.range.lowerBound)
            if gesture is UITapGestureRecognizer, let old = plot.selected, abs(x(of: old, in: plot) - fraction * chart.width) < 10 {
                plot.selected = nil
            } else if let point = nearest(time), point.time != plot.selected {
                plot.selected = point.time
            }
        }

        override func accessibilityIncrement() {
            guard let plot else { return }
            plot.selected = plot.points.first { $0.time > (plot.selected ?? -.infinity) }?.time ?? plot.points.last?.time
        }

        override func accessibilityDecrement() {
            guard let plot else { return }
            plot.selected = plot.points.last { $0.time < (plot.selected ?? .infinity) }?.time ?? plot.points.first?.time
        }

        override func accessibilityActivate() -> Bool {
            guard let plot, !plot.points.isEmpty else { return false }
            plot.selected = plot.selected == nil ? plot.points.last?.time : nil
            return true
        }

        private func x(of time: TimeInterval, in plot: UsagePlot) -> CGFloat {
            chart.width * (time - plot.range.lowerBound) / max(0.001, plot.range.upperBound - plot.range.lowerBound)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let plot, let time = plot.selected, let point = nearest(time) else {
                cursor.isHidden = true
                return
            }
            cursor.backgroundColor = UIColor.secondaryLabel.cgColor
            cursor.frame = CGRect(x: x(of: point.time, in: plot), y: chart.minY, width: 1, height: chart.height)
            cursor.isHidden = false
        }

        override func draw(_ rect: CGRect) {
            guard let plot, let context = UIGraphicsGetCurrentContext() else { return }
            let box = chart, compact = plot.scale == .compact
            let text: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: UIColor.secondaryLabel,
            ]
            context.setLineWidth(1 / max(1, traitCollection.displayScale))
            context.setStrokeColor(gridColor.cgColor)
            for step in (compact ? [0, 2] : [0, 1, 2]) {
                let y = box.maxY - CGFloat(step) * box.height / 2
                context.move(to: CGPoint(x: 0, y: y))
                context.addLine(to: CGPoint(x: box.maxX, y: y))
                if !compact {
                    ("\(step * 50) %" as NSString).draw(at: CGPoint(x: box.maxX + 5, y: y - 7), withAttributes: text)
                }
            }
            if !compact {
                let steps = min(6, max(1, Int(box.width / 74)))
                for step in 0...steps {
                    let fraction = Double(step) / Double(steps)
                    let date = Date(timeIntervalSince1970: plot.range.lowerBound + fraction * (plot.range.upperBound - plot.range.lowerBound))
                    let label = (plot.scale == .month ? Format.day(date) : Format.clock(date)) as NSString
                    let width = label.size(withAttributes: text).width
                    let x = fraction * box.width
                    label.draw(at: CGPoint(x: max(0, min(box.width - width, x - width / 2)), y: box.maxY + 6), withAttributes: text)
                    context.move(to: CGPoint(x: x, y: box.minY))
                    context.addLine(to: CGPoint(x: x, y: box.maxY))
                }
            }
            context.strokePath()
            let color = UIColor(plot.color)
            context.setStrokeColor(color.cgColor)
            context.setFillColor(color.withAlphaComponent(0.16).cgColor)
            context.setLineWidth(2)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.clip(to: box.insetBy(dx: 0, dy: -1))
            let line = CGMutablePath(), area = CGMutablePath()
            let points = UsagePlot.drawn(plot.points)
            var first = 0
            while first < points.count {
                let group = points[first].segment
                var index = first
                while index < points.count, points[index].segment == group {
                    let point = points[index]
                    let pos = CGPoint(x: x(of: point.time, in: plot), y: box.maxY - box.height * min(1, max(0, point.value)))
                    if first == index {
                        line.move(to: pos)
                        area.move(to: CGPoint(x: pos.x, y: box.maxY))
                    }
                    line.addLine(to: pos)
                    area.addLine(to: pos)
                    index += 1
                }
                area.addLine(to: CGPoint(x: area.currentPoint.x, y: box.maxY))
                area.closeSubpath()
                first = index
            }
            context.addPath(area)
            context.fillPath()
            context.addPath(line)
            context.strokePath()
        }
    }
}
#endif
