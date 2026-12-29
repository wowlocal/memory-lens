#if os(iOS)
import MemoryLensCore
import SwiftUI

/// Outside the scrolling area, so the explanation stays in reach when a row is tapped.
struct DiskScanHeader: View {
    let reading: DiskScanProgress
    let tappedFolder: String?
    let attempt: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shining = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    title.fixedSize()
                    Spacer(minLength: 0)
                    amount.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) { title; amount }
            }
            track
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "clock").foregroundStyle(.tint)
                    .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? 0 : attempt)
                    .accessibilityHidden(true)
                Text(DiskScanProgress.hint).fixedSize(horizontal: false, vertical: true)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.primary.opacity(tappedFolder == nil ? 0.78 : 1))
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .onAppear { shining = true }
    }

    private var title: some View {
        Text(tappedFolder.map { "«\($0)»" } ?? "Сканирование")
            .font(.headline).lineLimit(1).truncationMode(.middle)
    }

    private var amount: some View {
        Text(reading.amount).font(.subheadline).monospacedDigit().layoutPriority(1)
    }

    private var track: some View {
        GeometryReader { area in
            let width = max(5, area.size.width * (reading.fraction ?? 1))
            Capsule().fill(.primary.opacity(0.10))
                .overlay(alignment: .leading) {
                    LinearGradient(colors: reading.fraction == nil && reduceMotion
                                       ? [.clear, .indigo, .blue, .teal, .clear] : [.indigo, .blue, .teal],
                                   startPoint: .leading, endPoint: .trailing)
                        .opacity(reading.fraction == nil && !reduceMotion ? 0.20 : 1)
                        .overlay {
                            if !reduceMotion {
                                let color = reading.fraction == nil ? Color.cyan : .white.opacity(0.6)
                                LinearGradient(colors: [.clear, color, .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: width * 0.5)
                                    .offset(x: (shining ? 0.75 : -0.75) * width)
                                    .animation(.easeInOut(duration: 2.2).repeatForever(autoreverses: false), value: shining)
                            }
                        }
                        .frame(width: width)
                        .clipShape(Capsule())
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: reading.fraction)
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}
#endif
