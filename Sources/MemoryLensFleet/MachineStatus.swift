import LensWire
import MemoryLensCore

/// Mac, iPhone and iPad use the same live reading. The overview names
/// the most urgent issue without starting any additional subscriptions.
package struct MachineStatus: Equatable, Sendable {
    package let level: Pressure?
    package let title: String
    package let help: String

    package static func unavailable(_ title: String, _ detail: String? = nil) -> Self {
        Self(level: nil, title: title, help: detail ?? title)
    }

    @MainActor package static func reading(_ section: MachineSection, sample: SystemSample?, memory: SystemMemory?,
                                   terms: MemoryTerms, work: WorkReport? = nil) -> Self {
        func agents() -> Self {
            guard let work else { return .unavailable("Ждём отчёт агентов") }
            let active = work.sessions.count { $0.state == .running }
            let waiting = work.claims.count { $0.state == .waiting }
            let running = Format.plural(active, "агент", "агента", "агентов")
            let limited = work.isLimited ? " Видны только доступные сеансы." : ""
            if waiting > 0 {
                return Self(level: .elevated, title: "В очереди \(waiting)",
                            help: "Активных сеансов — \(active). Заявок на занятые ресурсы в очереди — \(waiting)." + limited)
            }
            if active == 0, !work.activeBuilds.isEmpty {
                return Self(level: .normal, title: Format.plural(work.activeBuilds.count, "сборка", "сборки", "сборок"),
                            help: "Сборки видны по процессам. На этом компьютере активных агентов не найдено." + limited)
            }
            return Self(level: active == 0 ? nil : .normal, title: active == 0 ? "Нет активных агентов" : running,
                        help: "Активных сеансов — \(active). Очереди за ресурсами нет." + limited)
        }
        guard let sample else { return .unavailable("Ждём замер") }

        func ram() -> Self {
            guard let pressure = memory?.pressure else { return .unavailable("Память без оценки") }
            let detail = terms.isLinux ? "Оценка по доступной памяти и времени ожидания задач за 10 секунд."
                                       : "Оценка нагрузки на оперативную память от macOS."
            return Self(level: pressure, title: pressure.status, help: detail)
        }
        func load(_ name: String, _ value: Double?) -> Self {
            guard let value else { return .unavailable("Нет данных \(name)") }
            let level: Pressure = value >= 0.95 ? .critical : value >= 0.80 ? .elevated : .normal
            let state = level == .critical ? "на пределе" : level == .elevated ? "загружен" : "в норме"
            return Self(level: level, title: "\(name) \(state)",
                        help: section == .overview ? "" : "Загрузка \(name) за последний интервал — \(ResourceReading.percent(value)). Высокая от 80%, предельная от 95%.")
        }
        func disk() -> Self {
            guard let volume = sample.rootVolume else { return .unavailable("Нет данных диска") }
            let remaining = Double(volume.available) / Double(volume.total)
            let level: Pressure = remaining <= 0.03 ? .critical : remaining <= 0.10 ? .elevated : .normal
            let title = level == .critical ? "Диск почти полон" : level == .elevated ? "Мало места на диске" : "Места хватает"
            return Self(level: level, title: title,
                        help: section == .overview ? "" : volume.primaryUsage + ". Пороги остатка на системном диске — 10% и 3%.")
        }
        switch section {
        case .memory: return ram()
        case .cpu: return load("CPU", sample.cpuUse)
        case .gpu: return sample.gpus.isEmpty ? .unavailable("GPU не найден") : load("GPU", sample.gpuUse)
        case .disk: return disk()
        case .agents: return agents()
        case .overview:
            var readings = [ram(), disk(), load("CPU", sample.cpuUse)]
            if !sample.gpus.isEmpty { readings.append(load("GPU", sample.gpuUse)) }
            let help = readings.map(\.title).joined(separator: " · ")
            if let issue = readings.first(where: { $0.level == .critical }) ?? readings.first(where: { $0.level == .elevated }) {
                return Self(level: issue.level, title: issue.title, help: help)
            }
            if readings.contains(where: { $0.level == nil }) { return .unavailable("Неполные данные", help) }
            return Self(level: .normal, title: "Всё в норме", help: help)
        }
    }
}

extension RemoteMachine {
    package func status(for focus: OverviewFocus) -> MachineStatus {
        guard hasLiveReading else { return .unavailable(stateText, problem) }
        return MachineStatus.reading(focus.section ?? .overview, sample: sample, memory: memory, terms: terms)
    }
}
