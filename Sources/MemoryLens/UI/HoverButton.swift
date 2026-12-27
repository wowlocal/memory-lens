import AppKit

/// A button made of the views inside it. It lights up under the pointer.
class HoverButton: NSButton {
    var onClick: (() -> Void)?
    private(set) var isHovered = false { didSet { needsDisplay = true } }
    private let radius: CGFloat

    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        title = ""
        isBordered = false
        focusRingType = .exterior
        target = self
        action = #selector(clicked)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The size comes from the views inside, not from the empty title.
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    @objc private func clicked() { onClick?() }

    var shape: NSBezierPath { NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { shape.fill() }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted || isHovered else { return }
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.1 : 0.05).setFill()
        shape.fill()
    }
}
