/// Words for the same measurements on different systems.
///
/// An agent on Linux reports a process's swapped pages where macOS reports its compressed ones,
/// because Linux does not say which process a compressed page belongs to.
package struct MemoryTerms: Equatable, Sendable {
    package let isLinux: Bool
    package init(isLinux: Bool) { self.isLinux = isLinux }

    package static let mac = MemoryTerms(isLinux: false)

    package var compressedColumn: String { isLinux ? "В swap" : "Сжатые страницы" }
    package var compressedNote: String { isLinux ? "" : " (исходный размер)" }
    package var beforeCompression: String { isLinux ? "В swap" : "До сжатия" }
    package var systemName: String { isLinux ? "Linux" : "macOS" }
    package var filesNote: String {
        "Файлы в RAM включают кэш. Часть этой памяти \(systemName) может освободить."
    }

    package func title(_ metric: Metric) -> String { metric == .compressed ? compressedColumn : metric.title }

    package func help(_ metric: Metric) -> String {
        guard isLinux else { return metric.help }
        return metric == .compressed
            ? "Страницы процесса, вытесненные в swap."
            : "Собственная и общая память процесса в RAM плюс его страницы в swap. Файловые страницы не входят."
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
