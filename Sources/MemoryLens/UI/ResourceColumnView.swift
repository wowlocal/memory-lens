import AppKit
import MemoryLensCore
import MemoryLensFleet

/// One resource in the overview. Narrow, it is a number with a thin meter. With more room comes
/// a picture: the RAM by kind, the load over ten minutes or the space taken on disks.
final class ResourceColumnView: NSView {
    let section: MachineSection
    /// The column of all machines together also carries the captions for the columns below it, and
    /// explains its colors. So does the overview of one machine, which has its own captions.
    let isTotal: Bool
    private let hasCaption: Bool
    var form = OverviewFocus.Form.full { didSet { if form != oldValue { showTexts(); needsLayout = true } } }

    static let captionHeight: CGFloat = 20
    /// Of the number and its lines when the picture is beside them.
    private static let textWidth: CGFloat = 128

    private let caption: NSTextField
    private let value = NSTextField.label(size: 17, weight: .semibold, monospacedDigits: true)
    private let amount = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let note = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    /// Under the wide picture: what its colors or its ends mean.
    private let legend = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let now = NSTextField.label("сейчас", size: 11, color: .secondaryLabelColor)
    private let meter = ShareBarView()
    private let picture: NSView
    private var reading: ResourceReading?
    private var terms = MemoryTerms.mac

    init(_ section: MachineSection, isTotal: Bool, hasCaption: Bool? = nil) {
        self.section = section
        self.isTotal = isTotal
        self.hasCaption = hasCaption ?? isTotal
        caption = .label(section.title, size: 12, weight: .medium, color: .secondaryLabelColor)
        switch section {
        case .memory: picture = RAMBarView()
        case .cpu, .gpu:
            let histogram = HistogramView()
            histogram.color = (section.metric ?? .cpu).color
            picture = histogram
        case .disk, .overview, .agents:
            let bar = ShareBarView()
            bar.radius = 6
            picture = bar
        }
        super.init(frame: .zero)
        picture.layer?.cornerRadius = section == .memory || section == .disk ? 6 : 0
        meter.color = section == .gpu ? Metric.gpu.color : Palette.anonymous
        caption.isHidden = !self.hasCaption
        now.alignment = .right
        legend.maximumNumberOfLines = 2
        legend.lineBreakMode = .byWordWrapping
        legend.cell?.wraps = true
        [caption, value, amount, note, legend, now, meter, picture].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(section.title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }

    // MARK: Contents

    func update(_ reading: ResourceReading, bars: LoadBars?, terms: MemoryTerms = .mac) {
        if let bars, let histogram = picture as? HistogramView { histogram.bars = bars }
        guard reading != self.reading || terms != self.terms else { return }
        self.reading = reading
        self.terms = terms
        if let memory = reading.memory, let bar = picture as? RAMBarView {
            bar.terms = terms
            bar.update(memory)
        }
        let share = reading.fraction ?? 0
        meter.setFraction(share, animated: window != nil)
        if section == .disk {
            let color: NSColor = share > 0.9 ? .systemOrange : Palette.anonymous
            meter.color = color
            (picture as? ShareBarView)?.color = color
            (picture as? ShareBarView)?.setFraction(share, animated: window != nil)
        }
        setAccessibilityValue(reading.spoken)
        toolTip = section == .memory ? nil : reading.spoken
        showTexts()
        needsLayout = true
    }

    private func showTexts() {
        guard let reading else { return }
        value.show(reading.value)
        let size: CGFloat = form == .wide ? 26 : 17
        if value.font?.pointSize != size { value.font = .monospacedDigitSystemFont(ofSize: size, weight: .semibold) }
        amount.show(form == .brief ? "" : reading.amount)
        note.show(form == .brief ? reading.brief : reading.note)
        guard form == .wide else { return }
        switch section {
        case .memory: legend.attributedStringValue = reading.memory.map(kinds) ?? NSAttributedString()
        case .cpu, .gpu: legend.show("10 минут назад")
        case .disk, .overview, .agents: legend.show("")
        }
    }

    /// Dots in the colors of the bar. The summary names them, the machines below say how much.
    private func kinds(_ memory: PhysicalMemory) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for segment in RAMSegment.all where segment.category.id != "free" && segment.bytes(memory) > memory.total / 1000 {
            let label = isTotal ? segment.category.shortTitle : Format.bytes(segment.bytes(memory)).replacingOccurrences(of: " ", with: "\u{A0}")
            // Nothing breaks inside an item, only between them.
            text.append(NSAttributedString(string: "●\u{A0}", attributes: [.foregroundColor: segment.color, .font: NSFont.systemFont(ofSize: 9)]))
            text.append(NSAttributedString(string: label + "   ", attributes: [
                .foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            ]))
        }
        return text
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let top = hasCaption ? Self.captionHeight : 0, width = bounds.width, height = bounds.height - top
        // Text fields keep two points on each side to themselves.
        func place(_ field: NSTextField, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            field.frame = CGRect(x: x - 2, y: top + y, width: width + 4, height: height)
        }
        caption.frame = CGRect(x: -2, y: 0, width: width + 4, height: 16)
        let isLoad = section == .cpu || section == .gpu
        let hasPicture = form != .brief && reading?.fraction != nil
        picture.isHidden = !hasPicture
        meter.isHidden = form != .brief || reading?.fraction == nil
        amount.isHidden = form == .brief
        legend.isHidden = form != .wide || !hasPicture || (isLoad && !isTotal)
        now.isHidden = legend.isHidden || !isLoad

        switch form {
        case .brief:
            let start = ((height - 48) / 2).rounded()
            place(value, 0, start, width, 21)
            meter.frame = CGRect(x: 0, y: top + start + 26, width: width - 8, height: 3)
            place(note, 0, start + (meter.isHidden ? 23 : 34), width, 14)
        case .full:
            place(value, 0, 0, width, 21)
            picture.frame = isLoad ? CGRect(x: 0, y: top + 24, width: width, height: 24) : CGRect(x: 0, y: top + 28, width: width, height: 16)
            place(amount, 0, hasPicture ? 52 : 23, width, 14)
            place(note, 0, 66, width, 14)
        case .wide:
            let start = ((height - 62) / 2).rounded(), x = Self.textWidth, rest = max(20, width - x)
            place(value, 0, start, x - 10, 31)
            place(amount, 0, start + 33, x - 10, 14)
            place(note, 0, start + 48, x - 10, 14)
            if isLoad {
                let axis: CGFloat = isTotal ? 17 : 0
                picture.frame = CGRect(x: x, y: top, width: rest, height: height - axis)
                let endWidth = min(50, rest * 0.4)
                place(legend, x, height - 14, rest - endWidth, 14)
                place(now, x + rest - endWidth, height - 14, endWidth, 14)
            } else {
                picture.frame = CGRect(x: x, y: top + start + (section == .disk ? 19 : 5), width: rest, height: 24)
                place(legend, x, start + 34, rest, 28)
            }
        }
    }
}

/// The four resources side by side, for one machine or for all of them. The same rule places the
/// columns everywhere, so the summary is a header for the list.
final class ResourceColumnsView: NSView {
    private static let gap: CGFloat = 18
    private static let briefWidth: CGFloat = 94

    let columns: [ResourceColumnView]
    var focus = OverviewFocus.all {
        didSet {
            guard focus != oldValue else { return }
            for column in columns { column.form = focus.form(of: column.section) }
            needsLayout = true
        }
    }

    init(isTotal: Bool) {
        columns = MachineSection.resources.map { ResourceColumnView($0, isTotal: isTotal) }
        super.init(frame: .zero)
        columns.forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let count = CGFloat(columns.count), room = bounds.width - Self.gap * (count - 1)
        var x: CGFloat = 0
        for column in columns {
            let width: CGFloat = switch column.form {
            case .brief: Self.briefWidth
            case .full: (room / count).rounded(.down)
            case .wide: room - Self.briefWidth * (count - 1)
            }
            column.frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
            column.layoutSubtreeIfNeeded()
            x += width + Self.gap
        }
    }
}
