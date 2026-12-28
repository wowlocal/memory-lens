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
    @State private var phonePath = NavigationPath()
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
        Group {
            if isCompact {
                // Computers, folders and program links must all be value
                // destinations. Pushing a folder over an item presentation
                // can leave a compact stack on the computer's first screen.
                NavigationStack(path: $phonePath) {
                    browser
                        .navigationDestination(for: Place.self) { place in detail(place) }
                }
                .onChange(of: selection, initial: true) {
                    if let selection, case .machine = selection {
                        phonePath = NavigationPath([selection])
                    } else if !phonePath.isEmpty {
                        phonePath = NavigationPath()
                    }
                }
                .onChange(of: phonePath.count) {
                    if phonePath.isEmpty { selection = nil }
                }
            } else {
                NavigationSplitView(columnVisibility: $sidebar) {
                    browser.navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
                } detail: {
                    NavigationStack { detail(selection) }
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

    private var browser: some View {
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
    }

    @ViewBuilder private func detail(_ place: Place?) -> some View {
        if case let .machine(id) = place, let machine = fleet.machine(id) {
            MachineView(machine: machine, section: focus.section ?? .overview).id(machine.id)
        } else if !isCompact, !fleet.machines.isEmpty {
            OverviewPage(focus: $focus) { selection = .machine($0) }
        } else {
            ContentUnavailableView("Выберите компьютер", systemImage: "desktopcomputer")
        }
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
        } else if isCompact {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    caption("Подробно")
                    FocusPicker(focus: $focus)
                    if fleet.machines.count > 1 {
                        FleetSummary(fleet: fleet, focus: focus).padding(.horizontal, 16)
                        caption("По компьютерам")
                    }
                    // Changing focus only resizes the cards near the viewport.
                    LazyVStack(spacing: 0) {
                        ForEach(fleet.machines) { machine in
                            Button { selection = .machine(machine.id) } label: {
                                MachineCard(machine: machine, focus: focus)
                                    .padding(.horizontal, 16).padding(.vertical, 8)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            if machine.id != fleet.machines.last?.id { Divider().padding(.leading, 16) }
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
                    storageProblem
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .holdReadingsWhileScrolling()
            .refreshable { await fleet.refreshAndWait() }
        } else {
            List(selection: $selection) {
                names
                storageProblem
            }
            .listSectionSpacing(14)
            .holdReadingsWhileScrolling()
            .refreshable { await fleet.refreshAndWait() }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 16).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var storageProblem: some View {
        if let error = fleet.storageError {
            Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// The compact iPad column and the wide overview describe the same
    /// resource. All has no single percentage that could describe it.
    @ViewBuilder private var names: some View {
        Section {
            Label("Все вместе", systemImage: "chart.bar.fill").tag(Place.overview)
        }
        Section {
            ForEach(fleet.machines) { machine in
                MachineTitle(machine: machine, focus: focus) {
                    if let section = focus.section, machine.hasLiveReading {
                        Text(machine.reading(section).value).font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                }
                .tag(Place.machine(machine.id))
            }
        } header: {
            Text(focus == .all ? "Компьютеры" : focus.title)
        }
    }
}

struct StateLabel: View {
    let machine: RemoteMachine
    let focus: OverviewFocus

    var body: some View {
        let status = machine.status(for: focus)
        HStack(spacing: 5) {
            Image(systemName: machine.hasLiveReading ? "circle.fill" : "circle")
                .font(.system(size: 7))
                .foregroundStyle(machine.hasLiveReading ? Palette.color(status.level) : Color.secondary)
                .accessibilityHidden(true)
            Text(status.title).font(.caption).foregroundStyle(Color(.secondaryLabel)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(status.help == status.title ? "" : status.help)
    }
}
#endif
