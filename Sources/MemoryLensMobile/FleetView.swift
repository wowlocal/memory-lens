#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// All machines: the totals, then a card for each.
struct FleetView: View {
    @Environment(AppModel.self) private var model
    @Environment(Fleet.self) private var fleet
    @Environment(\.horizontalSizeClass) private var width
    @State private var selection: MachineID?
    @State private var sheet: Sheet?

    enum Sheet: Identifiable {
        case pair, settings
        var id: Self { self }
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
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
                .navigationSplitViewColumnWidth(min: 320, ideal: 370, max: 440)
        } detail: {
            NavigationStack {
                if let selection, let machine = fleet.machine(selection) {
                    MachineView(machine: machine).id(selection)
                } else {
                    ContentUnavailableView("Выберите компьютер", systemImage: "desktopcomputer")
                }
            }
        }
        // On a phone the open machine covers the list, so the others stop sending.
        .onChange(of: [selection == nil, width == .compact], initial: true) {
            fleet.showsOverview = selection == nil || width != .compact
        }
        .onChange(of: selection, initial: true) {
            fleet.opened = selection.map { [$0: .memory] } ?? [:]
        }
        #if DEBUG
        // Opens a machine by name, for screenshots taken in a simulator.
        .task(id: fleet.machines.count) {
            guard let name = ProcessInfo.processInfo.environment["MEMORY_LENS_SELECT"] else { return }
            selection = fleet.machines.first { $0.name == name }?.id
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
                Text("Если Memory Lens уже работает на другом вашем iPhone или iPad, компьютеры появятся сами: нужны Tailscale и «Связка ключей iCloud».\n\nНа первом устройстве добавьте один компьютер по имени из Tailscale или Headscale, остальные подтянутся.")
            } actions: {
                Button("Добавить компьютер") { sheet = .pair }.buttonStyle(.borderedProminent)
            }
        } else {
            List(selection: $selection) {
                if fleet.machines.count > 1 {
                    TotalsView(totals: fleet.totals, online: fleet.machines.filter(\.isOnline).count, count: fleet.machines.count)
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                }
                ForEach(fleet.machines) { machine in
                    MachineRow(machine: machine).tag(machine.id)
                }
                if let error = fleet.storageError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .refreshable { fleet.refresh() }
        }
    }
}

struct TotalsView: View {
    let totals: FleetTotals
    let online: Int
    let count: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(online == count ? "Память всех компьютеров" : "Память \(online) из \(count) компьютеров")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(online == 0 ? "—" : Format.bytes(totals.memory.used)).font(.largeTitle.weight(.semibold)).monospacedDigit()
                Text(online == 0 ? "Ни один компьютер не отвечает" : "занято из \(Format.bytes(totals.memory.total)), без файлового кэша").font(.footnote).foregroundStyle(.secondary)
            }
            ProgressView(value: totals.memory.fraction ?? 0).tint(Palette.meter)
            HStack(spacing: 22) {
                Stat(title: "Swap", value: totals.swap.machines == 0 ? "—" : Format.bytes(totals.swap.used))
                Stat(title: "CPU", value: totals.cpu.fraction.percent)
                Stat(title: "GPU", value: totals.gpu.fraction.percent)
                Stat(title: "Диски", value: totals.disk.fraction.percent)
            }
        }
        .padding(.vertical, 6)
    }
}

struct MachineRow: View {
    let machine: RemoteMachine

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: machine.symbol).font(.title3).frame(width: 28).foregroundStyle(Color(.label))
                VStack(alignment: .leading, spacing: 1) {
                    Text(machine.name).font(.headline).lineLimit(1).foregroundStyle(Color(.label))
                    StateLabel(machine: machine)
                }
                Spacer(minLength: 8)
                Text(machine.memoryUse.percent).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(Color(.label))
            }
            if let memory = machine.memory {
                RAMBar(memory: memory.physical, terms: machine.terms)
                Text(summary(memory)).font(.caption).foregroundStyle(Color(.secondaryLabel)).monospacedDigit()
            }
        }
        .padding(.vertical, 6)
        // The last reading of a machine that went away stays, visibly out of date.
        .opacity(machine.isOnline || machine.memory == nil ? 1 : 0.5)
    }

    private func summary(_ memory: SystemMemory) -> String {
        var parts = ["\(Format.bytes(memory.physical.used)) из \(Format.bytes(memory.physical.total))"]
        if machine.cpuUse != nil { parts.append("CPU \(machine.cpuUse.percent)") }
        if machine.gpuUse != nil { parts.append("GPU \(machine.gpuUse.percent)") }
        if let swap = memory.swapUsed, swap > 0 { parts.append("swap \(Format.bytes(swap))") }
        return parts.joined(separator: " · ")
    }
}

struct StateLabel: View {
    let machine: RemoteMachine

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: machine.isOnline ? "circle.fill" : "circle")
                .font(.system(size: 7))
                .foregroundStyle(machine.isOnline ? Palette.color(machine.memory?.pressure) : Color.secondary)
            Text(machine.stateText).font(.caption).foregroundStyle(Color(.secondaryLabel))
        }
    }
}
#endif
