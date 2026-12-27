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
    package var filesNote: String {
        "Файлы в RAM включают кэш. Часть этой памяти \(systemName) может освободить."
    }

    /// What the rows without processes are.
    package func about(_ kind: ProcessGroup.Kind, _ size: String) -> String {
        if case .files = kind {
            return "Файловый кэш — \(size)\n\nФайлы, которые \(systemName) держит в RAM, чтобы не читать их с диска снова. Большую часть этой памяти система сразу отдаст программам, когда она понадобится."
        }
        return "Ядро и система — \(size)\n\nЗанятая RAM, которая не принадлежит ни одному процессу: ядро, драйверы, буферы видеокарты и общая память. Это остаток: занятая RAM без программ и файлового кэша."
    }

    package func title(_ metric: Metric) -> String { metric == secondary ? compressedColumn : metric.title }

    package func help(_ metric: Metric) -> String {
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
