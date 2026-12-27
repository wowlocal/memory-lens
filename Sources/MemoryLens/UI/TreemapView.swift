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
/// them. A click goes in, and the tile grows to fill the map.
final class TreemapView: NSView {
    private struct Tile {
        var title: String
        var path: String
        var bytes: UInt64
        var isFolder: Bool
        var kind: DiskKind
        /// Row of the list next to the map.
        var row: Int?
        var frame = NSRect.zero
        var level = 0
        var hasInside = false
    }

    var onOpen: ((String) -> Void)?
    var onHover: ((Int?) -> Void)?
    private var folder: DiskReply.Folder?
    private var kinds: [DiskKind] = []
    private var tiles: [Tile] = []
    private var hovered: Int?
    private static let header: CGFloat = 24

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 8
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Карта папки. То же самое есть в списке рядом")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Folder kinds by row, from the names and, for a folder whose name says nothing, from the
    /// largest part inside it.
    static func kinds(of folder: DiskReply.Folder) -> [DiskKind] {
        let base = folder.path == "/" ? "" : folder.path
        return folder.items.map { item in
            let path = "\(base)/\(item.name)", kind = DiskKind.of(path, isFolder: item.isFolder)
            guard kind == .other || kind == .system, !item.inside.isEmpty else { return kind }
            var sums: [DiskKind: UInt64] = [:]
            for part in item.inside { sums[DiskKind.of("\(path)/\(part.name)", isFolder: part.isFolder), default: 0] += part.allocated }
            guard let main = sums.max(by: { $0.value < $1.value }), main.value * 2 > item.allocated else { return kind }
            return main.key == .other ? kind : main.key
        }
    }

    func show(_ folder: DiskReply.Folder?, kinds: [DiskKind]) {
        let previous = self.folder
        let old = animates ? picture() : nil, oldTiles = tiles
        self.folder = folder
        self.kinds = kinds
        hovered = nil
        arrange()
        guard let old, let previous, let folder, previous.path != folder.path else { return }
        if let tile = oldTiles.last(where: { $0.path == folder.path }) {
            zoom(from: old, in: tile.frame, goesIn: true)
        } else if let tile = tiles.last(where: { $0.path == previous.path }) {
            zoom(from: old, in: tile.frame, goesIn: false)
        }
    }

    override func layout() {
        super.layout()
        if tiles.isEmpty || lastSize != bounds.size { arrange() }
    }

    private var lastSize = NSSize.zero

    // MARK: Layout

    private func arrange() {
        lastSize = bounds.size
        tiles = []
        needsDisplay = true
        guard let folder, bounds.width > 1 else { return }
        let base = folder.path == "/" ? "" : folder.path
        // What is too small to see or hit is gathered into one tile.
        let smallest = folder.allocated / 1500
        var outer: [Tile] = [], rest = folder.omittedBytes
        for (row, item) in folder.items.enumerated() where item.allocated > 0 {
            guard item.allocated >= smallest, outer.count < 160 else {
                rest += item.allocated
                continue
            }
            outer.append(Tile(title: item.name, path: "\(base)/\(item.name)", bytes: item.allocated, isFolder: item.isFolder,
                              kind: kinds.indices.contains(row) ? kinds[row] : .other, row: row))
        }
        if rest > 0 { outer.append(Tile(title: "Остальное", path: "", bytes: rest, isFolder: false, kind: .other, row: nil)) }
        outer.sort { $0.bytes > $1.bytes }
        for (tile, frame) in zip(outer, Self.squarify(outer.map { Double($0.bytes) }, in: bounds)) {
            var tile = tile
            tile.frame = frame
            let inside = tile.row.map { folder.items[$0].inside } ?? []
            let area = NSRect(x: frame.minX + 4, y: frame.minY + Self.header, width: frame.width - 8, height: frame.height - Self.header - 4)
            tile.hasInside = !inside.isEmpty && area.width > 90 && area.height > 60
            tiles.append(tile)
            guard tile.hasInside else { continue }
            var parts = inside.filter { $0.allocated * 200 >= tile.bytes }.map { part in
                Tile(title: part.name, path: "\(tile.path)/\(part.name)", bytes: part.allocated, isFolder: part.isFolder,
                     kind: DiskKind.of("\(tile.path)/\(part.name)", isFolder: part.isFolder), row: tile.row, level: 1)
            }
            let left = tile.bytes - min(tile.bytes, parts.reduce(0) { $0 + $1.bytes })
            if left * 200 >= tile.bytes { parts.append(Tile(title: "Остальное", path: "", bytes: left, isFolder: false, kind: tile.kind, row: tile.row, level: 1)) }
            parts.sort { $0.bytes > $1.bytes }
            for (part, frame) in zip(parts, Self.squarify(parts.map { Double($0.bytes) }, in: area)) {
                var part = part
                part.frame = frame
                if part.kind == .other || part.kind == .system { part.kind = tile.kind }
                tiles.append(part)
            }
        }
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

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        for (index, tile) in tiles.enumerated() where tile.frame.intersects(dirtyRect) {
            let frame = tile.frame.insetBy(dx: 1, dy: 1)
            guard frame.width > 1, frame.height > 1 else { continue }
            let radius: CGFloat = tile.level == 0 ? 7 : 5
            // A folder that shows its inside steps back, so that the parts carry the color.
            tile.kind.color.withAlphaComponent(tile.hasInside ? 0.3 : tile.isFolder ? 0.92 : 0.72).setFill()
            let shape = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
            shape.fill()
            if index == hovered {
                NSColor.white.withAlphaComponent(0.9).setStroke()
                shape.lineWidth = 2
                shape.stroke()
            }
            drawLabel(tile, in: frame)
        }
    }

    private func drawLabel(_ tile: Tile, in frame: NSRect) {
        let text = frame.insetBy(dx: 8, dy: 5)
        guard text.width > 44, text.height > 14 else { return }
        let isLarge = tile.level == 0 && frame.width > 220 && frame.height > 120 && !tile.hasInside
        let size: CGFloat = isLarge ? 17 : tile.level == 0 ? 13 : 12
        let ink: NSColor = tile.hasInside ? .labelColor : tile.kind == .caches ? .black.withAlphaComponent(0.85) : .white
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: ink, .paragraphStyle: style]
        let number: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: isLarge ? 15 : size - 0.5, weight: .regular),
                                                     .foregroundColor: ink.withAlphaComponent(0.85), .paragraphStyle: style]
        let bytes = Format.bytes(tile.bytes) as NSString, height = size + 5
        if tile.hasInside {
            // One line above the parts: the name on the left, the size on the right.
            let width = bytes.size(withAttributes: number).width
            (tile.title as NSString).draw(in: NSRect(x: text.minX, y: frame.minY + 3, width: max(0, text.width - width - 8), height: height), withAttributes: title)
            bytes.draw(in: NSRect(x: text.maxX - width, y: frame.minY + 3, width: width + 1, height: height), withAttributes: number)
            return
        }
        (tile.title as NSString).draw(in: NSRect(x: text.minX, y: text.minY, width: text.width, height: height), withAttributes: title)
        if text.height > height * 2 - 3, bytes.size(withAttributes: number).width <= text.width {
            bytes.draw(in: NSRect(x: text.minX, y: text.minY + height - 2, width: text.width, height: height), withAttributes: number)
        }
    }

    // MARK: Animation

    private var animates: Bool { window != nil && folder != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && bounds.width > 1 }

    private func picture() -> CGImage? {
        guard let image = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: image)
        return image.cgImage
    }

    /// Going in, the tile grows until it is the whole map. Going out, the map shrinks into its
    /// tile. Two pictures move, so the cost does not depend on the number of tiles.
    private func zoom(from old: CGImage, in tile: NSRect, goesIn: Bool) {
        guard let host = layer, let new = picture(), tile.width > 2, tile.height > 2 else { return }
        let size = bounds.size
        func moving(_ image: CGImage) -> CALayer {
            let layer = CALayer()
            layer.contents = image
            layer.anchorPoint = .zero
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.position = .zero
            layer.contentsGravity = .resize
            return layer
        }
        // The whole map drawn so that `tile` covers it, and the whole map drawn inside `tile`.
        let y = host.isGeometryFlipped || host.contentsAreFlipped() ? tile.minY : size.height - tile.maxY
        let grow = CGSize(width: size.width / tile.width, height: size.height / tile.height)
        let covering = CATransform3DConcat(CATransform3DMakeTranslation(-tile.minX, -y, 0), CATransform3DMakeScale(grow.width, grow.height, 1))
        let within = CATransform3DConcat(CATransform3DMakeScale(1 / grow.width, 1 / grow.height, 1), CATransform3DMakeTranslation(tile.minX, y, 0))
        let outer = moving(goesIn ? old : new), inner = moving(goesIn ? new : old)
        host.addSublayer(outer)
        host.addSublayer(inner)
        func animate(_ layer: CALayer, _ path: String, _ from: Any, _ to: Any) {
            let animation = CABasicAnimation(keyPath: path)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = 0.38
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.1, 1)
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: path)
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            outer.removeFromSuperlayer()
            inner.removeFromSuperlayer()
        }
        let still = CATransform3DIdentity
        animate(outer, "transform", goesIn ? still : covering, goesIn ? covering : still)
        animate(inner, "transform", goesIn ? within : still, goesIn ? still : within)
        animate(inner, "opacity", goesIn ? 0 : 1, goesIn ? 1 : 0)
        CATransaction.commit()
    }

    // MARK: Pointer

    /// The innermost tile comes last.
    private func tile(at event: NSEvent) -> Int? {
        let place = convert(event.locationInWindow, from: nil)
        return tiles.lastIndex { $0.frame.contains(place) }
    }

    override func mouseMoved(with event: NSEvent) { hover(tile(at: event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(_ index: Int?) {
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
        toolTip = index.map { "\(tiles[$0].title)\n\(Format.bytes(tiles[$0].bytes)) · \(tiles[$0].kind.title)" }
        onHover?(index.flatMap { tiles[$0].row })
    }

    override func mouseUp(with event: NSEvent) {
        if let index = tile(at: event), tiles[index].isFolder { onOpen?(tiles[index].path) }
    }
}
