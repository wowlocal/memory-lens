import AppKit

/// The list of machines. Arrows choose a row, Return or Space opens it, as a click does.
final class MachineTableView: NSTableView {
    var onOpen: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        guard selectedRow >= 0, ["\r", "\u{3}", " "].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        onOpen?(selectedRow)
    }
}

/// Marks the chosen row softly, and only while the keyboard is in the list.
final class MachineRowView: NSTableRowView {
    override var isEmphasized: Bool { didSet { if isEmphasized != oldValue { needsDisplay = true } } }
    /// Texts keep their colors: the mark is almost as pale as the glass.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isEmphasized else { return }
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 3), xRadius: 14, yRadius: 14).fill()
    }
}
