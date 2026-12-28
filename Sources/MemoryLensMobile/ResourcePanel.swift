#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI
import UIKit

/// One reusable drawing surface for the four measurements on a fleet row.
/// The row, navigation and disclosure remain native SwiftUI controls.
struct ResourcePanel: View {
    let source: ResourceSource
    let focus: OverviewFocus
    var single = false
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    struct Item: Equatable {
        let section: MachineSection
        let reading: ResourceReading
        let bars: LoadBars?
    }

    private var items: [Item] {
        let sections = single ? focus.section.map { [$0] } ?? [] : MachineSection.resources
        return sections.map { section in
            let showBars = section == .cpu || section == .gpu
            let bars = showBars && focus.form(of: section) != .brief ? source.bars(section) : nil
            let reading = source.reading(section)
            let shown = bars.map { reading.adding($0, namesPeriod: source.isTotal && focus == .all) } ?? reading
            return Item(section: section, reading: shown, bars: bars)
        }
    }

    var body: some View {
        let panel = Panel(items: items, focus: focus, single: single, total: source.isTotal, scale: scale)
        panel.frame(maxWidth: .infinity).frame(height: panel.height * scale)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(panel.items.map { $0.section.title + " " + $0.reading.spoken }.joined(separator: ", "))
    }

    private struct Panel: UIViewRepresentable, Equatable {
        let items: [Item]
        let focus: OverviewFocus
        let single: Bool
        let total: Bool
        let scale: CGFloat

        var wideHeight: CGFloat {
            guard let section = focus.section, let item = items.first(where: { $0.section == section }),
                  item.reading.fraction != nil else { return 36 }
            if item.bars != nil { return total || single ? 126 : 100 }
            return section == .memory ? 106 : 64
        }
        var height: CGFloat {
            if focus == .all { return 182 }
            return wideHeight + (single ? 0 : 46)
        }

        func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }
        func updateUIView(_ view: Surface, context: Context) {
            if view.panel != self { view.panel = self; view.setNeedsDisplay() }
        }
    }

    private final class Surface: UIView {
        var panel: Panel?
        private static let small = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        private static let caption = UIFont.systemFont(ofSize: 13)
        private static let number = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        private static let large = UIFont.monospacedDigitSystemFont(ofSize: 27, weight: .semibold)
        private static let blue = UIColor(Palette.anonymous)
        private static let teal = UIColor(Palette.files)
        private static let singleLine: NSParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            return style
        }()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            contentMode = .redraw
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (self: Surface, _) in
                self.setNeedsDisplay()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        @discardableResult
        private func text(_ text: String, _ font: UIFont, x: CGFloat, y: CGFloat, width: CGFloat,
                          primary: Bool = false, right: Bool = false, lines: Int = 1) -> CGFloat {
            guard width > 0, !text.isEmpty else { return 0 }
            let style = lines == 1 ? Self.singleLine : NSParagraphStyle.default
            let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: primary ? UIColor.label : UIColor.secondaryLabel, .paragraphStyle: style]
            let value = text as NSString
            let size = primary || right ? min(width, ceil(value.size(withAttributes: attr).width)) : width
            let rect = CGRect(x: x + (right ? width - size : 0), y: y, width: right ? size : width, height: ceil(font.lineHeight) * CGFloat(lines) + 1)
            value.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attr, context: nil)
            return size
        }

        override func draw(_ rect: CGRect) {
            guard let panel, let context = UIGraphicsGetCurrentContext() else { return }
            context.scaleBy(x: panel.scale, y: panel.scale)
            let w = bounds.width / panel.scale
            if panel.focus == .all {
                let width = (w - 18) / 2
                for (i, item) in panel.items.enumerated() {
                    draw(item, form: .full, x: CGFloat(i % 2) * (width + 18), y: CGFloat(i / 2) * 98, width: width, panel: panel)
                }
            } else {
                let width = (w - 32) / 3
                var x: CGFloat = 0
                for item in panel.items {
                    if panel.focus.section == item.section {
                        draw(item, form: .wide, x: 0, y: 0, width: w, panel: panel)
                    } else {
                        draw(item, form: .brief, x: x, y: panel.wideHeight + 12, width: width, panel: panel)
                        x += width + 16
                    }
                }
            }
        }

        private func draw(_ item: Item, form: OverviewFocus.Form, x: CGFloat, y: CGFloat, width: CGFloat, panel: Panel) {
            let reading = item.reading
            let color: UIColor = item.section == .gpu ? Self.teal : item.section == .disk && (reading.fraction ?? 0) > 0.9 ? .systemOrange : Self.blue
            if form == .wide {
                let taken = text(reading.value, Self.large, x: x, y: y, width: width, primary: true)
                let more = [reading.amount, reading.note].filter { !$0.isEmpty }.joined(separator: " · ")
                text(more, Self.small, x: x + taken + 10, y: y + 3, width: width - taken - 10, lines: 2)
            } else {
                let valueWidth = text(reading.value, form == .brief ? Self.caption : Self.number,
                                      x: x, y: y, width: width, primary: true, right: true)
                text(item.section.title, Self.caption, x: x, y: y + (form == .brief ? 0 : 2), width: width - valueWidth - 3)
            }
            if form == .brief {
                if let share = reading.fraction { meter(share, color, CGRect(x: x, y: y + 22, width: width, height: 4)) }
                return
            }
            let pictureY = y + (form == .wide ? 40 : 23)
            if reading.fraction != nil {
                if let bars = item.bars {
                    let h: CGFloat = form == .wide ? 60 : 24
                    draw(bars, color, CGRect(x: x, y: pictureY, width: width, height: h))
                    if form == .wide && (panel.total || panel.single) {
                        text("10 минут назад", Self.small, x: x, y: pictureY + h + 6, width: width)
                        text("сейчас", Self.small, x: x, y: pictureY + h + 6, width: width, right: true)
                    }
                } else {
                    let h: CGFloat = form == .wide ? 22 : 16
                    let box = CGRect(x: x, y: pictureY, width: width, height: h)
                    if let memory = reading.memory {
                        ram(memory, box, legend: form == .wide, names: panel.total || panel.single)
                    } else { meter(reading.fraction ?? 0, color, box) }
                }
            }
            if form == .full {
                let start = pictureY + (reading.fraction == nil ? 0 : item.bars == nil ? 21 : 29)
                text(reading.amount, Self.small, x: x, y: start, width: width)
                text(reading.note, Self.small, x: x, y: start + 16, width: width)
            }
        }

        private func meter(_ fraction: Double, _ color: UIColor, _ box: CGRect) {
            let radius = min(6, box.height / 2)
            let track = UIBezierPath(roundedRect: box, cornerRadius: radius)
            color.withAlphaComponent(0.16).setFill()
            track.fill()
            guard fraction > 0 else { return }
            color.setFill()
            UIBezierPath(roundedRect: CGRect(x: box.minX, y: box.minY, width: max(4, box.width * fraction), height: box.height), cornerRadius: radius).fill()
        }

        private func ram(_ memory: PhysicalMemory, _ box: CGRect, legend: Bool, names: Bool) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            let categories = RAMCategory.all.filter { $0.id != "free" }
            context.saveGState()
            UIBezierPath(roundedRect: box, cornerRadius: box.height / 3).addClip()
            context.setFillColor(UIColor.quaternarySystemFill.cgColor)
            context.fill(box)
            var x = box.minX
            for kind in categories {
                let width = box.width * Double(kind.bytes(memory)) / Double(max(1, memory.total))
                context.setFillColor(UIColor(Palette.color(kind)).cgColor)
                context.fill(CGRect(x: x, y: box.minY, width: max(0, width - 2), height: box.height))
                x += width
            }
            context.restoreGState()
            guard legend else { return }
            x = box.minX
            var y = box.maxY + 6
            for kind in categories where kind.bytes(memory) > memory.total / 1000 {
                let label = names ? kind.shortTitle : Format.bytes(kind.bytes(memory))
                let width = ceil((label as NSString).size(withAttributes: [.font: Self.small]).width)
                if x + width + 12 > box.maxX { x = box.minX; y += 16 }
                context.setFillColor(UIColor(Palette.color(kind)).cgColor)
                context.fillEllipse(in: CGRect(x: x, y: y + 4, width: 7, height: 7))
                text(label, Self.small, x: x + 10, y: y, width: width + 1)
                x += width + 20
            }
        }

        private func draw(_ bars: LoadBars, _ color: UIColor, _ box: CGRect) {
            let values = bars.fitted(to: box.width)
            let step = box.width / CGFloat(values.count), w = max(1, step - max(1, (step * 0.25).rounded()))
            guard let context = UIGraphicsGetCurrentContext() else { return }
            let tracks = CGMutablePath(), fills = CGMutablePath()
            for (i, value) in values.enumerated() {
                guard let value else { continue }
                let h = max(1.5, box.height * min(1, value)), x = box.minX + CGFloat(i) * step
                let r = min(2, w / 2)
                tracks.addRoundedRect(in: CGRect(x: x, y: box.minY, width: w, height: box.height), cornerWidth: r, cornerHeight: r)
                fills.addRoundedRect(in: CGRect(x: x, y: box.maxY - h, width: w, height: h), cornerWidth: min(r, h / 2), cornerHeight: min(r, h / 2))
            }
            context.setFillColor(color.withAlphaComponent(0.14).cgColor)
            context.addPath(tracks)
            context.fillPath()
            context.setFillColor(color.cgColor)
            context.addPath(fills)
            context.fillPath()
        }
    }
}
#endif
