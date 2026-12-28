#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// One machine: everything at a glance first, then each resource with its programs.
struct MachineView: View {
    let machine: RemoteMachine
    @Environment(Fleet.self) private var fleet
    @State private var section: MachineSection
    private var metric: Metric { section.metric ?? .physical }
    @State private var search = ""
    /// Sorting hundreds of programs belongs to a new list, not to every redraw.
    @State private var programs: [ProgramRow] = []

    /// `section` is the one to begin with.
    init(machine: RemoteMachine, section: MachineSection = .overview) {
        self.machine = machine
        _section = State(initialValue: section)
    }

    var body: some View {
        Group {
            if section == .overview, search.isEmpty {
                MachineOverview(machine: machine, section: $section)
            } else {
                list
            }
        }
        .onChange(of: section) { fleet.opened[machine.id] = section }
        .navigationDestination(for: DiskPath.self) { FolderView(machine: machine, path: $0.path).id($0) }
        #if DEBUG
        .task {
            if let raw = ProcessInfo.processInfo.environment["MEMORY_LENS_SECTION"], let number = Int(raw) {
                section = MachineSection(rawValue: number) ?? .overview
            }
        }
        #endif
        .navigationTitle(machine.name)
        .navigationSubtitle(subtitle)
        .searchable(text: $search, prompt: "Приложение, процесс или PID")
        .refreshable { fleet.refresh() }
        .navigationDestination(for: ProcessGroup.ID.self) { GroupView(machine: machine, groupID: $0) }
    }

    private var list: some View {
        List {
            if let problem = machine.problem {
                Section { Label(problem, systemImage: "wifi.exclamationmark").font(.callout) }
            }
            SectionPicker(section: $section).listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            if let memory = machine.memory {
                switch section {
                case .overview: EmptyView()
                case .memory:
                    Section { MemoryCard(memory: memory.physical, terms: machine.terms).equatable() }
                    Section { MemoryHistoryCard(machine: machine) }
                case .cpu, .gpu: Section { LoadCard(machine: machine, isGPU: section == .gpu).id(section) }
                case .disk: DiskSection(machine: machine)
                case .agents: AgentsSection(machine: machine)
                }
            } else if machine.problem == nil {
                Section { HStack { ProgressView(); Text("Ждём первый замер…").foregroundStyle(.secondary) } }
            }
            // A search in the overview finds programs too.
            if section.listsPrograms || section == .overview { groups }
        }
        .listSectionSpacing(14)
        .onChange(of: RankingKey(date: machine.snapshot?.date, metric: metric, search: search), initial: true) { rank() }
    }

    private func rank() {
        let groups = machine.snapshot.map { MemoryQuery.groups(in: $0, metric: metric, search: search, least: metric.isMemory ? 0 : 1) } ?? []
        let largest = groups.first.flatMap(metric.value) ?? 0
        programs = groups.prefix(search.isEmpty ? 100 : 300).map { ProgramRow($0, metric, largest: largest) }
    }

    private var subtitle: String {
        guard let info = machine.info else { return machine.stateText }
        return [info.systemVersion, info.processor].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private var groups: some View {
        if let snapshot = machine.snapshot {
            Section {
                ForEach(programs) { program in
                    if program.isProgram {
                        NavigationLink(value: program.id) { ProgramRowView(program: program).equatable() }
                            .contextMenu { CopyProgramButtons(machine: machine, id: program.id, name: program.name, path: program.path) }
                    } else {
                        ProgramRowView(program: program).equatable()
                    }
                }
                if programs.isEmpty { Text("Ничего не найдено").foregroundStyle(.secondary) }
            } header: {
                Text("Программы")
            } footer: {
                Text("\(Format.processes(snapshot.processCount)). \(machine.terms.help(metric))")
            }
        }
    }
}

struct SectionPicker: View {
    @Binding var section: MachineSection

    var body: some View {
        Picker("Раздел", selection: $section) { ForEach(MachineSection.allCases, id: \.self) { Text($0.title) } }
            .pickerStyle(.segmented)
    }
}

private struct RankingKey: Equatable {
    let date: Date?
    let metric: Metric
    let search: String
}

struct MemoryCard: View, Equatable {
    let memory: PhysicalMemory
    let terms: MemoryTerms

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Физическая RAM").font(.subheadline).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Format.bytes(memory.used)).font(.title.weight(.semibold)).monospacedDigit()
                    Text("из \(Format.bytes(memory.total))").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            RAMBar(memory: memory, terms: terms, height: 26)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), alignment: .topLeading)], alignment: .leading, spacing: 12) {
                ForEach(RAMCategory.all, id: \.id) { category in
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 3).fill(Palette.color(category)).frame(width: 10, height: 10).padding(.top, 3)
                        Stat(title: terms.title(category), value: Format.bytes(category.bytes(memory)))
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }
}

/// What a row says, ready to draw. A row is drawn again only when this changes.
struct ProgramRow: Identifiable, Equatable {
    let id: ProcessGroup.ID
    let path: String?
    let name: String
    let value: String
    let fraction: Double
    let detail: String
    /// Not the kernel or the file cache, which have nothing inside.
    let isProgram: Bool

    @MainActor init(_ group: ProcessGroup, _ metric: Metric, largest: UInt64) {
        id = group.id
        path = group.kind.path
        name = group.name
        value = metric.format(metric.value(group))
        // A bar tells no more than a few hundred steps.
        fraction = largest > 0 ? (Double(metric.value(group) ?? 0) / Double(largest) * 400).rounded() / 400 : 0
        isProgram = !group.processes.isEmpty
        detail = group.processes.isEmpty ? group.explanation ?? "не программы"
            : [Format.processes(group.processes.count), metric.isMemory ? nil : Format.bytes(group.physical), metric == .cpu ? nil : group.cpu.map { "CPU \(Format.percent(($0 * 100).rounded() / 100))" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

struct CopyProgramButtons: View {
    let machine: RemoteMachine
    let id: ProcessGroup.ID
    let name: String
    let path: String?

    var body: some View {
        if let path { CopyButton(title: "Скопировать путь") { path } }
        CopyButton(title: "Скопировать PID процессов", symbol: "number") {
            machine.snapshot?.groups.first { $0.id == id }.map { $0.processes.map { String($0.id) }.joined(separator: " ") }
        }
        CopyButton(title: "Скопировать список процессов", symbol: "list.bullet") { machine.snapshot?.groups.first { $0.id == id }?.listing }
        CopyButton(title: "Скопировать название", symbol: "textformat") { name }
    }
}

struct ProgramRowView: View, Equatable {
    let program: ProgramRow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(program.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(program.value).monospacedDigit().fontWeight(.medium)
            }
            ShareBar(fraction: program.fraction, color: Palette.anonymous)
            Text(program.detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

/// Drawn in one pass, without asking the layout for its width.
struct ShareBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        Part(fraction: 1).fill(color.opacity(0.16))
            .overlay { Part(fraction: min(1, max(0, fraction))).fill(color) }
            .frame(height: 4)
            .accessibilityHidden(true)
    }

    private struct Part: Shape {
        let fraction: Double
        func path(in rect: CGRect) -> Path {
            guard fraction > 0 else { return Path() }
            let part = CGRect(x: rect.minX, y: rect.minY, width: max(rect.height, rect.width * fraction), height: rect.height)
            return Path(roundedRect: part, cornerRadius: rect.height / 2)
        }
    }
}
#endif
