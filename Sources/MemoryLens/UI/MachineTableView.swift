import AppKit

/// Pointer feedback lives independently of keyboard selection. One tracking
/// area serves all rows, even when scrolling reuses the visible views.
class HoverTableView: NSTableView {
    var onOpen: ((Int) -> Void)?
    var onUnavailableOpen: ((Int) -> Void)?
    var onHover: ((Int?) -> Void)?
    var canOpen: (Int) -> Bool = { _ in true }
    private var pointed: Int?
    private var hoveredIndex: Int?
    private var trackingPointer = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowsEmptySelection = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        guard let window else { return clearHover() }
        center.addObserver(self, selector: #selector(lostFocus(_:)), name: NSWindow.didResignKeyNotification, object: window)
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    @objc private func lostFocus(_ note: Notification) { clearHover() }

    @objc private func scrolled(_ note: Notification) {
        guard trackingPointer, let window else { return }
        track(window.mouseLocationOutsideOfEventStream)
    }

    private func track(_ point: NSPoint) {
        let location = convert(point, from: nil)
        guard visibleRect.contains(location) else { return clearHover() }
        trackingPointer = true
        let index = row(at: location)
        let next = index >= 0 ? index : nil
        (next.map(canOpen) == true ? NSCursor.pointingHand : NSCursor.arrow).set()
        guard next != pointed else { return }
        pointed = next
        highlight(next)
        onHover?(next)
    }

    func clearHover() {
        trackingPointer = false
        if pointed != nil { pointed = nil; onHover?(nil) }
        highlight(nil)
    }

    func highlight(_ row: Int?, reveal: Bool = false) {
        let next = row.flatMap { (0..<numberOfRows).contains($0) ? $0 : nil }
        guard next != hoveredIndex else { return }
        if let old = hoveredIndex, old < numberOfRows {
            (rowView(atRow: old, makeIfNecessary: false) as? MachineRowView)?.isHovered = false
        }
        hoveredIndex = next
        guard let next else { return }
        if reveal {
            let rect = rect(ofRow: next)
            if rect.minY < visibleRect.minY || rect.maxY > visibleRect.maxY { scrollRowToVisible(next) }
        }
        (rowView(atRow: next, makeIfNecessary: reveal) as? MachineRowView)?.isHovered = true
    }

    override func mouseEntered(with event: NSEvent) { track(event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { track(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) {
        if trackingPointer { clearHover() }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        // A click is a navigation action, not persistent selection.
        if selectedRow >= 0 { deselectAll(nil) }
        clearHover()
    }

    override func reloadData() {
        clearHover()
        super.reloadData()
    }

    override func keyDown(with event: NSEvent) {
        clearHover()
        guard selectedRow >= 0, ["\r", "\u{3}", " "].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        guard canOpen(selectedRow) else {
            if let onUnavailableOpen { return onUnavailableOpen(selectedRow) }
            return super.keyDown(with: event)
        }
        onOpen?(selectedRow)
    }
}

final class MachineTableView: HoverTableView {}

final class MachineRowView: NSTableRowView {
    var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    override var isEmphasized: Bool { didSet { if isEmphasized != oldValue { needsDisplay = true } } }
    /// Texts keep their colors: the mark is almost as pale as the glass.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    private func mark(_ opacity: CGFloat) {
        let compact = bounds.height < 50
        NSColor.labelColor.withAlphaComponent(opacity).setFill()
        let radius: CGFloat = compact ? 7 : 14
        NSBezierPath(roundedRect: bounds.insetBy(dx: compact ? 1 : 8, dy: compact ? 1 : 3),
                     xRadius: radius, yRadius: radius).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if isHovered && !isSelected { mark(0.09) }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isEmphasized || isHovered { mark(0.13) }
    }
}
