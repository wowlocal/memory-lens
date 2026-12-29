import AppKit
import MemoryLensCore

/// Stays in the browser as the full-screen progress view gives way to live results.
final class DiskScanView: NSStackView {
    private let title = NSTextField.label(size: 13, weight: .semibold)
    private let detail = NSTextField.label(size: 13, weight: .medium)
    private let symbol = NSImageView()
    private let track = ScanTrack()
    private var recounting: Bool?

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 12
        symbol.contentTintColor = .secondaryLabelColor
        symbol.setAccessibilityElement(false)
        [title, track, symbol, detail].forEach(addArrangedSubview)
        setCustomSpacing(6, after: symbol)
        track.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        track.heightAnchor.constraint(equalToConstant: 6).isActive = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ progress: DiskScanProgress, recount: Bool) {
        if recount != recounting {
            recounting = recount
            title.show(recount ? "Пересчёт" : "Сканирование")
            detail.show(recount ? "Показаны предыдущие размеры" : DiskScanProgress.hint)
            symbol.image = Icons.symbol(recount ? "arrow.triangle.2.circlepath" : "clock", size: 14, weight: .medium)
        }
        if isHidden { isHidden = false }
        track.show(progress)
    }

    func stop() {
        track.stop()
        isHidden = true
    }
}

/// One composited highlight keeps moving even when counting many small files.
/// The highlight is clipped to the measured part, or travels freely without an estimate.
private final class ScanTrack: NSView {
    private let fill = CAGradientLayer()
    private let light = CAGradientLayer()
    private var progress: DiskScanProgress?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 3
        fill.cornerRadius = 3
        fill.masksToBounds = true
        layer?.addSublayer(fill)
        fill.addSublayer(light)
        for gradient in [fill, light] {
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Подсчёт размера")
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(settingsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ reading: DiskScanProgress) {
        let changedMode = progress == nil || (progress?.fraction == nil) != (reading.fraction == nil)
        progress = reading
        setAccessibilityValue(reading.amount)
        toolTip = reading.expected == nil ? "Размер папки пока неизвестен" : "Доля учтённых данных от занятого места на диске"
        if changedMode { prepare() }
        resizeFill(animated: !changedMode)
    }

    func stop() {
        progress = nil
        light.removeAllAnimations()
        fill.removeAllAnimations()
    }

    override func layout() {
        super.layout()
        resizeFill(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        prepare()
    }

    @objc private func settingsChanged() { prepare() }

    private func prepare() {
        guard let progress else { return }
        let unknown = progress.fraction == nil
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withLayerTransaction {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            let alpha: CGFloat = unknown && !still ? 0.20 : 1
            let colors = [NSColor.systemIndigo, .systemBlue, .systemTeal].map { $0.withAlphaComponent(alpha).cgColor }
            let clear = NSColor.clear.cgColor
            fill.colors = unknown && still ? [clear] + colors + [clear] : colors
            let tint = unknown ? NSColor.systemCyan : .white.withAlphaComponent(0.6)
            light.colors = [tint.withAlphaComponent(0).cgColor, tint.cgColor, tint.withAlphaComponent(0).cgColor]
            light.isHidden = still
            light.removeAnimation(forKey: "sweep")
            if !still {
                let sweep = CABasicAnimation(keyPath: "locations")
                sweep.fromValue = [-0.5, -0.25, 0]
                sweep.toValue = [1, 1.25, 1.5]
                sweep.duration = unknown ? 1.7 : 2.4
                sweep.repeatCount = .infinity
                sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                light.add(sweep, forKey: "sweep")
            }
        }
    }

    private func resizeFill(animated: Bool) {
        guard let progress, bounds.width > 0 else { return }
        let width = bounds.width * (progress.fraction ?? 1)
        let smooth = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withLayerTransaction(duration: smooth ? 0.28 : nil) {
            fill.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            light.frame = fill.bounds
        }
    }
}

/// A non-interactive, short-lived explanation at the point of the attempted navigation.
final class DiskScanHint: NSVisualEffectView {
    private var dismissal: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        let icon = NSImageView(image: Icons.symbol("clock", size: 14, weight: .medium))
        let label = NSTextField.label(DiskScanProgress.hint, size: 13, weight: .medium)
        let row = NSStackView(views: [icon, label])
        row.spacing = 7
        pinned(row, insets: .init(top: 8, left: 13, bottom: 8, right: 13))
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func present(near point: NSPoint, in container: NSView) {
        dismissal?.cancel()
        if superview == nil { container.addSubview(self) }
        let area = container.bounds.insetBy(dx: 6, dy: 6)
        let size = fittingSize
        let above = point.y + 16
        frame = NSRect(x: min(max(point.x - size.width / 2, area.minX), area.maxX - size.width),
                       y: above + size.height <= area.maxY ? above : max(area.minY, point.y - size.height - 16),
                       width: size.width, height: size.height).integral
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.45
            fade.toValue = 1
            fade.duration = 0.14
            layer?.add(fade, forKey: "appear")
        }
        if let window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: DiskScanProgress.hint, .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled { self?.dismiss() }
        }
    }

    func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        removeFromSuperview()
    }
}
