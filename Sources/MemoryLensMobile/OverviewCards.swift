#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// Chooses what the overview shows wide.
struct FocusPicker: View {
    @Binding var focus: OverviewFocus

    var body: some View {
        Picker("Что показать подробно", selection: $focus) {
            ForEach(OverviewFocus.allCases, id: \.self) { Text($0.title) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// The name of a machine, its state and something at the end of the line.
struct MachineTitle<Trailing: View>: View {
    let machine: RemoteMachine
    let focus: OverviewFocus
    @ViewBuilder var trailing: Trailing
    @ScaledMetric(relativeTo: .title3) private var iconWidth = 32

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: machine.symbol).font(.title3).frame(width: iconWidth).foregroundStyle(Color(.label)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(machine.name).font(.headline).lineLimit(1).foregroundStyle(Color(.label))
                StateLabel(machine: machine, focus: focus)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

struct MachineCard: View {
    let machine: RemoteMachine
    let focus: OverviewFocus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MachineTitle(machine: machine, focus: focus) { MachineDisclosure() }
            if machine.sample != nil && machine.state != .offline(.localNetworkDenied) {
                // The last reading of a machine that went away stays, visibly out of date.
                ResourceCards(source: .machine(machine), focus: focus).opacity(machine.hasLiveReading ? 1 : 0.5)
            } else {
                Text(machine.problem ?? "Ждём первый замер…").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}

/// Only rows that open a computer carry a disclosure indicator.
struct MachineDisclosure: View {
    var body: some View {
        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary).accessibilityHidden(true)
    }
}

/// The summary sits directly on the page, above the list of computers.
struct FleetSummary: View {
    let fleet: Fleet
    let focus: OverviewFocus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TotalsTitle(fleet: fleet)
            ResourceCards(source: .all(fleet, fleet.totals), focus: focus)
        }
        .padding(.vertical, 6)
    }
}

struct TotalsTitle: View {
    let fleet: Fleet
    var isColumn = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let count = fleet.machines.count, online = fleet.machines.count(where: \.isOnline)
        let stacked = isColumn || typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                             : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            HStack(spacing: 7) {
                Image(systemName: "chart.bar.fill").foregroundStyle(.tint).accessibilityHidden(true)
                Text("Все вместе")
            }
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            if !stacked { Spacer(minLength: 0) }
            Text("\(online) из \(count) на связи").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Resources under each other: the chosen one large and the rest in one line, or four alike.
private struct ResourceCards: View {
    let source: ResourceSource
    let focus: OverviewFocus
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var isStill

    var body: some View {
        let isLarge = textSize.isAccessibilitySize
        if textSize <= .large {
            ResourcePanel(source: source, focus: focus)
        } else {
            flexibleCards(isLarge: isLarge)
        }
    }

    private func flexibleCards(isLarge: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let section = focus.section {
                ResourceView(source: source, section: section, form: .wide).id(section).transition(.opacity)
                let rest = isLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                rest {
                    ForEach(MachineSection.resources.filter { $0 != section }, id: \.self) { ResourceView(source: source, section: $0, form: .brief) }
                }
            } else {
                let columns = [GridItem](repeating: GridItem(.flexible(), spacing: 18, alignment: .top), count: isLarge ? 1 : 2)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                    ForEach(MachineSection.resources, id: \.self) { ResourceView(source: source, section: $0, form: .full) }
                }
            }
        }
        .animation(isStill ? nil : .smooth(duration: 0.3), value: focus)
    }
}
#endif
