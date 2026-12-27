#if os(iOS)
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// Whose resources a view shows.
enum ResourceSource {
    case machine(RemoteMachine)
    case all(Fleet, FleetTotals)

    @MainActor func reading(_ section: MachineSection) -> ResourceReading {
        switch self {
        case let .machine(machine): machine.reading(section)
        case let .all(_, totals): totals.reading(section)
        }
    }

    @MainActor func bars(_ section: MachineSection) -> LoadBars {
        switch self {
        case let .machine(machine): machine.loadBars(section)
        case let .all(fleet, _): fleet.loadBars(section)
        }
    }

    @MainActor var terms: MemoryTerms { if case let .machine(machine) = self { machine.terms } else { .mac } }
    var isTotal: Bool { if case .all = self { true } else { false } }
}

/// One resource: a number with a thin meter, or with a picture when there is room.
struct ResourceView: View {
    let source: ResourceSource
    let section: MachineSection
    let form: OverviewFocus.Form
    /// In a table the caption stands in the first row only, and a wide picture beside the number.
    var isColumn = false

    private var isLoad: Bool { section == .cpu || section == .gpu }

    var body: some View {
        // Bars that are not on screen are not worth counting.
        let bars = isLoad && form != .brief ? source.bars(section) : nil
        let plain = source.reading(section)
        let reading = bars.map { plain.adding($0, namesPeriod: source.isTotal && form == .full) } ?? plain
        Group {
            if isColumn { column(reading, bars) } else { card(reading, bars) }
        }
        .monospacedDigit()
        .foregroundStyle(Color(.label))
        .accessibilityElement()
        .accessibilityLabel(section.title)
        .accessibilityValue(reading.spoken)
    }

    @ViewBuilder private func card(_ reading: ResourceReading, _ bars: LoadBars?) -> some View {
        switch form {
        case .brief:
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    caption
                    Spacer(minLength: 0)
                    Text(reading.value).font(.footnote.weight(.semibold))
                }
                .lineLimit(1).minimumScaleFactor(0.8)
                meter(reading)
            }
        case .full:
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    caption
                    Spacer(minLength: 4)
                    Text(reading.value).font(.subheadline.weight(.semibold))
                }
                if reading.fraction != nil { picture(reading, bars).frame(height: 24) }
                details(reading)
            }
        case .wide:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(reading.value).font(.title.weight(.semibold))
                    Text([reading.amount, reading.note].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(Color(.secondaryLabel))
                }
                if reading.fraction != nil {
                    picture(reading, bars).frame(height: isLoad ? 60 : 22)
                    legend(reading)
                }
            }
        }
    }

    private func column(_ reading: ResourceReading, _ bars: LoadBars?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if source.isTotal { caption }
            switch form {
            case .brief:
                VStack(alignment: .leading, spacing: 5) {
                    Text(reading.value).font(.headline)
                    meter(reading)
                    Text(reading.brief).font(.caption).foregroundStyle(Color(.secondaryLabel)).lineLimit(1).minimumScaleFactor(0.8)
                }
            case .full:
                VStack(alignment: .leading, spacing: 5) {
                    Text(reading.value).font(.headline)
                    if reading.fraction != nil { picture(reading, bars).frame(height: 26) }
                    details(reading)
                }
            case .wide:
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(reading.value).font(.title.weight(.semibold))
                        details(reading)
                    }
                    .frame(width: 126, alignment: .leading)
                    if reading.fraction != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            picture(reading, bars).frame(height: isLoad ? 62 : 24)
                            legend(reading)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var caption: some View {
        Text(section.title).font(.footnote).foregroundStyle(Color(.secondaryLabel)).lineLimit(1)
    }

    private var color: Color { section == .gpu ? Palette.files : Palette.anonymous }

    /// A disk that is almost full stands out.
    private func barColor(_ reading: ResourceReading) -> Color { section == .disk && (reading.fraction ?? 0) > 0.9 ? .orange : color }

    @ViewBuilder private func meter(_ reading: ResourceReading) -> some View {
        if let fraction = reading.fraction { ShareBar(fraction: fraction, color: barColor(reading)) }
    }

    @ViewBuilder private func details(_ reading: ResourceReading) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach([reading.amount, reading.note].filter { !$0.isEmpty }, id: \.self) { Text($0) }
        }
        .font(.caption).foregroundStyle(Color(.secondaryLabel)).lineLimit(1).minimumScaleFactor(0.8)
    }

    @ViewBuilder private func picture(_ reading: ResourceReading, _ bars: LoadBars?) -> some View {
        if let bars {
            Histogram(bars: bars, color: color)
        } else if let memory = reading.memory {
            RAMBar(memory: memory, terms: source.terms, height: form == .wide ? 22 : 16)
        } else {
            GeometryReader { area in
                let shape = RoundedRectangle(cornerRadius: 6)
                shape.fill(barColor(reading).opacity(0.16))
                    .overlay(alignment: .leading) { barColor(reading).frame(width: area.size.width * (reading.fraction ?? 0)) }
                    .clipShape(shape)
            }
            .frame(height: form == .wide ? 22 : 16)
        }
    }

    /// Dots in the colors of the RAM bar: the summary names them, a machine says how much. Under
    /// the bars of the load, when they begin and end.
    @ViewBuilder private func legend(_ reading: ResourceReading) -> some View {
        Group {
            if isLoad, source.isTotal {
                HStack {
                    Text("10 минут назад")
                    Spacer()
                    Text("сейчас")
                }
            } else if let memory = reading.memory {
                kinds(memory).lineLimit(3).lineSpacing(2)
            }
        }
        .font(.caption).foregroundStyle(Color(.secondaryLabel))
    }

    private func kinds(_ memory: PhysicalMemory) -> Text {
        let shown = RAMCategory.all.filter { $0.id != "free" && $0.bytes(memory) > memory.total / 1000 }
        return shown.reduce(Text("")) { text, category in
            let label = source.isTotal ? category.shortTitle : Format.bytes(category.bytes(memory)).replacingOccurrences(of: " ", with: "\u{A0}")
            // Nothing breaks inside an item, only between them.
            return Text("\(text)\(Text("●\u{A0}").foregroundStyle(Palette.color(category)))\(label)   ")
        }
    }
}

/// The load of the last ten minutes, a bar for every few seconds, from 0 to 100 %. Where there is
/// nothing at all, nobody measured.
struct Histogram: View {
    let bars: LoadBars
    let color: Color

    var body: some View {
        Canvas { context, size in
            let bars = bars.fitted(to: size.width)
            let pitch = size.width / CGFloat(bars.count), width = max(1, pitch - max(1, (pitch * 0.25).rounded()))
            var tracks = Path(), fills = Path()
            for (index, value) in bars.enumerated() {
                guard let value else { continue }
                let height = max(1.5, size.height * min(1, value)), x = CGFloat(index) * pitch
                let corner = CGSize(width: min(2, width / 2), height: min(2, width / 2, height / 2))
                tracks.addRoundedRect(in: CGRect(x: x, y: 0, width: width, height: size.height), cornerSize: corner)
                fills.addRoundedRect(in: CGRect(x: x, y: size.height - height, width: width, height: height), cornerSize: corner)
            }
            context.fill(tracks, with: .color(color.opacity(0.14)))
            context.fill(fills, with: .color(color))
        }
    }
}
#endif
