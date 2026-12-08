import SwiftUI

@main
struct MemoryLensApp: App {
    var body: some Scene {
        Window("Memory Lens", id: "memory-lens") {
            Dashboard()
                .frame(minWidth: 920, minHeight: 710)
        }
        .defaultSize(width: 1080, height: 800)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

private struct Dashboard: View {
    @State private var model = MemoryModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            if let system = model.system {
                HStack(alignment: .top, spacing: 12) {
                    RAMCard(memory: system.physical)
                    SwapCard(used: system.swapUsed, history: model.swapHistory)
                        .frame(width: 266)
                }
                if model.systemUnavailable {
                    Label("Счётчики RAM временно недоступны. Показан предыдущий замер.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(model.systemUnavailable
                     ? "Счётчики RAM временно недоступны."
                     : "Читаем счётчики RAM…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .dashboardCard()
            }

            AttributionPanel(
                snapshot: model.processes,
                refreshing: model.refreshingProcesses,
                error: model.processError
            )
            .frame(maxHeight: .infinity)
        }
        .padding(22)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await model.monitorSystem() }
        .task { await model.monitorProcesses() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: "memorychip")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Palette.compress)
                .frame(width: 48, height: 48)
                .background(Palette.compress.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("Память Mac")
                    .font(.system(size: 27, weight: .semibold))
                Text("Состояние RAM и вклад приложений")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            PressureBadge(pressure: model.system?.pressure)
            Button {
                model.refreshSystem()
                Task { await model.refreshProcesses() }
            } label: {
                Label("Обновить", systemImage: "arrow.clockwise")
            }
            .disabled(model.refreshingProcesses)
            .help("Обновить системные счётчики и список процессов")
            .keyboardShortcut("r", modifiers: .command)
        }
    }
}

private struct PressureBadge: View {
    let pressure: Pressure?

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("Нагрузка: \(pressure?.title ?? "нет данных")")
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(color.opacity(0.14), in: Capsule())
    }

    private var color: Color {
        switch pressure {
        case .normal: .green
        case .elevated: .orange
        case .critical: .red
        case nil: .secondary
        }
    }
}

enum Palette {
    static let compress = Color(red: 0.53, green: 0.39, blue: 0.93)
    static let resident = Color(red: 0.22, green: 0.50, blue: 0.85)
    static let files = Color(red: 0.18, green: 0.63, blue: 0.59)
    static let wired = Color(red: 0.83, green: 0.53, blue: 0.25)
    static let other = Color(red: 0.41, green: 0.47, blue: 0.57)
    static let free = Color.secondary.opacity(0.24)
}

extension View {
    func dashboardCard() -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.09))
                    .allowsHitTesting(false)
            }
    }
}

func memorySize(_ bytes: UInt64?) -> String {
    guard let bytes else { return "—" }
    let units: [(UInt64, String)] = [
        (1_073_741_824, "ГиБ"), (1_048_576, "МиБ"), (1_024, "КиБ")
    ]
    if let (scale, unit) = units.first(where: { bytes >= $0.0 }) {
        let value = (Double(bytes) / Double(scale)).formatted(
            .number.precision(.fractionLength(1)).locale(Locale(identifier: "ru_RU"))
        )
        return "\(value) \(unit)"
    }
    return "\(bytes) Б"
}
