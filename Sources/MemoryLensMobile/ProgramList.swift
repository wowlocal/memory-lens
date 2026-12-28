#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI
import UIKit

/// The picker and charts keep their state. The ranking reuses cells by position
/// and updates only the rows on screen when the ordering changes.
struct ProgramList: UIViewControllerRepresentable {
    let machine: RemoteMachine
    @Binding var section: MachineSection
    let query: String
    @Binding var selection: ProcessGroup.ID?
    @Environment(Fleet.self) private var fleet

    func makeUIViewController(context: Context) -> ProgramTable {
        let table = ProgramTable(machine: machine, section: $section)
        table.open = { selection = $0 }
        table.refresh = { await fleet.refreshAndWait(machine) }
        return table
    }

    func updateUIViewController(_ table: ProgramTable, context: Context) {
        table.update(machine.snapshot, section: section, query: query)
    }
}

private struct ProgramHeader: View {
    let machine: RemoteMachine
    @Binding var section: MachineSection

    var body: some View {
        VStack(spacing: 14) {
            if let problem = machine.problem {
                Card { Label(problem, systemImage: "wifi.exclamationmark").font(.callout) }
            }
            SectionPicker(section: $section)
            if let memory = machine.memory {
                switch section {
                case .memory:
                    Card { MemoryCard(memory: memory.physical, terms: machine.terms).equatable() }
                    Card { MemoryHistoryCard(machine: machine) }
                case .cpu, .gpu:
                    Card { LoadCard(machine: machine, isGPU: section == .gpu).id(section) }
                default: EmptyView()
                }
            } else if machine.problem == nil {
                Card { HStack { ProgressView(); Text("Ждём первый замер…").foregroundStyle(.secondary) } }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .environment(\.locale, Locale(identifier: "ru_RU"))
    }
}

@MainActor
final class ProgramTable: UITableViewController {
    var open: ((ProcessGroup.ID) -> Void)?
    var refresh: (() async -> Void)?
    private let machine: RemoteMachine
    private let header: UIHostingController<ProgramHeader>
    private var headerWidth: CGFloat = 0
    private var groups: [ProcessGroup] = []
    private var metric = Metric.physical
    private var largest: UInt64 = 0
    private var processCount: Int?
    private var ranking: Task<Void, Never>?
    private var input: Input?
    private let updateKey = UUID().uuidString
    private let scrolling = ScrollActivity()

    private struct Input: Equatable {
        let date: Date?
        let metric: Metric
        let query: String
    }

    init(machine: RemoteMachine, section: Binding<MachineSection>) {
        self.machine = machine
        header = UIHostingController(rootView: ProgramHeader(machine: machine, section: section))
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(ProgramCell.self, forCellReuseIdentifier: "program")
        tableView.rowHeight = ProgramCell.height(for: traitCollection)
        tableView.estimatedRowHeight = 0
        tableView.sectionHeaderTopPadding = 0
        tableView.accessibilityLabel = "Программы"
        addChild(header)
        header.view.backgroundColor = .clear
        header.sizingOptions = .preferredContentSize
        tableView.tableHeaderView = header.view
        header.didMove(toParent: self)
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(reloadReadings), for: .valueChanged)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: ProgramTable, _) in
            self.tableView.rowHeight = ProgramCell.height(for: self.traitCollection)
            self.headerWidth = 0
            self.tableView.reloadData()
        }
    }

    @objc private func reloadReadings() {
        Task { [weak self] in
            await self?.refresh?()
            self?.refreshControl?.endRefreshing()
        }
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        if container === header { headerWidth = 0; view.setNeedsLayout() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = tableView.bounds.width
        guard width > 0, width != headerWidth else { return }
        headerWidth = width
        let height = ceil(header.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        if header.view.frame.height != height {
            header.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
            tableView.tableHeaderView = header.view
        }
    }

    func update(_ snapshot: ProcessSnapshot?, section: MachineSection, query: String) {
        let next = Input(date: snapshot?.date, metric: section.metric ?? .physical, query: query)
        guard next != input else { return }
        input = next
        ranking?.cancel()
        guard let snapshot else { return }
        ranking = Task { [weak self] in
            let result = await rankedPrograms(snapshot, by: next.metric, query: query)
            guard !Task.isCancelled, let self else { return }
            let count = snapshot.processCount
            StillGate.shared.perform(key: updateKey) { [weak self] in
                guard let self, self.input == next else { return }
                self.display(result, metric: next.metric, count: count)
            }
        }
    }

    private func display(_ result: [ProcessGroup], metric: Metric, count: Int) {
        let structuralChange = result.count != groups.count || self.metric != metric || processCount == nil
        processCount = count
        self.metric = metric
        groups = result
        largest = result.first.flatMap(metric.value) ?? 0
        guard isViewLoaded else { return }
        if structuralChange {
            tableView.reloadData()
        } else {
            for path in tableView.indexPathsForVisibleRows ?? [] {
                if let cell = tableView.cellForRow(at: path) as? ProgramCell { configure(cell, at: path.row) }
            }
            if let label = tableView.footerView(forSection: 0)?.textLabel, label.text != footer { label.text = footer }
        }
    }

    private func configure(_ cell: ProgramCell, at row: Int) {
        cell.show(groups.indices.contains(row) ? ProgramRow(groups[row], metric, largest: largest) : nil)
    }

    private var footer: String? {
        processCount.map { "\(Format.processes($0)). \(machine.terms.help(metric))" }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { processCount == nil ? 0 : 1 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { "Программы" }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { footer }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { max(1, groups.count) }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        tableView.dequeueReusableCell(withIdentifier: "program", for: path)
    }

    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt path: IndexPath) {
        // A prefetched cell may have changed rank since it was dequeued.
        if let cell = cell as? ProgramCell { configure(cell, at: path.row) }
    }

    override func tableView(_ tableView: UITableView, willSelectRowAt path: IndexPath) -> IndexPath? {
        groups.indices.contains(path.row) && !groups[path.row].processes.isEmpty ? path : nil
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        guard groups.indices.contains(path.row), !groups[path.row].processes.isEmpty else { return }
        open?(groups[path.row].id)
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt path: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        guard groups.indices.contains(path.row), !groups[path.row].processes.isEmpty else { return nil }
        let group = groups[path.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            func copy(_ title: String, _ symbol: String, _ text: @escaping @MainActor @Sendable () -> String) -> UIAction {
                UIAction(title: title, image: UIImage(systemName: symbol)) { _ in
                    Task { @MainActor in
                        UIPasteboard.general.string = text()
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                }
            }
            var actions: [UIMenuElement] = []
            if let path = group.kind.path { actions.append(copy("Скопировать путь", "doc.on.doc") { path }) }
            actions.append(copy("Скопировать PID процессов", "number") { group.processes.map { String($0.id) }.joined(separator: " ") })
            actions.append(copy("Скопировать список процессов", "list.bullet") { group.listing })
            actions.append(copy("Скопировать название", "textformat") { group.name })
            return UIMenu(children: actions)
        }
    }

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrolling.setMoving(true)
    }
    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scrolling.setMoving(false) }
    }
    override func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scrolling.setMoving(false) }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scrolling.setMoving(false)
    }
}

@concurrent private func rankedPrograms(_ snapshot: ProcessSnapshot, by metric: Metric, query: String) async -> [ProcessGroup] {
    guard !Task.isCancelled else { return [] }
    let groups = MemoryQuery.groups(in: snapshot, metric: metric, search: query, least: metric.isMemory ? 0 : 1)
    return Array(groups.prefix(query.isEmpty ? 100 : 300))
}

private final class ProgramCell: UITableViewCell {
    private let name = UILabel(), value = UILabel(), detail = UILabel()
    private let track = UIView(), bar = UIView()
    private var program: ProgramRow?

    static func height(for traits: UITraitCollection) -> CGFloat {
        let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        let note = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        let large = traits.preferredContentSizeCategory.isAccessibilityCategory
        return (ceil(body.lineHeight) + ceil(note.lineHeight)) * (large ? 2 : 1) + 38
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        isAccessibilityElement = true
        name.font = .preferredFont(forTextStyle: .body)
        value.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedDigitSystemFont(ofSize: 17, weight: .medium))
        detail.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .monospacedDigitSystemFont(ofSize: 12, weight: .regular))
        detail.textColor = .secondaryLabel
        name.lineBreakMode = .byTruncatingMiddle
        for label in [name, value, detail] { label.adjustsFontForContentSizeCategory = true }
        for item in [name, value, detail, track, bar] { contentView.addSubview(item) }
        let color = UIColor(Palette.anonymous)
        track.backgroundColor = color.withAlphaComponent(0.16)
        bar.backgroundColor = color
        track.layer.cornerRadius = 2
        bar.layer.cornerRadius = 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: ProgramRow?) {
        guard item != program || name.text == nil else { return }
        program = item
        let canOpen = item?.isProgram == true
        accessoryType = canOpen ? .disclosureIndicator : .none
        accessibilityTraits = canOpen ? .button : .staticText
        name.text = item?.name ?? "Ничего не найдено"
        value.text = item?.value
        detail.text = item?.detail
        accessibilityLabel = name.text
        accessibilityValue = item.map { $0.value + ", " + $0.detail }
        track.isHidden = item == nil
        bar.isHidden = item == nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds.inset(by: contentView.layoutMargins)
        let height = ceil(name.font.lineHeight)
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let width = large ? bounds.width : min(bounds.width * 0.6, ceil(value.intrinsicContentSize.width))
        value.frame = CGRect(x: bounds.maxX - width, y: 11 + (large ? height : 0), width: width, height: height)
        name.frame = CGRect(x: bounds.minX, y: 11, width: large ? bounds.width : max(0, bounds.width - width - 8), height: height)
        let y = value.frame.maxY + 6
        track.frame = CGRect(x: bounds.minX, y: y, width: bounds.width, height: 4)
        let fraction = program?.fraction ?? 0
        bar.frame = CGRect(x: bounds.minX, y: y, width: fraction == 0 ? 0 : max(4, bounds.width * fraction), height: 4)
        detail.numberOfLines = large ? 2 : 1
        detail.frame = CGRect(x: bounds.minX, y: y + 10, width: bounds.width, height: ceil(detail.font.lineHeight) * (large ? 2 : 1))
    }
}
#endif
