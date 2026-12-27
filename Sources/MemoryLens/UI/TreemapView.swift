import AppKit
import LensWire
import MemoryLensCore

/// A folder's contents as areas, the largest first. One level at a time: a click goes inside.
final class TreemapView: NSView {
    struct Tile {
        let title: String
        let bytes: UInt64
        let isFolder: Bool
        /// Index in the folder's items, or nil for everything left out.
        let index: Int?
    }

    var onOpen: ((Int) -> Void)?
    var onHover: ((Int?) -> Void)?
    private var tiles: [Tile] = []
    private var frames: [NSRect] = []
    private var hovered: Int?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Карта папки. То же самое есть в списке рядом")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ folder: DiskReply.Folder?) {
        // Tiles too small to see or hit are gathered into one.
        var tiles: [Tile] = [], rest = folder?.omittedBytes ?? 0
        let smallest = (folder?.allocated ?? 0) / 1500
        for (index, item) in (folder?.items ?? []).enumerated() where item.allocated > 0 {
            if item.allocated >= smallest, tiles.count < 160 {
                tiles.append(Tile(title: item.name, bytes: item.allocated, isFolder: item.isFolder, index: index))
            } else {
                rest += item.allocated
            }
        }
        if rest > 0 { tiles.append(Tile(title: "Остальное", bytes: rest, isFolder: false, index: nil)) }
        self.tiles = tiles.sorted { $0.bytes > $1.bytes }
        hovered = nil
        arrange()
    }

    override func layout() {
        super.layout()
        arrange()
    }

    private func arrange() {
        frames = Self.squarify(tiles.map { Double($0.bytes) }, in: bounds)
        needsDisplay = true
    }

    /// Fills the rectangle row by row and keeps the tiles close to squares, after Bruls, Huizing
    /// and van Wijk. `sizes` must fall.
    static func squarify(_ sizes: [Double], in area: NSRect) -> [NSRect] {
        let total = sizes.reduce(0, +)
        guard total > 0, area.width > 0, area.height > 0 else { return sizes.map { _ in .zero } }
        let scale = area.width * area.height / total
        var result: [NSRect] = [], left = area, start = 0
        func worst(_ sum: Double, _ smallest: Double, _ largest: Double, _ side: Double) -> Double {
            max(side * side * largest / (sum * sum), sum * sum / (side * side * smallest))
        }
        while start < sizes.count {
            let side = Double(min(left.width, left.height))
            guard side > 0 else {
                result += sizes[start...].map { _ in .zero }
                break
            }
            let first = sizes[start] * scale
            var end = start + 1, sum = first
            while end < sizes.count {
                let next = sizes[end] * scale
                guard next > 0, worst(sum + next, next, first, side) <= worst(sum, sizes[end - 1] * scale, first, side) else { break }
                sum += next
                end += 1
            }
            let thickness = sum / side
            var offset = 0.0
            for index in start..<end {
                let length = sizes[index] * scale / thickness
                result.append(left.width >= left.height
                    ? NSRect(x: left.minX, y: left.minY + offset, width: thickness, height: length)
                    : NSRect(x: left.minX + offset, y: left.minY, width: length, height: thickness))
                offset += length
            }
            if left.width >= left.height {
                left = NSRect(x: left.minX + thickness, y: left.minY, width: max(0, left.width - thickness), height: left.height)
            } else {
                left = NSRect(x: left.minX, y: left.minY + thickness, width: left.width, height: max(0, left.height - thickness))
            }
            start = end
        }
        return result
    }

    override func draw(_ dirtyRect: NSRect) {
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 2
        for (index, tile) in tiles.enumerated() {
            let frame = frames[index].insetBy(dx: 1, dy: 1)
            guard frame.width > 1, frame.height > 1 else { continue }
            // Folders can be opened, files cannot. The rest is neither.
            let base: NSColor = tile.index == nil ? .systemGray : tile.isFolder ? Palette.anonymous : Palette.files
            base.withAlphaComponent(index == hovered ? 1 : 0.78).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
            guard frame.width > 46, frame.height > 18 else { continue }
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            let text = frame.insetBy(dx: 6, dy: 4)
            (tile.title as NSString).draw(in: NSRect(x: text.minX, y: text.minY, width: text.width, height: 15), withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style, .shadow: shadow])
            guard frame.height > 36 else { continue }
            (Format.bytes(tile.bytes) as NSString).draw(in: NSRect(x: text.minX, y: text.minY + 15, width: text.width, height: 14), withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.white, .paragraphStyle: style, .shadow: shadow])
        }
    }

    private func tile(at event: NSEvent) -> Int? {
        let place = convert(event.locationInWindow, from: nil)
        return frames.firstIndex { $0.contains(place) }
    }

    override func mouseMoved(with event: NSEvent) { hover(tile(at: event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(_ index: Int?) {
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
        toolTip = index.map { "\(tiles[$0].title)\n\(Format.bytes(tiles[$0].bytes))" }
        onHover?(index.flatMap { tiles[$0].index })
    }

    override func mouseUp(with event: NSEvent) {
        if let index = tile(at: event), tiles[index].isFolder, let item = tiles[index].index { onOpen?(item) }
    }
}
