import AppKit

/// A choice of one among a few, as a glass capsule like the one in the toolbar. AppKit draws its
/// own segmented control in glass only there.
final class GlassSegmentedControl: NSGlassEffectView {
    var onChange: ((Int) -> Void)?
    var selected = 0 { didSet { if selected != oldValue { update(animated: window != nil) } } }
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            segments.forEach { $0.isEnabled = isEnabled }
            setAccessibilityEnabled(isEnabled)
        }
    }

    private final class Segment: NSButton {
        var padding: CGFloat = 26
        override var intrinsicContentSize: NSSize { NSSize(width: super.intrinsicContentSize.width + padding, height: 26) }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }
        override func mouseDown(with event: NSEvent) { if isEnabled { sendAction(action, to: target) } }
        override func accessibilityPerformPress() -> Bool { isEnabled && sendAction(action, to: target) }

        override func keyDown(with event: NSEvent) {
            guard let control = target as? GlassSegmentedControl, isEnabled,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  event.specialKey == .leftArrow || event.specialKey == .rightArrow else {
                super.keyDown(with: event)
                return
            }
            let step = (event.specialKey == .rightArrow) == (userInterfaceLayoutDirection == .leftToRight) ? 1 : -1
            let next = tag + step
            guard control.segments.indices.contains(next) else { return }
            let button = control.segments[next]
            window?.makeFirstResponder(button)
            control.choose(button)
        }
    }

    /// Glass on glass hardly shows, so the capsule has a fill and a rim, as the cards of the disks.
    private final class Capsule: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            shape.fill()
            NSColor.labelColor.withAlphaComponent(0.14).setStroke()
            shape.stroke()
        }
    }

    private final class Pill: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.labelColor.withAlphaComponent(0.17).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
    }

    /// `withAlphaComponent` alone would keep the color of the appearance it was called in.
    private static let dimmed = NSColor(name: nil) { appearance in
        var color = NSColor.labelColor
        appearance.performAsCurrentDrawingAppearance { color = NSColor.labelColor.withAlphaComponent(0.8) }
        return color
    }

    private let row = NSStackView()
    private let pill = Pill()
    private var segments: [Segment] = []
    private let titleFont: NSFont

    init(labels: [String], fitsSidebar: Bool = false) {
        titleFont = .systemFont(ofSize: fitsSidebar ? 12 : 13, weight: .medium)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        cornerRadius = 16
        style = .regular
        let host = Capsule()
        host.addSubview(pill)
        host.pinned(row, insets: NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3))
        row.spacing = 0
        // The sidebar varies from 290 to 420 pt. Give longer labels their
        // share of the available width instead of five equal slots.
        if fitsSidebar { row.distribution = .fillProportionally }
        for (index, label) in labels.enumerated() {
            let segment = Segment(title: label, target: self, action: #selector(choose(_:)))
            segment.isBordered = false
            if fitsSidebar {
                segment.padding = 12
                segment.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            segment.tag = index
            segment.setAccessibilityRole(.radioButton)
            segment.setAccessibilityLabel(label)
            segments.append(segment)
            row.addArrangedSubview(segment)
        }
        contentView = host
        if !fitsSidebar { setContentHuggingPriority(.required, for: .horizontal) }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        update(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setToolTip(_ text: String, forSegment index: Int) { segments[index].toolTip = text }

    override func accessibilityChildren() -> [Any]? { segments }

    override func layout() {
        super.layout()
        place(animated: false)
    }

    @objc private func choose(_ sender: NSButton) {
        guard isEnabled, sender.tag != selected else { return }
        selected = sender.tag
        onChange?(selected)
    }

    private func update(animated: Bool) {
        for segment in segments {
            let isSelected = segment.tag == selected
            segment.attributedTitle = NSAttributedString(string: segment.title, attributes: [
                .font: titleFont, .foregroundColor: isSelected ? NSColor.labelColor : Self.dimmed,
            ])
            segment.setAccessibilityValue(isSelected ? 1 : 0)
        }
        place(animated: animated)
    }

    private func place(animated: Bool) {
        guard segments.indices.contains(selected), let host = pill.superview else { return }
        row.layoutSubtreeIfNeeded()
        let frame = segments[selected].convert(segments[selected].bounds, to: host)
        guard frame.width > 0, frame != pill.frame else { return }
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            pill.frame = frame
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pill.animator().frame = frame
        }
    }
}
