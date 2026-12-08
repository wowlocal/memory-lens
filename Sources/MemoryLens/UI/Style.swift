import AppKit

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

enum Metric: Int, CaseIterable {
    case compressed
    case footprint

    var title: String {
        switch self {
        case .compressed: "Сжатые страницы"
        case .footprint: "След в памяти"
        }
    }

    var shortTitle: String {
        switch self {
        case .compressed: "Сжатые"
        case .footprint: "След"
        }
    }

    var help: String {
        switch self {
        case .compressed:
            "Размер страниц до сжатия, привязанный к процессам. В RAM компрессор занимает меньше."
        case .footprint:
            "Показатель macOS для процессов. Уже учитывает сжатые страницы. Сумма по группам может отличаться от физической RAM."
        }
    }

    var color: NSColor { self == .compressed ? Palette.compressed : Palette.anonymous }

    func value(_ group: ProcessGroup) -> UInt64? {
        self == .compressed ? group.compressed : group.footprint
    }

    func value(_ process: ProcessMemory) -> UInt64? {
        self == .compressed ? process.compressed : process.footprint
    }
}

@MainActor
enum Format {
    private static let locale = Locale(identifier: "ru_RU")

    private static let decimal: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let rateFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let percentFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .percent
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let integer: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func bytes(_ bytes: UInt64?) -> String {
        guard let bytes else { return "—" }
        let units: [(UInt64, String)] = [(1_073_741_824, "ГиБ"), (1_048_576, "МиБ"), (1_024, "КиБ")]
        for (scale, unit) in units where bytes >= scale {
            let value = decimal.string(from: NSNumber(value: Double(bytes) / Double(scale))) ?? ""
            return "\(value) \(unit)"
        }
        return "\(bytes) Б"
    }

    static func rate(_ value: Double) -> String {
        rateFormatter.string(from: NSNumber(value: value)) ?? "0"
    }

    static func percent(_ fraction: Double) -> String {
        percentFormatter.string(from: NSNumber(value: fraction)) ?? ""
    }

    static func count(_ value: Int) -> String {
        integer.string(from: NSNumber(value: value)) ?? String(value)
    }

    static func time(_ date: Date) -> String { time.string(from: date) }

    /// Russian plural: 1 процесс, 2 процесса, 5 процессов.
    static func plural(_ value: Int, _ one: String, _ few: String, _ many: String) -> String {
        let mod10 = value % 10, mod100 = value % 100
        let word = if mod10 == 1 && mod100 != 11 { one }
            else if (2...4).contains(mod10) && !(12...14).contains(mod100) { few }
            else { many }
        return "\(count(value)) \(word)"
    }

    static func processes(_ value: Int) -> String { plural(value, "процесс", "процесса", "процессов") }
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

/// App and process-group icons, resolved lazily and cached.
@MainActor
enum Icons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for group: ProcessGroup) -> NSImage {
        if let cached = cache[group.id] { return cached }
        let image: NSImage
        switch group.kind {
        case let .app(bundlePath):
            image = NSWorkspace.shared.icon(forFile: bundlePath)
        case .simulator:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iphonesimulator") {
                image = NSWorkspace.shared.icon(forFile: url.path)
            } else {
                image = symbol("iphone")
            }
        case .androidEmulator:
            image = symbol("apps.iphone")
        case .executable:
            image = executableIcon
        }
        cache[group.id] = image
        return image
    }

    private static let executableIcon = NSWorkspace.shared.icon(for: .unixExecutable)

    static func symbol(_ name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
    }
}
