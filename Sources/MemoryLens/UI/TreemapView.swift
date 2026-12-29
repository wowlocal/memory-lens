import AppKit
import LensWire
import MemoryLensCore

extension DiskKind {
    /// Checked for color-blind readers and contrast in both appearances.
    var color: NSColor {
        let (light, dark): (Int, Int) = switch self {
        case .code: (0x257DE0, 0x338CED)
        case .archives: (0xF47230, 0xE76624)
        case .documents: (0x00B894, 0x00A888)
        case .caches: (0xF2A600, 0xD28E05)
        case .media: (0xEE7FAC, 0xE24D8B)
        case .system: (0x008A17, 0x0AAC23)
        case .apps: (0x6A4CE2, 0x9887EF)
        case .other: (0x8A8F98, 0x737985)
        }
        return NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
}

/// A folder's contents as areas, colored by the kind of data. Big folders show what is inside
/// them. Folder navigation swaps the layout without animating it.
final class TreemapView: NSView {
    var onOpen: ((String) -> Void)?
    var onUnavailableOpen: ((NSPoint) -> Void)?
    var menuForItem: ((String, Bool) -> NSMenu?)?
    var onHover: ((Int?) -> Void)?
    private var folder: DiskReply.Folder?
    private var kinds: [DiskKind] = []
    private var tiles: [TreemapTile] = []

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 8
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        outline.isHidden = true
        addSubview(outline)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Карта папки. То же самое есть в списке рядом")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ folder: DiskReply.Folder?, kinds: [DiskKind]) {
        let hadPointer = pointed != nil
        self.folder = folder
        self.kinds = kinds
        pointed = nil
        linkedRow = nil
        toolTip = nil
        if hadPointer { onHover?(nil) }
        arrange()
    }

    override func layout() {
        super.layout()
        if tiles.isEmpty || lastSize != bounds.size { arrange() }
    }

    private var lastSize = NSSize.zero
    // MARK: Layout

    private func arrange() {
        if pointed != nil { onHover?(nil); toolTip = nil }
        pointed = nil
        tileForRow.removeAll(keepingCapacity: true)
        remainder = nil
        outline.isHidden = true
        lastSize = bounds.size
        tiles = []
        needsDisplay = true
        guard let folder, bounds.width > 1 else { return }
        tiles = TreemapTile.tiles(of: folder, kinds: kinds, in: bounds)
        for (index, tile) in tiles.enumerated() where tile.level == 0 {
            if let row = tile.row { tileForRow[row] = index } else { remainder = index }
        }
        updateOutline()
    }

    private struct Symbols {
        let folder: NSImage, file: NSImage, arrow: NSImage

        @MainActor init(_ color: NSColor) {
            func icon(_ name: String) -> NSImage {
                let image = Icons.symbol(name, size: 12, weight: .semibold)
                return image.withSymbolConfiguration(.init(paletteColors: [color])) ?? image
            }
            folder = icon("folder.fill")
            file = icon("doc")
            arrow = icon("chevron.right")
        }
    }

    private static let normal = Symbols(.labelColor)
    private static let dark = Symbols(.black)
    private static let light = Symbols(.white)

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        for tile in tiles where tile.frame.intersects(dirtyRect) {
            let frame = tile.frame.insetBy(dx: 1, dy: 1)
            guard frame.width > 1, frame.height > 1 else { continue }
            let radius: CGFloat = tile.level == 0 ? 7 : 5
            // A folder that shows its inside steps back, so that the parts carry the color.
            tile.kind.color.withAlphaComponent(tile.hasInside ? 0.3 : tile.isFolder ? 0.92 : 0.50).setFill()
            let shape = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
            shape.fill()
            drawLabel(tile, in: frame)
        }
    }

    private func drawLabel(_ tile: TreemapTile, in frame: NSRect) {
        var text = frame.insetBy(dx: 7, dy: 4)
        guard text.width >= 12, text.height >= 12 else { return }
        let isLarge = tile.level == 0 && frame.width > 220 && frame.height > 120 && !tile.hasInside
        let size: CGFloat = isLarge ? 17 : tile.level == 0 ? 13 : 12
        let ink: NSColor = tile.hasInside ? .labelColor : tile.kind == .caches && tile.isFolder ? .black.withAlphaComponent(0.85) : .white
        let y = tile.hasInside ? frame.minY + 3 : text.minY
        if !tile.path.isEmpty {
            let canOpen = tile.isFolder && opensFolders
            let dark = tile.kind == .caches && tile.isFolder && !tile.hasInside
            let set = tile.hasInside ? Self.normal : dark ? Self.dark : Self.light
            let icon = tile.isFolder ? set.folder : set.file
            icon.draw(in: CGRect(x: text.minX, y: y + 1, width: 14, height: 13), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            text.origin.x += 18
            text.size.width -= 18
            if canOpen, text.width > 44 {
                set.arrow.draw(in: CGRect(x: text.maxX - 9, y: y + 2, width: 8, height: 11), from: .zero, operation: .sourceOver, fraction: 0.9, respectFlipped: true, hints: nil)
                text.size.width -= 14
            }
        }
        guard text.width > 24, text.height >= 14 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: ink, .paragraphStyle: style]
        let number: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: isLarge ? 15 : size - 0.5, weight: .regular),
                                                     .foregroundColor: ink.withAlphaComponent(0.85), .paragraphStyle: style]
        let bytes = Format.diskBytes(tile.bytes) as NSString, height = size + 5
        if tile.hasInside {
            // One line above the parts: the name on the left, the size on the right.
            let width = bytes.size(withAttributes: number).width
            if text.width < width + 50 {
                (tile.title as NSString).draw(in: NSRect(x: text.minX, y: y, width: text.width, height: height), withAttributes: title)
                return
            }
            (tile.title as NSString).draw(in: NSRect(x: text.minX, y: y, width: text.width - width - 8, height: height), withAttributes: title)
            bytes.draw(in: NSRect(x: text.maxX - width, y: frame.minY + 3, width: width + 1, height: height), withAttributes: number)
            return
        }
        (tile.title as NSString).draw(in: NSRect(x: text.minX, y: text.minY, width: text.width, height: height), withAttributes: title)
        if text.height > height * 2 - 3, bytes.size(withAttributes: number).width <= text.width {
            bytes.draw(in: NSRect(x: text.minX, y: text.minY + height - 2, width: text.width, height: height), withAttributes: number)
        }
    }

    // MARK: Pointer

    var opensFolders = true { didSet { if opensFolders != oldValue { needsDisplay = true } } }
    private var pointed: Int?
    private var linkedRow: Int?
    private var tileForRow: [Int: Int] = [:]
    private var remainder: Int?
    private let outline = TileOutline()

    /// A table row corresponds to the outer tile even if it has smaller
    /// tiles inside. Tiny entries are collected in the remainder.
    func highlight(row: Int?) {
        guard linkedRow != row else { return }
        linkedRow = row
        updateOutline()
    }

    private func updateOutline() {
        let linked = linkedRow.flatMap { row -> Int? in
            guard let folder, folder.items.indices.contains(row), folder.items[row].allocated > 0 else { return nil }
            return tileForRow[row] ?? remainder
        }
        guard let index = pointed ?? linked, tiles.indices.contains(index) else {
            outline.isHidden = true
            return
        }
        let tile = tiles[index]
        outline.frame = tile.frame.insetBy(dx: 1, dy: 1)
        outline.layer?.cornerRadius = tile.level == 0 ? 7 : 5
        outline.isHidden = false
    }

    /// The innermost tile comes last.
    private func tile(at event: NSEvent) -> Int? {
        let place = convert(event.locationInWindow, from: nil)
        return tiles.lastIndex { $0.frame.contains(place) }
    }

    override func mouseEntered(with event: NSEvent) { hover(tile(at: event)) }
    override func mouseMoved(with event: NSEvent) { hover(tile(at: event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(_ index: Int?) {
        guard index != pointed else { return }
        pointed = index
        let tile = index.map { tiles[$0] }
        if let tile {
            let action = tile.isFolder && opensFolders
            (action ? NSCursor.pointingHand : NSCursor.arrow).set()
            let kind = tile.path.isEmpty ? "Группа мелких объектов" : action ? "Открыть папку" : tile.isFolder ? "Папка" : "Файл"
            toolTip = "\(tile.title)\n\(kind) · \(Format.diskBytes(tile.bytes))"
                + (tile.isFolder && !opensFolders ? "\n" + DiskScanProgress.hint : "")
        } else {
            toolTip = nil
        }
        updateOutline()
        onHover?(tile?.row)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = tile(at: event), let path = tiles[index].copyPath else { return nil }
        return menuForItem?(path, tiles[index].isFolder)
    }

    override func mouseUp(with event: NSEvent) {
        guard let index = tile(at: event), tiles[index].isFolder else { return }
        if opensFolders { onOpen?(tiles[index].path) }
        else { onUnavailableOpen?(event.locationInWindow) }
    }
}

/// Reposition one outline, without redrawing the entire map on mouse moves.
private final class TileOutline: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.95).cgColor
        layer?.borderWidth = 2
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
