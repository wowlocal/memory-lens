import AppKit
import LensWire
import MemoryLensCore

/// One agent or one resource, ready to be drawn.
struct WorkRow: Equatable {
    struct Line: Equatable {
        var symbol: String
        var color: NSColor
        var text: String
        var detail = ""
    }

    var id: String
    var symbol: String
    var color: NSColor
    var title: String
    var subtitle: String
    var value: String
    var load: String
    var details = ""
    var tags: [WorkBoard.Holding] = []
    var lines: [Line] = []
    /// Shown quieter: nobody uses it, or nobody is left to use it.
    var isDim = false
}

@MainActor
extension WorkRow {
    init(_ agent: WorkBoard.Agent) {
        self.init(id: agent.id, symbol: CodingAgent.symbol(of: agent.kind), color: CodingAgent.color(of: agent.kind), title: agent.title, subtitle: agent.subtitle,
                  value: Format.bytes(agent.memory), load: agent.load, details: agent.details, tags: agent.holds,
                  lines: agent.parts.map { Line(symbol: "scope", color: .secondaryLabelColor, text: $0.task, detail: $0.detail) }, isDim: agent.state != .running)
    }

    init(_ resource: WorkBoard.Resource) {
        self.init(id: resource.id, symbol: resource.symbol, color: resource.users.isEmpty ? .systemGray : Palette.anonymous, title: resource.title,
                  subtitle: resource.name, value: resource.memory.map { Format.bytes($0) } ?? "",
                  load: resource.load)
        lines = resource.users.map { Line(symbol: CodingAgent.symbol(of: $0.kind), color: CodingAgent.color(of: $0.kind), text: $0.who, detail: $0.detail()) }
            + resource.waiting.map { Line(symbol: "hourglass", color: .secondaryLabelColor, text: $0.who, detail: $0.detail(isWaiting: true)) }
        if lines.isEmpty { lines = [Line(symbol: "questionmark", color: .tertiaryLabelColor, text: "", detail: "Кто использует, неизвестно")] }
        isDim = resource.users.isEmpty
    }
}

/// A titled column of rows. Rows are kept and filled anew, because the numbers change all the time
/// and what they belong to hardly ever does.
final class WorkListView: NSView {
    var onMenu: ((String) -> NSMenu?)?
    private let title: NSTextField
    private let count = NSTextField.label(size: 13, color: .secondaryLabelColor, monospacedDigits: true)
    private let stack = NSStackView()
    private let more = NSTextField.label(size: 13, weight: .semibold, color: .secondaryLabelColor)
    private let placeholder = NSTextField(wrappingLabelWithString: "")
    private var views: [WorkRowView] = []
    private var firstRows = 0

    init(title: String) {
        self.title = .label(title, size: 15, weight: .semibold)
        super.init(frame: .zero)
        placeholder.font = .systemFont(ofSize: 13)
        placeholder.textColor = .secondaryLabelColor
        placeholder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        let scroll = NSScrollView(), clip = TopClipView()
        clip.drawsBackground = false
        scroll.contentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        let head = NSStackView(views: [self.title, count])
        head.spacing = 8
        head.alignment = .firstBaseline
        for view in [head, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: topAnchor), head.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 12), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.topAnchor.constraint(equalTo: clip.topAnchor), stack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            stack.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `second` goes below under a title of its own.
    func show(_ first: [WorkRow], and second: [WorkRow] = [], titled secondTitle: String = "", placeholder text: String) {
        let rows = first + second
        count.show(first.isEmpty ? "" : "\(first.count)")
        if views.count != rows.count || firstRows != first.count || stack.arrangedSubviews.isEmpty {
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            while views.count < rows.count { views.append(WorkRowView()) }
            views.removeLast(views.count - rows.count)
            firstRows = first.count
            var items: [NSView] = Array(views.prefix(first.count))
            if first.isEmpty { items.append(placeholder) }
            if !second.isEmpty { items.append(more) }
            items += Array(views.dropFirst(first.count))
            for item in items {
                stack.addArrangedSubview(item)
                item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if let last = items.firstIndex(of: more), last > 0 { stack.setCustomSpacing(18, after: items[last - 1]) }
        }
        more.show(secondTitle)
        placeholder.show(text)
        for (view, row) in zip(views, rows) {
            view.show(row)
            view.onMenu = onMenu
        }
    }

    private final class TopClipView: NSClipView { override var isFlipped: Bool { true } }
}

private final class WorkRowView: NSView {
    var onMenu: ((String) -> NSMenu?)?
    private var row: WorkRow?
    private let badge = Badge()
    private let title = NSTextField.label(size: 14, weight: .semibold)
    private let subtitle = NSTextField.label(size: 12, color: .secondaryLabelColor)
    private let value = NSTextField.label(size: 14, weight: .semibold, monospacedDigits: true)
    private let load = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let details = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let lines = NSStackView()
    private let tags = TagFlow()

    init() {
        super.init(frame: .zero)
        for field in [title, subtitle, details] { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        for field in [value, load] {
            field.setContentHuggingPriority(.required, for: .horizontal)
            field.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        func line(_ left: NSTextField, _ right: NSTextField) -> NSStackView {
            let line = NSStackView(views: [left, NSView(), right])
            line.alignment = .firstBaseline
            line.spacing = 6
            return line
        }
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 5
        let content = NSStackView(views: [line(title, value), line(subtitle, load), details, tags, lines])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 3
        content.setCustomSpacing(8, after: content.arrangedSubviews[2])
        content.setCustomSpacing(8, after: content.arrangedSubviews[1])
        content.detachesHiddenViews = true
        for view in content.arrangedSubviews { view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        for view in [badge, content] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), badge.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            badge.widthAnchor.constraint(equalToConstant: 32), badge.heightAnchor.constraint(equalToConstant: 32),
            content.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 11), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: WorkRow) {
        guard row != self.row else { return }
        let old = self.row
        self.row = row
        badge.show(row.symbol, row.color)
        title.show(row.title)
        subtitle.show(row.subtitle)
        value.show(row.value)
        load.show(row.load)
        details.show(row.details)
        title.textColor = row.isDim ? .secondaryLabelColor : .labelColor
        value.textColor = title.textColor
        subtitle.superview?.isHidden = row.subtitle.isEmpty && row.load.isEmpty
        details.isHidden = row.details.isEmpty
        if old?.tags != row.tags { tags.show(row.tags) }
        tags.isHidden = row.tags.isEmpty
        lines.isHidden = row.lines.isEmpty
        if old?.lines != row.lines { fillLines(row.lines) }
        toolTip = [row.title, row.subtitle, row.details].filter { !$0.isEmpty }.joined(separator: "\n")
        setAccessibilityLabel(([row.title, row.subtitle, row.value, row.load, row.details] + row.tags.map { "занимает: \($0.title)" } + row.lines.map { "\($0.text): \($0.detail)" })
            .filter { !$0.isEmpty }.joined(separator: ". "))
        if old?.isDim != row.isDim { needsDisplay = true }
    }

    private func fillLines(_ items: [WorkRow.Line]) {
        lines.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in items {
            let icon = NSImageView(image: Icons.symbol(item.symbol, size: 11, weight: .semibold))
            icon.contentTintColor = item.color
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            let who = NSTextField.label(item.text, size: 12, weight: .medium), detail = NSTextField.label(item.detail, size: 12, color: .secondaryLabelColor)
            who.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            who.setContentHuggingPriority(.required, for: .horizontal)
            who.isHidden = item.text.isEmpty
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let line = NSStackView(views: [icon, who, detail])
            line.spacing = 6
            lines.addArrangedSubview(line)
            line.widthAnchor.constraint(lessThanOrEqualTo: lines.widthAnchor).isActive = true
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { row.flatMap { onMenu?($0.id) } }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSColor.labelColor.withAlphaComponent(row?.isDim == true ? 0.035 : 0.07).setFill()
        shape.fill()
        NSColor.labelColor.withAlphaComponent(0.1).setStroke()
        shape.stroke()
    }

    private final class Badge: NSView {
        private let icon = NSImageView()
        private var symbol = ""
        private var color = NSColor.systemGray { didSet { if color != oldValue { needsDisplay = true } } }

        init() {
            super.init(frame: .zero)
            pinned(icon)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ symbol: String, _ color: NSColor) {
            if symbol != self.symbol { icon.image = Icons.symbol(symbol, size: 15, weight: .semibold) }
            self.symbol = symbol
            self.color = color
            icon.contentTintColor = color
        }

        override func draw(_ dirtyRect: NSRect) {
            color.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        }
    }
}

/// What an agent holds, as small capsules that wrap to the next line.
private final class TagFlow: NSView {
    private static let gap: CGFloat = 6, line: CGFloat = 22
    private var height: CGFloat = 0

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height) }

    func show(_ tags: [WorkBoard.Holding]) {
        subviews.forEach { $0.removeFromSuperview() }
        for tag in tags { addSubview(Tag(tag)) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 0, y: CGFloat = 0
        for view in subviews {
            let width = min(view.fittingSize.width, bounds.width)
            if x > 0, x + width > bounds.width { (x, y) = (0, y + Self.line + Self.gap) }
            view.frame = NSRect(x: x, y: y, width: width, height: Self.line)
            x += width + Self.gap
        }
        let new = subviews.isEmpty ? 0 : y + Self.line
        guard new != height else { return }
        height = new
        invalidateIntrinsicContentSize()
    }

    private final class Tag: NSView {
        init(_ tag: WorkBoard.Holding) {
            super.init(frame: .zero)
            toolTip = tag.note.isEmpty ? nil : tag.note
            let icon = NSImageView(image: Icons.symbol(tag.symbol, size: 10, weight: .semibold))
            icon.contentTintColor = Palette.anonymous
            let content = NSStackView(views: [icon, NSTextField.label(tag.title, size: 11, weight: .medium)])
            content.spacing = 4
            pinned(content, insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 9))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func draw(_ dirtyRect: NSRect) {
            Palette.anonymous.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
    }
}

/// The RAM of the machine with the part of every agent in it, and of the simulators after them.
final class WorkBar: NSView {
    private struct Part: Equatable { var size: UInt64, color: NSColor }
    private var parts: [Part] = []
    private var total: UInt64 = 1

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 14).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ board: WorkBoard, total: UInt64?) {
        let agents = (board.agents + board.leftovers).map { Part(size: $0.memory, color: CodingAgent.color(of: $0.kind).withAlphaComponent($0.state == .running ? 1 : 0.5)) }
        let parts = agents + [Part(size: board.deviceMemory, color: .tertiaryLabelColor)], sum = parts.reduce(0) { $0 + $1.size }
        let whole = max(1, total ?? sum, sum)
        guard parts != self.parts || whole != self.total else { return }
        (self.parts, self.total) = (parts, whole)
        toolTip = "Агенты и, серым, симуляторы и эмуляторы относительно всей RAM"
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).addClip()
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        bounds.fill()
        var x: CGFloat = 0
        for part in parts {
            let width = bounds.width * CGFloat(part.size) / CGFloat(total)
            part.color.setFill()
            NSRect(x: x, y: 0, width: max(0, width - (width > 4 ? 2 : 0)), height: bounds.height).fill()
            x += width
        }
    }
}
