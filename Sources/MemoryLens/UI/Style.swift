import AppKit
import MemoryLensCore

enum Palette {
    static let anonymous = NSColor.systemBlue
    static let compressed = NSColor.systemPurple
    static let wired = NSColor.systemOrange
    static let files = NSColor.systemTeal
    static let other = NSColor.systemGray
    static let free = NSColor.quaternaryLabelColor
    static let swapRead = NSColor.systemTeal
    static let swapWrite = NSColor.systemPurple

    static func pressure(_ pressure: Pressure?) -> NSColor {
        switch pressure {
        case .normal: .systemGreen
        case .elevated: .systemOrange
        case .critical: .systemRed
        case nil: .tertiaryLabelColor
        }
    }
}

extension Metric {
    var color: NSColor {
        switch self {
        case .compressed, .packed: Palette.compressed
        case .footprint, .cpu, .physical: Palette.anonymous
        case .gpu: Palette.files
        }
    }
}

extension NSTextField {
    static func label(
        _ text: String = "", size: CGFloat, weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor, monospacedDigits: Bool = false
    ) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = monospacedDigits
            ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
            : .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.truncatesLastVisibleLine = true
        return field
    }
}

extension NSView {
    func pinned(_ subview: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subview)
        NSLayoutConstraint.activate([
            subview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            subview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            subview.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            subview.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
    }
}

extension NSScrollView {
    /// AppKit positions the first row below a floating header or toolbar by
    /// using a negative origin. Ask for the actual top after layout on reset.
    func restoreScrollOrigin(_ saved: NSPoint?) {
        layoutSubtreeIfNeeded()
        let clip = contentView
        let origin = saved ?? NSPoint(x: -clip.contentInsets.left, y: -clip.contentInsets.top)
        let destination = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin
        guard clip.bounds.origin != destination else { return }
        clip.scroll(to: destination)
        reflectScrolledClipView(clip)
    }
}

/// Runs a block with Core Animation implicit actions disabled (or with a given duration).
@MainActor
func withLayerTransaction(duration: CFTimeInterval? = nil, _ body: () -> Void) {
    CATransaction.begin()
    if let duration {
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
    } else {
        CATransaction.setDisableActions(true)
    }
    body()
    CATransaction.commit()
}

extension CALayer {
    /// Horizontal properties only. A new measurement must never animate a bar's height.
    @MainActor func animateBarChange(_ key: String, from start: CGFloat, to end: CGFloat) {
        removeAnimation(forKey: key)
        guard start != end else { return }
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = start
        animation.toValue = end
        animation.duration = 0.35
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.70, 0.28, 1)
        add(animation, forKey: key)
    }
}

/// App and process-group icons, resolved lazily and cached.
@MainActor
enum Icons {
    private static var cache: [String: NSImage] = [:]
    private static var waiting: [String: [(NSImage) -> Void]] = [:]
    private static let reader: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Tyto icons"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    /// An application on another computer may refer to a missing path or
    /// a slow mount. Share the request and only carry pixels back to AppKit.
    static func resolve(_ group: ProcessGroup, deliver: @escaping (NSImage) -> Void) {
        let id = group.id
        guard cache[id] == nil, case let .app(path) = group.kind else { return }
        waiting[id, default: []].append(deliver)
        guard waiting[id]?.count == 1 else { return }
        reader.addOperation {
            var rect = CGRect(x: 0, y: 0, width: 96, height: 96)
            let pixels = FileManager.default.fileExists(atPath: path)
                ? NSWorkspace.shared.icon(forFile: path).cgImage(forProposedRect: &rect, context: nil, hints: nil)
                : nil
            DispatchQueue.main.async {
                let image = pixels.map { NSImage(cgImage: $0, size: NSSize(width: 48, height: 48)) } ?? applicationIcon
                cache[id] = image
                waiting.removeValue(forKey: id)?.forEach { $0(image) }
            }
        }
    }

    static func icon(for group: ProcessGroup) -> NSImage {
        if let cached = cache[group.id] { return cached }
        let image: NSImage
        let isAgent = group.name == "Tyto Agent" || group.name == "tyto-agent" || group.name == "memory-lens-agent"
        if isAgent, let agent = Bundle.main.url(forResource: "AgentIcon", withExtension: "icns", subdirectory: nil)
            ?? Bundle(url: Bundle.main.bundleURL.appending(path: "Contents/Helpers/Tyto Agent.app"))?.url(forResource: "AgentIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: agent) {
            cache[group.id] = icon
            return icon
        }
        switch group.kind {
        case .app:
            return applicationIcon
        case .simulator:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iphonesimulator") {
                image = NSWorkspace.shared.icon(forFile: url.path)
            } else {
                image = symbol("iphone")
            }
        case .androidEmulator:
            image = symbol("apps.iphone")
        case .kernel, .system:
            image = symbol("gearshape.2")
        case .executable:
            image = executableIcon
        }
        cache[group.id] = image
        return image
    }

    // Keep a single image per generic icon. Reordering unknown remote apps then
    // leaves the image view alone, even though its process group changed.
    private static let applicationIcon = NSWorkspace.shared.icon(for: .applicationBundle)
    private static let executableIcon = NSWorkspace.shared.icon(for: .unixExecutable)

    static func symbol(_ name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
    }
}

/// A fixed-size icon for live rankings. Changing the image never changes the
/// layout of the row. AppKit still manages the tint of template symbols.
final class ProgramIconView: NSView {
    private var groupID: ProcessGroup.ID?
    func show(_ group: ProcessGroup) {
        let id = group.id
        guard groupID != id else { return }
        groupID = id
        image = Icons.icon(for: group)
        Icons.resolve(group) { [weak self] image in
            guard let self, self.groupID == id else { return }
            self.image = image
        }
    }

    private var symbol: NSImageView?
    var image: NSImage? {
        didSet {
            guard image !== oldValue else { return }
            if let image, image.isTemplate {
                if symbol == nil {
                    let view = NSImageView(frame: bounds)
                    view.imageScaling = .scaleProportionallyUpOrDown
                    view.autoresizingMask = [.width, .height]
                    view.setAccessibilityElement(false)
                    addSubview(view)
                    symbol = view
                }
                symbol?.image = image
                symbol?.isHidden = false
            } else {
                symbol?.isHidden = true
            }
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, !image.isTemplate, image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let w = image.size.width * scale, h = image.size.height * scale
        image.draw(in: NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h))
    }
}

extension NSTableView {
    /// Shows changed rows in the views that are already on screen. Programs change places on
    /// almost every sample, and `reloadData` would build all the rows anew each time. Every row
    /// must need the same kind of view as before.
    func refreshRows(_ fill: (Int) -> Void) {
        let count = dataSource?.numberOfRows?(in: self) ?? 0
        if count != numberOfRows { noteNumberOfRowsChanged() }
        let visible = rows(in: visibleRect)
        guard visible.length > 0, visible.location < count else { return }
        for row in visible.lowerBound..<min(count, visible.upperBound) { fill(row) }
    }
}

extension NSTextField {
    /// Setting the same text again would still lay out and draw.
    func show(_ text: String) { if stringValue != text { stringValue = text } }
}
