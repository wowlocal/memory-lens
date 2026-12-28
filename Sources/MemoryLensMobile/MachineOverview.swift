#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// The first screen of a machine: every resource at a glance and who takes the most. A card
/// leads to the section about it, a program to itself.
struct MachineOverview: View {
    let machine: RemoteMachine
    @Binding var section: MachineSection
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        GeometryReader { area in
            page(isWide: area.size.width >= 700 && !textSize.isAccessibilitySize)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func page(isWide: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SectionPicker(section: $section)
                if let problem = machine.problem {
                    Card { Label(problem, systemImage: "wifi.exclamationmark").font(.callout) }
                }
                if machine.sample != nil {
                    // The last reading of a machine that went away stays, visibly out of date.
                    cards(isWide: isWide).opacity(machine.hasLiveReading ? 1 : 0.5)
                } else if machine.problem == nil {
                    Card { HStack(spacing: 10) { ProgressView(); Text("Ждём первый замер…").foregroundStyle(.secondary) } }
                }
            }
            .padding(.horizontal, isWide ? 20 : 16).padding(.bottom, 20)
        }
        .holdReadingsWhileScrolling()
    }

    @ViewBuilder private func cards(isWide: Bool) -> some View {
        if isWide {
            // Neighbors are equally tall.
            Grid(horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow { card(.memory, count: 6); card(.cpu, count: 6) }
                GridRow { card(.gpu); card(.disk) }
            }
        } else {
            card(.memory, count: 3)
            card(.cpu, count: 3)
            card(.gpu)
            card(.disk)
        }
    }

    private func card(_ section: MachineSection, count: Int = 0) -> some View {
        Card(fillsHeight: true) {
            Button { self.section = section } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 7) {
                        Image(systemName: section.symbol).foregroundStyle(.secondary)
                        Text(section.title)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .font(.headline)
                    if textSize <= .large, let focus = OverviewFocus(section) {
                        ResourcePanel(source: .machine(machine), focus: focus, single: true)
                    } else {
                        ResourceView(source: .machine(machine), section: section, form: .wide, standsAlone: true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain).hoverEffect(.highlight)
            if count > 0 { Leaders(machine: machine, metric: section.metric ?? .physical, count: count) }
        }
    }
}

/// The programs that take the most of one resource.
private struct Leaders: View {
    let machine: RemoteMachine
    let metric: Metric
    let count: Int

    var body: some View {
        if let snapshot = machine.snapshot {
            let leaders = MemoryQuery.leaders(in: snapshot, metric: metric, count: count)
            let largest = leaders.first.flatMap(metric.value) ?? 0
            Divider()
            ForEach(leaders) { group in
                NavigationLink(value: group.id) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(group.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(metric.format(metric.value(group))).monospacedDigit().fontWeight(.medium)
                        }
                        .font(.subheadline)
                        ShareBar(fraction: largest > 0 ? Double(metric.value(group) ?? 0) / Double(largest) : 0, color: Palette.anonymous)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).hoverEffect(.highlight)
                .accessibilityElement(children: .combine)
            }
            if leaders.isEmpty { Text("Сейчас никто не нагружает процессор").font(.subheadline).foregroundStyle(.secondary) }
        }
    }
}
#endif
