/// Words for the same measurements on different systems.
///
/// An agent on Linux reports a process's swapped pages where macOS reports its compressed ones,
/// because Linux does not say which process a compressed page belongs to.
package struct MemoryTerms: Equatable, Sendable {
    package let isLinux: Bool
    package init(isLinux: Bool) { self.isLinux = isLinux }

    package static let mac = MemoryTerms(isLinux: false)

    /// The second number about a program's memory: what it has compressed in RAM, or on Linux
    /// what it has in swap.
    package var secondary: Metric { isLinux ? .compressed : .packed }
    package var compressedColumn: String { isLinux ? "В swap" : "Из них сжатые" }
    package var systemName: String { isLinux ? "Linux" : "macOS" }
    @MainActor package func filesNote(_ memory: PhysicalMemory) -> String {
        guard !isLinux, let cached = memory.cachedFiles, let purgeable = memory.purgeable else {
            return "Файлы в RAM включают кэш. В «Занято» они не входят."
        }
        let total = "Кэш macOS — \(Format.bytes(cached, precise: true))."
        guard purgeable > 0 else { return total + " Файлы в RAM не входят в «Занято»." }
        return total + " Это файлы в RAM и \(Format.bytes(purgeable, precise: true)) из занятой памяти."
    }

    @MainActor package func dataNote(_ memory: PhysicalMemory) -> String? {
        guard !isLinux else { return nil }
        var lines: [String] = []
        if let app = memory.appMemory {
            lines.append("Память приложений в «Мониторинге системы» — \(Format.bytes(app, precise: true)).")
        }
        if let reusable = memory.reusable {
            lines.append("Для повторного использования доступно \(Format.bytes(reusable, precise: true)). Эти страницы остаются в RAM, хотя macOS уже вычла их из памяти процессов.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    package func title(_ metric: Metric) -> String { metric == secondary ? compressedColumn : metric.title }

    package func help(_ metric: Metric) -> String {
        if isLinux, metric == .physical {
            return "Оценка по процессам не включает общую память и память ядра. Сумма может отличаться от общего расхода."
        }
        guard isLinux, metric == .compressed || metric == .footprint else { return metric.help }
        return metric == .compressed
            ? "Страницы процесса, вытесненные в swap."
            : "Собственная память процесса в RAM плюс его страницы в swap. Общая память и файловые страницы не входят."
    }

    package func title(_ category: RAMCategory) -> String {
        switch category.id {
        case "compressed" where isLinux: "Сжатый swap в RAM"
        case "wired" where isLinux: "Ядро"
        default: category.title
        }
    }

    package func explanation(_ category: RAMCategory) -> String {
        guard isLinux else { return category.explanation }
        return switch category.id {
        case "anonymous": "Память программ, у которой нет исходного файла, включая общую память и tmpfs."
        case "compressed": "Объём RAM, который занимают zswap и zram."
        case "wired": "Память ядра, которую нельзя освободить: структуры ядра, стеки, таблицы страниц и huge pages."
        case "files": "Файловый кэш, буферы и кэш ZFS. Почти весь освобождается, когда память нужна программам."
        case "other": "Остаток, который ядро не относит к показанным категориям. Часто это память драйверов."
        default: category.explanation
        }
    }
}
