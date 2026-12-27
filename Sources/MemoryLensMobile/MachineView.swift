#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// One machine: where its RAM goes, its other resources and the largest programs.
struct MachineView: View {
    let machine: RemoteMachine
    @Environment(Fleet.self) private var fleet
    @State private var metric = Metric.footprint
    @State private var search = ""
    /// Sorting hundreds of programs belongs to a new list, not to every redraw.
    @State private var ranked: [ProcessGroup] = []

    var body: some View {
        List {
            if let problem = machine.problem {
                Section { Label(problem, systemImage: "wifi.exclamationmark").font(.callout) }
            }
            if let memory = machine.memory {
                Section { MemoryCard(memory: memory.physical, terms: machine.terms) }
                Section { ResourceCard(machine: machine) }
            } else if machine.problem == nil {
                Section { HStack { ProgressView(); Text("Ждём первый замер…").foregroundStyle(.secondary) } }
            }
            groups
        }
        .listSectionSpacing(14)
        .navigationTitle(machine.name)
        .navigationSubtitle(subtitle)
        .onChange(of: RankingKey(date: machine.snapshot?.date, metric: metric, search: search), initial: true) {
            ranked = machine.snapshot.map { MemoryQuery.groups(in: $0, metric: metric, search: search) } ?? []
        }
        .searchable(text: $search, prompt: "Приложение, процесс или PID")
        .refreshable { fleet.refresh() }
        .navigationDestination(for: ProcessGroup.ID.self) { GroupView(machine: machine, groupID: $0) }
    }

    private var subtitle: String {
        guard let info = machine.info else { return machine.stateText }
        return [info.systemVersion, info.processor].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private var groups: some View {
        if let snapshot = machine.snapshot {
            let largest = ranked.first.flatMap(metric.value) ?? 0
            Section {
                Picker("Показатель", selection: $metric) {
                    Text("След в памяти").tag(Metric.footprint)
                    Text(machine.terms.compressedColumn).tag(Metric.compressed)
                }
                .pickerStyle(.segmented)
                .listRowSeparator(.hidden)
                ForEach(ranked.prefix(search.isEmpty ? 100 : 300)) { group in
                    NavigationLink(value: group.id) { GroupRow(group: group, metric: metric, largest: largest) }
                }
                if ranked.isEmpty { Text("Ничего не найдено").foregroundStyle(.secondary) }
            } header: {
                Text("Программы")
            } footer: {
                Text("\(Format.processes(snapshot.processCount)). \(machine.terms.help(metric))")
            }
        }
    }
}

private struct RankingKey: Equatable {
    let date: Date?
    let metric: Metric
    let search: String
}

struct MemoryCard: View {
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

struct GroupRow: View {
    let group: ProcessGroup
    let metric: Metric
    let largest: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(Format.bytes(metric.value(group))).monospacedDigit().fontWeight(.medium)
            }
            ShareBar(fraction: largest > 0 ? Double(metric.value(group) ?? 0) / Double(largest) : 0,
                     color: metric == .compressed ? Palette.compressed : Palette.anonymous)
            Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        [Format.processes(group.processes.count), group.cpu.map { "CPU \(Format.percent(($0 * 100).rounded() / 100))" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

struct ShareBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { area in
            Capsule().fill(color.opacity(0.16))
            Capsule().fill(color).frame(width: area.size.width * min(1, max(0, fraction)))
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}
#endif
