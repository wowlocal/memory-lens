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
    var onOpen: ((String) -> Void)?
    var menuForItem: ((String, Bool) -> NSMenu?)?
    var onHover: ((Int?) -> Void)?
    private var folder: DiskReply.Folder?
    private var kinds: [DiskKind] = []
    private var tiles: [TreemapTile] = []
    private var hovered: Int?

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

    func show(_ folder: DiskReply.Folder?, kinds: [DiskKind]) {
        let previous = self.folder, isSame = previous?.path == folder?.path
        let old = animates && !isSame ? picture() : nil, oldTiles = shownTiles
        self.folder = folder
        self.kinds = kinds
        hovered = nil
        arrange()
        if isSame, animates, !oldTiles.isEmpty, !tiles.isEmpty { return move(from: oldTiles) }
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
    /// Tiles on their way to new places while a folder is being counted.
    private var movement: (from: [CGRect], start: CFTimeInterval)?
    private var clock: CADisplayLink?
    private static let duration = 0.45

    // MARK: Layout

    private func arrange() {
        stopMoving()
        lastSize = bounds.size
        tiles = []
        needsDisplay = true
        guard let folder, bounds.width > 1 else { return }
        tiles = TreemapTile.tiles(of: folder, kinds: kinds, in: bounds)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        for (index, tile) in shownTiles.enumerated() where tile.frame.intersects(dirtyRect) {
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

    private func drawLabel(_ tile: TreemapTile, in frame: NSRect) {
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
        let bytes = Format.diskBytes(tile.bytes) as NSString, height = size + 5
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

    /// The tiles where they are on screen now, which during a movement is not where they belong.
    private var shownTiles: [TreemapTile] {
        guard let movement else { return tiles }
        let time = min(1, max(0, (CACurrentMediaTime() - movement.start) / Self.duration)), part = 1 - pow(1 - time, 3)
        return zip(tiles, movement.from).map { tile, old in
            func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * part }
            var tile = tile
            tile.frame = CGRect(x: between(old.minX, tile.frame.minX), y: between(old.minY, tile.frame.minY),
                                width: between(old.width, tile.frame.width), height: between(old.height, tile.frame.height))
            return tile
        }
    }

    /// Sizes grow while a folder is counted: tiles slide and stretch to their new places, and
    /// new ones open from their middle.
    private func move(from old: [TreemapTile]) {
        let places = Dictionary(old.map { ($0.identity, $0.frame) }, uniquingKeysWith: { first, _ in first })
        let from = tiles.map { places[$0.identity] ?? CGRect(x: $0.frame.midX, y: $0.frame.midY, width: 0, height: 0) }
        guard from != tiles.map(\.frame) else { return }
        movement = (from, CACurrentMediaTime())
        let clock = displayLink(target: self, selector: #selector(moveOn))
        // Half of the usual rate looks the same here and costs half.
        clock.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        clock.add(to: .main, forMode: .common)
        self.clock = clock
    }

    @objc private func moveOn() {
        if let movement, CACurrentMediaTime() - movement.start >= Self.duration { stopMoving() }
        needsDisplay = true
    }

    private func stopMoving() {
        clock?.invalidate()
        clock = nil
        movement = nil
    }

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
        toolTip = index.map { "\(tiles[$0].title)\n\(Format.diskBytes(tiles[$0].bytes)) · \(tiles[$0].kind.title)" }
        onHover?(index.flatMap { tiles[$0].row })
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = tile(at: event), let path = tiles[index].copyPath else { return nil }
        return menuForItem?(path, tiles[index].isFolder)
    }

    override func mouseUp(with event: NSEvent) {
        if let index = tile(at: event), tiles[index].isFolder { onOpen?(tiles[index].path) }
    }
}
