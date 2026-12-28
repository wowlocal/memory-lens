#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// All machines. On a phone, a list of cards. On an iPad, a short list beside the overview or the
/// chosen machine.
struct FleetView: View {
    @Environment(AppModel.self) private var model
    @Environment(Fleet.self) private var fleet
    @Environment(\.horizontalSizeClass) private var width
    @AppStorage(OverviewFocus.key) private var focus = OverviewFocus.all
    @State private var selection: Place?
    @State private var sheet: Sheet?
    @State private var sidebar = NavigationSplitViewVisibility.automatic

    /// What the list can open. Only an iPad has room for the overview beside it.
    enum Place: Hashable { case overview, machine(MachineID) }

    enum Sheet: Identifiable {
        case pair, settings
        var id: Self { self }
    }

    private var isCompact: Bool { width == .compact }
    private var chosen: RemoteMachine? {
        if case let .machine(id) = selection { fleet.machine(id) } else { nil }
    }
    private var showsLoad: Bool { focus.showsLoad && (isCompact || chosen == nil) }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $sidebar) {
            list
                .navigationTitle("Компьютеры")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Настройки", systemImage: "gearshape") { sheet = .settings }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Добавить компьютер", systemImage: "plus") { sheet = .pair }
                    }
                }
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
        } detail: {
            NavigationStack {
                if let machine = chosen {
                    // What was compared outside is what one wants to see inside.
                    MachineView(machine: machine, section: focus.section ?? .overview).id(machine.id)
                } else if !isCompact, !fleet.machines.isEmpty {
                    OverviewPage(focus: $focus) { selection = .machine($0) }
                } else {
                    ContentUnavailableView("Выберите компьютер", systemImage: "desktopcomputer")
                }
            }
        }
        // On a phone the open machine covers the list, so the others stop sending.
        .onChange(of: [chosen == nil, isCompact], initial: true) {
            fleet.showsOverview = chosen == nil || !isCompact
        }
        .onChange(of: showsLoad, initial: true) { fleet.overviewShowsLoad = showsLoad }
        .onChange(of: chosen?.id, initial: true) {
            fleet.opened = chosen.map { [$0.id: focus.section ?? .overview] } ?? [:]
        }
        // The window of an iPad can become as narrow as a phone and back.
        .onChange(of: isCompact, initial: true) {
            if isCompact, selection == .overview { selection = nil }
            if !isCompact, selection == nil { selection = .overview }
        }
        #if DEBUG
        // Opens a machine by name, for screenshots taken in a simulator.
        .task(id: fleet.machines.count) {
            if ProcessInfo.processInfo.environment["MEMORY_LENS_SIDEBAR"] == "hidden" { sidebar = .detailOnly }
            guard let name = ProcessInfo.processInfo.environment["MEMORY_LENS_SELECT"] else { return }
            selection = fleet.machines.first { $0.name == name }.map { .machine($0.id) }
        }
        #endif
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .pair: PairView()
            case .settings: SettingsView()
            }
        }
        .sheet(item: $model.pendingLink) { PairView(link: $0) }
    }

    @ViewBuilder private var list: some View {
        if fleet.machines.isEmpty {
            ContentUnavailableView {
                Label("Пока нет компьютеров", systemImage: "desktopcomputer.and.macbook")
            } description: {
                Text("Если Tyto уже работает на другом вашем iPhone или iPad, компьютеры появятся сами: нужны Tailscale и «Связка ключей iCloud».\n\nНа первом устройстве добавьте один компьютер по имени из Tailscale или Headscale, остальные подтянутся.")
            } actions: {
                Button("Добавить компьютер") { sheet = .pair }.buttonStyle(.borderedProminent)
            }
        } else {
            List(selection: $selection) {
                if isCompact { cards } else { names }
                if let error = fleet.storageError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listSectionSpacing(14)
            .refreshable { fleet.refresh() }
        }
    }

    @ViewBuilder private var cards: some View {
        Section {
            FocusPicker(focus: $focus).listRowBackground(Color.clear).listRowInsets(EdgeInsets()).selectionDisabled()
        } header: {
            Text("Подробно")
        }
        if fleet.machines.count > 1 {
            Section {
                FleetSummary(fleet: fleet, focus: focus)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .selectionDisabled()
            }
        }
        Section {
            ForEach(fleet.machines) { machine in
                MachineCard(machine: machine, focus: focus).tag(Place.machine(machine.id))
            }
        } header: {
            if fleet.machines.count > 1 { Text("По компьютерам") }
        }
    }

    /// Beside the overview or a machine, a name and one number are enough.
    @ViewBuilder private var names: some View {
        Section {
            Label("Все вместе", systemImage: "chart.bar.fill").tag(Place.overview)
        }
        Section {
            ForEach(fleet.machines) { machine in
                MachineTitle(machine: machine) {
                    Text(machine.reading(focus.section ?? .memory).value).font(.subheadline.weight(.semibold)).monospacedDigit()
                }
                .tag(Place.machine(machine.id))
            }
        } header: {
            Text(focus == .all ? "Память" : focus.title)
        }
    }
}

struct StateLabel: View {
    let machine: RemoteMachine

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: machine.isOnline ? "circle.fill" : "circle")
                .font(.system(size: 7))
                .foregroundStyle(machine.isOnline ? Palette.color(machine.memory?.pressure) : Color.secondary)
            Text(machine.stateText).font(.caption).foregroundStyle(Color(.secondaryLabel)).lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}
#endif
