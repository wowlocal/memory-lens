#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// The overview on an iPad: a table when it fits, otherwise the cards of the phone.
struct OverviewPage: View {
    @Binding var focus: OverviewFocus
    let open: (MachineID) -> Void
    @Environment(Fleet.self) private var fleet
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var isStill

    /// Leaves room for a picture in the wide column, on an 11-inch iPad held upright too.
    private static let tableWidth: CGFloat = 820

    var body: some View {
        // Pick the layout from the first proposal. Starting at zero would build
        // every phone card first and immediately replace them with a tablet table.
        GeometryReader { area in
            page(width: area.size.width)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Сводка")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func page(width: CGFloat) -> some View {
        let isTable = width >= Self.tableWidth && !textSize.isAccessibilitySize
        let nameWidth = min(230, width * 0.24)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Text("Подробно:").font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
                    FocusPicker(focus: $focus).frame(maxWidth: 460)
                }
                if fleet.machines.count > 1 || isTable {
                    Group {
                        if isTable {
                            row(.all(fleet, fleet.totals), nameWidth: nameWidth) { TotalsTitle(fleet: fleet, isColumn: true) }
                        } else {
                            FleetSummary(fleet: fleet, focus: focus)
                        }
                    }
                    .padding(.horizontal, 16)
                    Text("По компьютерам").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.leading, 16).accessibilityAddTraits(.isHeader)
                }
                if isTable {
                    Card {
                        ForEach(fleet.machines) { machine in
                            if machine.id != fleet.machines.first?.id { Divider() }
                            button(machine) { tableRow(machine, nameWidth: nameWidth) }
                        }
                    }
                } else {
                    ForEach(fleet.machines) { machine in
                        button(machine) { Card { MachineCard(machine: machine, focus: focus) } }
                    }
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 20)
            .animation(isStill ? nil : .smooth(duration: 0.3), value: focus)
        }
        .holdReadingsWhileScrolling()
        .refreshable { await fleet.refreshAndWait() }
    }

    private func button(_ machine: RemoteMachine, @ViewBuilder label: () -> some View) -> some View {
        Button { open(machine.id) } label: { label().contentShape(.rect) }.buttonStyle(.plain).hoverEffect(.highlight)
    }

    @ViewBuilder private func tableRow(_ machine: RemoteMachine, nameWidth: CGFloat) -> some View {
        if machine.sample != nil && machine.state != .offline(.localNetworkDenied) {
            row(.machine(machine), nameWidth: nameWidth) { MachineTitle(machine: machine, focus: focus) {} }.opacity(machine.hasLiveReading ? 1 : 0.5)
        } else {
            HStack(spacing: 18) {
                MachineTitle(machine: machine, focus: focus) {}.frame(width: nameWidth)
                Text(machine.problem ?? "Ждём первый замер…").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                MachineDisclosure()
            }
            .padding(.vertical, 8)
        }
    }

    /// The same columns in the summary and in every machine.
    private func row(_ source: ResourceSource, nameWidth: CGFloat, @ViewBuilder title: () -> some View) -> some View {
        // The captions of the summary stand in one line.
        HStack(alignment: source.isTotal ? .top : .center, spacing: 18) {
            title().frame(width: nameWidth, alignment: .leading)
            ForEach(MachineSection.resources, id: \.self) { section in
                let form = focus.form(of: section)
                ResourceView(source: source, section: section, form: form, isColumn: true)
                    .frame(width: form == .brief ? 88 : nil)
            }
            MachineDisclosure().opacity(source.isTotal ? 0 : 1)
        }
        .padding(.vertical, 6)
    }
}
#endif
