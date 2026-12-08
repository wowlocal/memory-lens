import Charts
import SwiftUI

struct RAMCard: View {
    let memory: PhysicalMemory

    private struct Segment: Identifiable {
        let id: String
        let bytes: UInt64
        let color: Color
        let explanation: String
    }

    private var segments: [Segment] {
        [
            Segment(id: "Несжатые данные", bytes: memory.anonymous, color: Palette.resident,
                    explanation: "Несжатые страницы приложений и системы, у которых нет исходного файла."),
            Segment(id: "Сжатые данные в RAM", bytes: memory.compressed, color: Palette.compress,
                    explanation: "Объём RAM, который физически занимает системный компрессор."),
            Segment(id: "Закреплённая", bytes: memory.wired, color: Palette.wired,
                    explanation: "Память, которая должна оставаться в RAM. Включает часть памяти ядра и драйверов."),
            Segment(id: "Файлы в RAM", bytes: memory.files, color: Palette.files,
                    explanation: "Файловые страницы, включая кэш и файлы, отображённые в память. Часть может быть освобождена."),
            Segment(id: "Прочая", bytes: memory.other, color: Palette.other,
                    explanation: "Остаток физической RAM, не распределённый системными счётчиками по показанным категориям."),
            Segment(id: "Свободная", bytes: memory.free, color: Palette.free,
                    explanation: "Физические страницы, которые сейчас не заняты. Освобождаемые файловые страницы учтены отдельно.")
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Физическая RAM").font(.headline)
                Spacer()
                Text("\(memorySize(memory.total - memory.free)) занято из \(memorySize(memory.total))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(segments) { segment in
                        Rectangle()
                            .fill(segment.color)
                            .frame(width: geometry.size.width * Double(segment.bytes) / Double(memory.total))
                            .help("\(segment.id) · \(memorySize(segment.bytes))")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .frame(height: 27)
            .accessibilityHidden(true)

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3),
                alignment: .leading, spacing: 10
            ) {
                ForEach(segments) { segment in
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(segment.color)
                            .frame(width: 8, height: 8)
                            .padding(.top, 4)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(segment.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(memorySize(segment.bytes))
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        }
                    }
                    .help(segment.explanation)
                    .accessibilityElement(children: .combine)
                }
            }

            Text("Файлы в RAM включают кэш. Часть этой памяти macOS может освободить.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard()
    }
}

struct SwapCard: View {
    let used: UInt64?
    let history: [MemoryModel.SwapPoint]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Swap на SSD").font(.headline)
            Text(memorySize(used))
                .font(.system(size: 24, weight: .semibold).monospacedDigit())
                .contentTransition(.numericText())

            if let latest = history.last {
                Chart {
                    ForEach(history) { point in
                        LineMark(x: .value("Время", point.id), y: .value("Чтение", point.rates.read),
                                 series: .value("Ряд", "Чтение"))
                            .foregroundStyle(Palette.files)
                        LineMark(x: .value("Время", point.id), y: .value("Запись", point.rates.written),
                                 series: .value("Ряд", "Запись"))
                            .foregroundStyle(Palette.compress)
                    }
                }
                .chartXScale(domain: (latest.id - 120)...latest.id)
                .chartYScale(domain: 0...max(1, history.map { max($0.rates.read, $0.rates.written) }.max() ?? 1))
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 30)
                .accessibilityHidden(true)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        rate("Чтение", latest.rates.read, Palette.files)
                        rate("Запись", latest.rates.written, Palette.compress)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        rate("Чтение", latest.rates.read, Palette.files)
                        rate("Запись", latest.rates.written, Palette.compress)
                    }
                }
            } else {
                Text("Измеряем чтение и запись…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: 52, alignment: .center)
            }

            Text("График за 2 мин · страниц/с")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 192, alignment: .topLeading)
        .dashboardCard()
    }

    private func rate(_ label: String, _ amount: Double, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(label)
                .foregroundStyle(.secondary)
            Text(amount, format: .number.precision(.fractionLength(0...1)))
                .fontWeight(.medium)
                .monospacedDigit()
        }
        .font(.caption2)
        .accessibilityElement(children: .combine)
    }
}
