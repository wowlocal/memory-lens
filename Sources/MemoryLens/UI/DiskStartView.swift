import AppKit
import LensWire
import MemoryLensCore

/// Where to look for what takes space. One click on a place starts, there is nothing else to set.
final class DiskPlacesView: NSStackView {
    struct Place {
        let title: String
        let detail: String
        let symbol: String
        let path: String
        /// Part of the disk in use. Nil for a folder, whose size is not known before a scan.
        let used: Double?
        /// Shown instead of the path.
        var hint: String?
    }

    var onChoose: ((Place) -> Void)?
    private let list = NSStackView()
    private var volumeButtons: [String: DiskPlaceButton] = [:]
    private let folderTitle = NSTextField.label("Часто занимают место", size: 14, weight: .semibold)
    private let folderList = NSStackView()
    private let age = NSTextField.label(size: 13, color: .secondaryLabelColor)
    private let recount = NSButton()
    var onRecount: (() -> Void)?
    var onAccess: (() -> Void)?
    var onSnapshots: (() -> Void)?
    private let snapshots = NSButton()
    var showsSnapshots: Bool {
        get { !snapshots.isHidden }
        set { snapshots.isHidden = !newValue }
    }
    private let access = NSStackView()

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        let title = NSTextField.label("Что занимает место?", size: 26, weight: .semibold)
        let detail = NSTextField.label("Выберите папку или диск", size: 14, color: .secondaryLabelColor)
        list.orientation = .vertical
        list.spacing = 10
        folderList.orientation = .vertical
        folderList.spacing = 8
        recount.title = "Пересчитать всё"
        recount.bezelStyle = .glass
        recount.target = self
        recount.action = #selector(recountAll)
        snapshots.title = "Снимки Time Machine…"
        snapshots.image = Icons.symbol("clock.arrow.circlepath", size: 13)
        snapshots.imagePosition = .imageLeading
        snapshots.bezelStyle = .glass
        snapshots.isHidden = true
        snapshots.target = self
        snapshots.action = #selector(reviewSnapshots)
        let footer = NSStackView(views: [age, NSView(), snapshots, recount])
        age.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let lock = NSImageView(image: Icons.symbol("lock.shield", size: 18))
        lock.contentTintColor = .systemOrange
        let closed = NSTextField.label("macOS закрывает часть папок, их не посчитать", size: 13)
        closed.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let allow = NSButton(title: "Открыть доступ…", target: self, action: #selector(allowAccess))
        allow.bezelStyle = .glass
        [lock, closed, NSView(), allow].forEach(access.addArrangedSubview)
        access.spacing = 10
        access.isHidden = true
        [title, detail, access, list, folderTitle, folderList, footer].forEach(addArrangedSubview)
        access.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        setCustomSpacing(16, after: access)
        setCustomSpacing(16, after: folderList)
        footer.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        setCustomSpacing(22, after: detail)
        setCustomSpacing(22, after: list)
        setCustomSpacing(10, after: folderTitle)
        folderList.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        list.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func recountAll() { onRecount?() }
    @objc private func allowAccess() { onAccess?() }
    @objc private func reviewSnapshots() { onSnapshots?() }

    /// Says that macOS keeps some folders closed, and offers to change that.
    var lacksAccess: Bool {
        get { !access.isHidden }
        set { access.isHidden = !newValue }
    }

    /// `folders` go below in two columns: caches and other places that grow large unnoticed.
    /// `counted` says how old the sizes are, or is nil before the first scan.
    func show(_ places: [Place], folders: [Place], counted: String?) {
        age.stringValue = counted ?? "Размеры папок ещё не посчитаны"
        recount.title = counted == nil ? "Посчитать" : "Пересчитать всё"
        volumeButtons.removeAll(keepingCapacity: true)
        (list.arrangedSubviews + folderList.arrangedSubviews).forEach { $0.removeFromSuperview() }
        folderTitle.isHidden = folders.isEmpty
        folderList.isHidden = folders.isEmpty
        for start in stride(from: 0, to: folders.count, by: 2) {
            let row = NSStackView()
            row.spacing = 8
            row.distribution = .fillEqually
            for place in folders[start..<min(start + 2, folders.count)] {
                let button = DiskPlaceButton(place, isCompact: true)
                button.onClick = { [weak self] in self?.onChoose?(place) }
                row.addArrangedSubview(button)
            }
            if row.arrangedSubviews.count == 1 { row.addArrangedSubview(NSView()) }
            folderList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: folderList.widthAnchor).isActive = true
        }
        for place in places {
            let card = DiskPlaceButton(place)
            if place.used != nil { volumeButtons[place.path] = card }
            card.onClick = { [weak self] in self?.onChoose?(place) }
            list.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    func updateVolume(_ place: Place) { volumeButtons[place.path]?.updateVolume(place) }
}

private final class DiskPlaceButton: HoverButton {
    private var capacity: NSTextField?
    private var meter: FillBar?

    func updateVolume(_ place: DiskPlacesView.Place) {
        guard let used = place.used, let capacity, let meter else { return }
        if capacity.stringValue != place.detail {
            capacity.show(place.detail)
            setAccessibilityLabel("\(place.title). \(place.detail)")
        }
        meter.fraction = used
        meter.color = used > 0.9 ? .systemOrange : Palette.anonymous
    }

    init(_ place: DiskPlacesView.Place, isCompact: Bool = false) {
        super.init(radius: isCompact ? 10 : 14)
        setAccessibilityLabel("\(place.title). \(place.detail)")
        toolTip = place.hint ?? place.path

        guard !isCompact else {
            arrangeCompact(place)
            return
        }
        let icon = NSImageView(image: Icons.symbol(place.symbol, size: 24))
        icon.contentTintColor = Palette.anonymous
        let name = NSTextField.label(place.title, size: 16, weight: .medium)
        let detail = NSTextField.label(place.detail, size: 13, color: .secondaryLabelColor, monospacedDigits: true)
        let text = NSStackView(views: [name, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        if place.used != nil {
            let bar = FillBar(height: 6)
            meter = bar
            capacity = detail
            detail.maximumNumberOfLines = 3
            detail.usesSingleLineMode = false
            detail.cell?.wraps = true
            detail.lineBreakMode = .byWordWrapping
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            updateVolume(place)
            text.insertArrangedSubview(bar, at: 1)
            text.setCustomSpacing(8, after: name)
            text.setCustomSpacing(7, after: bar)
            bar.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        }
        let arrow = NSImageView(image: Icons.symbol("chevron.right", size: 13, weight: .semibold))
        arrow.contentTintColor = .tertiaryLabelColor
        for view in [icon, text, arrow] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18), icon.widthAnchor.constraint(equalToConstant: 34),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            text.trailingAnchor.constraint(equalTo: arrow.leadingAnchor, constant: -16),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 14), text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            arrow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18), arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    /// One line: the symbol, the name and, when it is known, the size.
    private func arrangeCompact(_ place: DiskPlacesView.Place) {
        let icon = NSImageView(image: Icons.symbol(place.symbol, size: 14))
        icon.contentTintColor = DiskKind.of(place.path, isFolder: true).color
        let name = NSTextField.label(place.title, size: 13, weight: .medium)
        let size = NSTextField.label(place.detail, size: 13, color: .secondaryLabelColor, monospacedDigits: true)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [icon, name, size] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 38),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), icon.widthAnchor.constraint(equalToConstant: 22),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(lessThanOrEqualTo: size.leadingAnchor, constant: -8),
            size.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.18 : isHovered ? 0.13 : 0.07).setFill()
        shape.fill()
        NSColor.labelColor.withAlphaComponent(isHovered ? 0.22 : 0.1).setStroke()
        shape.stroke()
    }
}

/// How far a scan got.
final class DiskProgressView: NSStackView {
    var onCancel: (() -> Void)?
    private let title = NSTextField.label(size: 16, weight: .medium)
    private let amount = NSTextField.label(size: 40, weight: .semibold, monospacedDigits: true)
    private let detail = NSTextField.label(size: 14, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = NSProgressIndicator()

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        spacing = 8
        bar.style = .bar
        bar.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let cancel = NSButton(title: "Отменить", target: self, action: #selector(cancelled))
        cancel.bezelStyle = .glass
        cancel.controlSize = .large
        cancel.keyEquivalent = "\u{1b}"
        [title, amount, bar, detail, cancel].forEach(addArrangedSubview)
        setCustomSpacing(14, after: amount)
        setCustomSpacing(12, after: bar)
        setCustomSpacing(20, after: detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `expected` is what the disk says is in use. Without it nobody knows how much is left.
    func show(_ name: String, files: UInt64, allocated: UInt64, expected: UInt64?) {
        title.stringValue = "Считаем «\(name)»"
        amount.stringValue = files == 0 ? "…" : Format.diskBytes(allocated)
        detail.stringValue = files == 0 ? "Читаем папки" : Format.plural(Int(files), "файл", "файла", "файлов")
        if let expected, expected > 0, files > 0 {
            bar.isIndeterminate = false
            // The rest may be out of reach, so the bar never claims to be done.
            bar.doubleValue = min(99, Double(allocated) / Double(expected) * 100)
        } else {
            bar.isIndeterminate = true
        }
        bar.startAnimation(nil)
    }

    @objc private func cancelled() { onCancel?() }
}

/// A rounded bar filled up to a part of its width.
final class FillBar: NSView {
    var fraction = 0.0 { didSet { needsDisplay = true } }
    var color = NSColor.systemBlue { didSet { needsDisplay = true } }

    init(height: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        color.setFill()
        let width = max(bounds.height, bounds.width * min(1, max(0, fraction)))
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: radius, yRadius: radius).fill()
    }
}
