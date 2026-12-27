#if os(iOS)
import MemoryLensCore
import SwiftUI

/// The hues of the Mac app, so a category is recognizable on every screen. The steps are chosen
/// for each appearance so that neighbors differ for color-blind readers too.
enum Palette {
    static let anonymous = adaptive(light: 0x1A5FD0, dark: 0x2468D8)
    static let compressed = adaptive(light: 0xC472E8, dark: 0xC274EA)
    static let wired = adaptive(light: 0xDB7C00, dark: 0xD98200)
    static let files = adaptive(light: 0x189AB0, dark: 0x22A3BA)
    /// Meters and single-series charts.
    static let meter = anonymous

    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }

    static func color(_ category: RAMCategory) -> Color {
        switch category.id {
        case "anonymous": anonymous
        case "compressed": compressed
        case "wired": wired
        case "files": files
        case "other": .gray
        default: Color(.quaternaryLabel)
        }
    }

    static func color(_ pressure: Pressure?) -> Color {
        switch pressure {
        case .normal: .green
        case .elevated: .orange
        case .critical: .red
        case nil: Color(.tertiaryLabel)
        }
    }
}

/// Where RAM goes, as one bar. Free memory is the empty track.
struct RAMBar: View {
    let memory: PhysicalMemory
    var terms = MemoryTerms.mac
    var height: CGFloat = 14

    private static let taken = RAMCategory.all.filter { $0.id != "free" }

    var body: some View {
        GeometryReader { area in
            HStack(spacing: 0) {
                ForEach(Self.taken, id: \.id) { category in
                    let width = area.size.width * CGFloat(category.bytes(memory)) / CGFloat(max(1, memory.total))
                    Palette.color(category)
                        .frame(width: max(0, width - 2))
                        .padding(.trailing, min(2, width))
                }
            }
        }
        .frame(height: height)
        .background(Color(.quaternarySystemFill))
        .clipShape(.rect(cornerRadius: height / 3))
        .accessibilityElement()
        .accessibilityLabel("Состав RAM")
        .accessibilityValue(Self.taken.map { "\(terms.title($0)) \(Format.bytes($0.bytes(memory)))" }.joined(separator: ", "))
    }
}

struct Card<Content: View>: View {
    /// As tall as its neighbor.
    var fillsHeight = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
    }
}

/// For a terminal on that computer, or for an agent there. A tap of the phone says whether there
/// was anything to copy: some texts are asked from the computer first.
struct CopyButton: View {
    let title: String
    var symbol = "doc.on.doc"
    let text: @MainActor () async -> String?

    var body: some View {
        Button(title, systemImage: symbol) {
            Task {
                let text = await text()
                if let text { UIPasteboard.general.string = text }
                UINotificationFeedbackGenerator().notificationOccurred(text == nil ? .error : .success)
            }
        }
    }
}

/// A caption over a number.
struct Stat: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

extension Optional where Wrapped == Double {
    @MainActor var percent: String { map { Format.percent(($0 * 100).rounded() / 100) } ?? "—" }
}
#endif
