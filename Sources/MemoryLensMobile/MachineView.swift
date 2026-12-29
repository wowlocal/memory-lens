#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// One machine: everything at a glance first, then each resource with its programs.
struct MachineView: View {
    let machine: RemoteMachine
    @Environment(Fleet.self) private var fleet
    @Environment(\.horizontalSizeClass) private var width
    @State private var section: MachineSection
    @State private var search = ""
    @State private var selectedProgram: ProcessGroup.ID?
    @State private var showsControl = false

    /// `section` is the one to begin with.
    init(machine: RemoteMachine, section: MachineSection = .overview) {
        self.machine = machine
        _section = State(initialValue: section)
    }

    var body: some View {
        // Keep one control above the scroll containers. UIKit's table
        // header, a SwiftUI List and a ScrollView have different insets.
        VStack(spacing: 0) {
            SectionPicker(section: $section)
                .padding(.horizontal, width == .compact ? 16 : 20)
                .padding(.top, 6)
                .padding(.bottom, 12)
            Group {
                if section == .overview, search.isEmpty {
                    MachineOverview(machine: machine, section: $section)
                } else if section.listsPrograms || section == .overview {
                    ProgramList(machine: machine, section: $section, query: search, selection: $selectedProgram)
                } else {
                    list
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(Color(.systemGroupedBackground))
        .onChange(of: section) { fleet.opened[machine.id] = section }
        .navigationDestination(for: DiskPath.self) { FolderView(machine: machine, path: $0.path, expected: $0.expected).id($0) }
        #if DEBUG
        .task {
            if let raw = ProcessInfo.processInfo.environment["MEMORY_LENS_SECTION"], let number = Int(raw) {
                section = MachineSection(rawValue: number) ?? .overview
            }
        }
        #endif
        .navigationTitle(machine.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationSubtitle(subtitle)
        .toolbar {
            if machine.control != nil {
                Button("Права управления", systemImage: "lock.shield") { showsControl = true }
            }
        }
        .sheet(isPresented: $showsControl) { PermissionSheet(machine: machine) }
        .searchable(text: $search, prompt: "Приложение, процесс или PID")
        .refreshable { await fleet.refreshAndWait(machine) }
        .navigationDestination(item: $selectedProgram) { GroupView(machine: machine, groupID: $0) }
        .navigationDestination(for: ProcessGroup.ID.self) { GroupView(machine: machine, groupID: $0) }
    }

    private var list: some View {
        List {
            if let problem = machine.problem {
                Section { Label(problem, systemImage: "wifi.exclamationmark").font(.callout) }
            }
            if section == .agents {
                AgentsSection(machine: machine)
            } else if machine.memory != nil {
                DiskSection(machine: machine)
            } else if machine.problem == nil {
                Section { HStack { ProgressView(); Text("Ждём первый замер…").foregroundStyle(.secondary) } }
            }
        }
        .listSectionSpacing(14)
        .contentMargins(.top, 0, for: .scrollContent)
        .holdReadingsWhileScrolling()
    }

    private var subtitle: String {
        guard let info = machine.info else { return machine.stateText }
        return [info.systemVersion, info.processor].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct SectionPicker: View {
    @Binding var section: MachineSection

    var body: some View {
        Picker("Раздел", selection: $section) { ForEach(MachineSection.allCases, id: \.self) { Text($0.title) } }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)
    }
}

struct MemoryCard: View, Equatable {
    let memory: PhysicalMemory
    let terms: MemoryTerms

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Физическая RAM").font(.subheadline).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Format.bytes(memory.used, precise: true)).font(.title.weight(.semibold)).monospacedDigit()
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
            Text(terms.filesNote(memory)).font(.footnote).foregroundStyle(.secondary)
            if let note = terms.dataNote(memory) {
                DisclosureGroup("Память приложений") {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }.font(.subheadline)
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
    /// CPU accounting rows have no processes to open.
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
