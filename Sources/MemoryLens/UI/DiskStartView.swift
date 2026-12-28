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
    private var mainButtons: [DiskPlaceButton] = []
    private var folderButtons: [DiskPlaceButton] = []
    private let folderTitle = NSTextField.label("Часто занимают место", size: 14, weight: .semibold)
    private let folderList = FolderGrid()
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
        age.show(counted ?? "Размеры папок ещё не посчитаны")
        let title = counted == nil ? "Посчитать" : "Пересчитать всё"
        if recount.title != title { recount.title = title }
        // A new sample usually changes only the free-space or age label.
        // Keep the existing buttons, tracking areas and stack constraints.
        if mainButtons.count == places.count, folderButtons.count == folders.count,
           zip(mainButtons, places).allSatisfy({ $0.matches($1) }),
           zip(folderButtons, folders).allSatisfy({ $0.matches($1) }) {
            for (button, place) in zip(mainButtons, places) { button.updateVolume(place) }
            for (button, place) in zip(folderButtons, folders) { button.updateVolume(place) }
            return
        }
        volumeButtons.removeAll(keepingCapacity: true)
        mainButtons.removeAll(keepingCapacity: true)
        folderButtons.removeAll(keepingCapacity: true)
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        folderTitle.isHidden = folders.isEmpty
        folderList.isHidden = folders.isEmpty
        for place in folders {
            let button = DiskPlaceButton(place, isCompact: true)
            button.onClick = { [weak self] in self?.onChoose?(place) }
            folderButtons.append(button)
        }
        folderList.replaceButtons(folderButtons)
        for place in places {
            let card = DiskPlaceButton(place)
            mainButtons.append(card)
            if place.used != nil { volumeButtons[place.path] = card }
            card.onClick = { [weak self] in self?.onChoose?(place) }
            list.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    func updateVolume(_ place: Place) { volumeButtons[place.path]?.updateVolume(place) }
}

/// A fixed two-column grid needs only one height for Auto Layout.
private final class FolderGrid: NSView {
    override var isFlipped: Bool { true }
    private var buttons: [NSButton] = []

    func replaceButtons(_ new: [NSButton]) {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = new
        buttons.forEach(addSubview)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let rows = (buttons.count + 1) / 2
        return NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(max(0, rows * 46 - 8)))
    }

    override func layout() {
        super.layout()
        let width = max(0, floor((bounds.width - 8) / 2))
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: index.isMultiple(of: 2) ? 0 : width + 8,
                                  y: CGFloat(index / 2) * 46, width: width, height: 38)
        }
    }
}

private final class DiskPlaceButton: HoverButton {
    private let original: DiskPlacesView.Place
    private var capacity: NSTextField?
    private var compact: (icon: NSImageView, name: NSTextField)?
    private var meter: FillBar?

    func matches(_ place: DiskPlacesView.Place) -> Bool {
        original.path == place.path && original.title == place.title && original.symbol == place.symbol
            && original.hint == place.hint && (original.used == nil) == (place.used == nil)
    }

    func updateVolume(_ place: DiskPlacesView.Place) {
        guard let capacity else { return }
        if capacity.stringValue != place.detail {
            capacity.show(place.detail)
            if compact != nil { needsLayout = true }
            setAccessibilityLabel("\(place.title). \(place.detail)")
        }
        guard let used = place.used, let meter else { return }
        meter.fraction = used
        meter.color = used > 0.9 ? .systemOrange : Palette.anonymous
    }

    init(_ place: DiskPlacesView.Place, isCompact: Bool = false) {
        original = place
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
        capacity = detail
        let text = NSStackView(views: [name, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        if place.used != nil {
            let bar = FillBar(height: 6)
            meter = bar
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
        capacity = size
        size.alignment = .right
        compact = (icon, name)
        [icon, name, size].forEach(addSubview)
    }

    override func layout() {
        super.layout()
        guard let compact, let capacity else { return }
        let width = bounds.width, size = min(ceil(capacity.intrinsicContentSize.width) + 8, max(0, width - 58))
        let y = floor((bounds.height - 18) / 2)
        compact.icon.frame = NSRect(x: 12, y: y, width: 22, height: 18)
        compact.name.frame = NSRect(x: 42, y: y, width: max(0, width - size - 62), height: 18)
        capacity.frame = NSRect(x: width - 12 - size, y: y, width: size, height: 18)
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
