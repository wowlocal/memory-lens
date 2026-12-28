import AppKit
import MemoryLensCore

/// Soft colour fields behind the glass, so Liquid Glass has something to refract.
/// Static layers: they only move on resize and recolour when memory pressure changes.
final class AmbientBackgroundView: NSView {
    private struct Blob {
        let layer = CAGradientLayer()
        let center: CGPoint
        let radius: CGFloat
    }

    private let blobs: [Blob] = [
        Blob(center: CGPoint(x: 0.10, y: 0.95), radius: 0.62),
        Blob(center: CGPoint(x: 0.92, y: 0.78), radius: 0.50),
        Blob(center: CGPoint(x: 0.55, y: 0.02), radius: 0.70),
    ]

    var pressure: Pressure? {
        didSet {
            guard pressure != oldValue else { return }
            withLayerTransaction(duration: 1.2) { applyColors() }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        for blob in blobs {
            blob.layer.type = .radial
            blob.layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            blob.layer.endPoint = CGPoint(x: 1, y: 1)
            layer?.addSublayer(blob.layer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// One Core Animation transaction for the incoming cards and the list.
    /// The clip, scroller, divider and toolbar keep their actual positions.
    func enter(fromTrailing: Bool, programRows: CALayer?) {
        let key = "sectionEntry"
        let cards = subviews.compactMap { $0.isHidden ? nil : $0.layer }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            for card in cards { card.removeAnimation(forKey: key) }
            programRows?.removeAnimation(forKey: key)
            return
        }
        let right = (userInterfaceLayoutDirection == .leftToRight) == fromTrailing
        let transition = CABasicAnimation(keyPath: "transform.translation.x")
        transition.toValue = 0.0
        transition.isAdditive = true
        transition.duration = 0.16
        transition.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.72, 0.24, 1)
        transition.fromValue = right ? 22.0 : -22.0
        for card in cards { card.add(transition, forKey: key) }
        if let programRows {
            transition.fromValue = right ? 10.0 : -10.0
            programRows.add(transition, forKey: key)
        }
    }

    override func layout() {
        super.layout()
        let extent = max(bounds.width, bounds.height)
        withLayerTransaction {
            for blob in blobs {
                let diameter = extent * blob.radius * 2
                blob.layer.frame = CGRect(
                    x: bounds.width * blob.center.x - diameter / 2,
                    y: bounds.height * blob.center.y - diameter / 2,
                    width: diameter, height: diameter
                )
            }
        }
    }

    private func applyColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let base: [NSColor] = switch pressure {
        case .elevated: [.systemOrange, .systemPink, .systemYellow]
        case .critical: [.systemRed, .systemOrange, .systemPink]
        default: [Palette.compressed, Palette.anonymous, Palette.files]
        }
        let alpha: [CGFloat] = dark ? [0.34, 0.26, 0.22] : [0.22, 0.17, 0.15]
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (index, blob) in blobs.enumerated() {
                let color = base[index]
                blob.layer.colors = [
                    color.withAlphaComponent(alpha[index]).cgColor,
                    color.withAlphaComponent(alpha[index] * 0.35).cgColor,
                    color.withAlphaComponent(0).cgColor,
                ]
                blob.layer.locations = [0, 0.55, 1]
            }
        }
    }
}

/// A Liquid Glass panel hosting arbitrary content with standard padding.
final class GlassCard: NSGlassEffectView {
    init(content: NSView, padding: NSEdgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18),
         cornerRadius: CGFloat = 22) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        self.cornerRadius = cornerRadius
        style = .regular
        let host = NSView()
        host.pinned(content, insets: padding)
        contentView = host
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
