import Foundation

/// What a window shows about a machine.
package enum MachineSection: Int, CaseIterable, Sendable {
    case overview, memory, cpu, gpu, disk, agents

    /// Those the overview compares machines by.
    package static let resources: [MachineSection] = [.memory, .cpu, .gpu, .disk]

    package var title: String { ["Обзор", "Память", "CPU", "GPU", "Диски", "Агенты"][rawValue] }
    package var symbol: String { ["gauge.with.dots.needle.33percent", "memorychip", "cpu", "square.stack.3d.up", "internaldrive", "person.2.wave.2"][rawValue] }
    /// The overview, the disks and the agents have the whole window, without the list of programs.
    package var listsPrograms: Bool { metric != nil }
    /// What programs are ranked by here.
    package var metric: Metric? { [nil, .physical, .cpu, .gpu, nil, nil][rawValue] }
}

/// What groups are ranked by. The CLI's `--metric` takes the memory ones.
package enum Metric: Int, CaseIterable, Sendable {
    case compressed
    case footprint
    case cpu
    case gpu
    /// Estimated RAM by process. The system-wide total comes from the VM counters.
    case physical
    /// The part of it that is compressed, after compression.
    case packed

    package var id: String { ["compressed", "footprint", "cpu", "gpu", "ram", "ram-compressed"][rawValue] }
    package var isMemory: Bool { self != .cpu && self != .gpu }
    /// What one reading of the CLI can tell.
    package var isForCLI: Bool { self == .compressed || self == .footprint }

    package init?(id: String) {
        guard let metric = Self.allCases.first(where: { $0.id == id.lowercased() }) else { return nil }
        self = metric
    }

    package var title: String { ["Сжатые страницы", "След в памяти", "Загрузка CPU", "Загрузка GPU", "Физическая RAM", "Сжатые данные в RAM"][rawValue] }
    package var englishTitle: String { self == .compressed ? "Compressed (uncompressed size)" : "Footprint" }

    package var help: String {
        switch self {
        case .compressed:
            "Размер страниц до сжатия, привязанный к процессам. В RAM компрессор занимает меньше."
        case .footprint:
            "Показатель macOS для процессов. Уже учитывает сжатые страницы. Сумма по группам может отличаться от физической RAM."
        case .cpu: "100 % соответствует одному ядру. У завершённых процессов показана родительская программа, когда она известна. Нагрузка ядра оценивается по системному времени за вычетом учтённых процессов. Разница замеров остаётся в строке «Не распределено»."
        case .gpu: "Доля времени GPU, которое заняла программа, по данным драйвера. Окна на экран выводит WindowServer, поэтому его доля растёт от прокрутки, анимации и прозрачности в любых программах."
        case .physical:
            "Оценка по процессам включает несжатые данные и долю в компрессоре. macOS может оставить в RAM страницы, которые уже вычла из памяти процесса. Поэтому сумма отличается от общего расхода."
        case .packed: "Сколько RAM занимают сжатые данные программы, уже после сжатия. Это часть того, что она занимает в RAM."
        }
    }

    package var englishHelp: String {
        switch self {
        case .compressed:
            "Size of a process's compressed pages before compression. The compressor occupies less physical RAM."
        default:
            "macOS phys_footprint. Already includes compressed pages; the sum over groups can differ from physical RAM."
        }
    }

    /// Bytes, or thousandths of a core or GPU.
    package func value(_ group: ProcessGroup) -> UInt64? { value(group.footprint, group.compressed, group.cpu, group.gpu, group.physical, group.packed) }
    package func value(_ process: ProcessMemory) -> UInt64? {
        value(process.footprint, process.compressed, process.cpu, process.gpu, process.physical, process.packed)
    }

    private func value(_ footprint: UInt64?, _ compressed: UInt64?, _ cpu: Double?, _ gpu: Double?,
                       _ physical: UInt64?, _ packed: UInt64?) -> UInt64? {
        switch self {
        case .compressed: compressed
        case .footprint: footprint
        case .cpu: cpu.map { UInt64(($0 * 1000).rounded()) }
        case .gpu: gpu.map { UInt64(($0 * 1000).rounded()) }
        case .physical: physical
        case .packed: packed
        }
    }

    @MainActor package func format(_ value: UInt64?) -> String {
        isMemory ? Format.bytes(value) : value.map { Format.percent(Double($0) / 1000) } ?? "—"
    }

    package var sortKey: ProcessSortKey { [.compressed, .footprint, .cpu, .gpu, .physical, .packed][rawValue] }
}

/// Process table columns, usable as sort keys.
package enum ProcessSortKey: String, CaseIterable, Sendable {
    case name, pid, parent, footprint, compressed, cpu, gpu, physical, packed

    /// Numeric columns sort largest first by default; text and PID ascending.
    package var defaultAscending: Bool { self == .name || self == .pid || self == .parent }
}

/// Physical RAM categories: disjoint, summing to installed RAM.
package struct RAMCategory: Sendable {
    package let id: String
    package let title: String
    package let englishTitle: String
    package let explanation: String
    package let englishExplanation: String
    package let bytes: @Sendable (PhysicalMemory) -> UInt64

    package static let all: [RAMCategory] = [
        RAMCategory(id: "anonymous", title: "Несжатые данные", englishTitle: "Uncompressed data",
                    explanation: "Данные без исходного файла. Сюда входят и страницы, которые программы уже разрешили использовать повторно.",
                    englishExplanation: "Anonymous pages, including resident pages that apps have marked as reusable.",
                    bytes: { $0.anonymous }),
        RAMCategory(id: "compressed", title: "Сжатые данные в RAM", englishTitle: "Compressed data in RAM",
                    explanation: "Объём RAM, который физически занимает системный компрессор.",
                    englishExplanation: "Physical RAM occupied by the memory compressor.",
                    bytes: { $0.compressed }),
        RAMCategory(id: "wired", title: "Закреплённая", englishTitle: "Wired",
                    explanation: "Память, которая должна оставаться в RAM. Включает часть памяти ядра и драйверов.",
                    englishExplanation: "Memory that must stay resident, including part of the kernel and drivers.",
                    bytes: { $0.wired }),
        RAMCategory(id: "files", title: "Файлы в RAM", englishTitle: "Files in RAM",
                    explanation: "Файлы, которые macOS держит в RAM, включая кэш и файлы, отображённые в память. В «Занято» они не входят.",
                    englishExplanation: "File-backed pages, including cache and memory-mapped files. Excluded from memory used.",
                    bytes: { $0.files }),
        RAMCategory(id: "other", title: "Прочая", englishTitle: "Other",
                    explanation: "Память вне остальных категорий, включая память, которую система резервирует при загрузке.",
                    englishExplanation: "Remainder of installed RAM not attributed to the categories above.",
                    bytes: { $0.other }),
        RAMCategory(id: "free", title: "Свободная", englishTitle: "Free",
                    explanation: "Физические страницы, которые сейчас не заняты. Освобождаемые файловые страницы учтены отдельно.",
                    englishExplanation: "Unused physical pages (reclaimable file pages are counted under files).",
                    bytes: { $0.free }),
    ]
}

extension Pressure {
    package var id: String {
        switch self {
        case .normal: "normal"
        case .elevated: "elevated"
        case .critical: "critical"
        }
    }
}

extension ProcessGroup.Kind {
    package var id: String {
        switch self {
        case .app: "app"
        case .simulator: "simulator"
        case .androidEmulator: "android-emulator"
        case .kernel: "kernel"
        case .system: "system"
        case .executable: "executable"
        }
    }

    /// Bundle or executable path, when there is one.
    package var path: String? {
        switch self {
        case let .app(bundlePath): bundlePath
        case let .executable(path): path
        case .simulator, .androidEmulator, .kernel, .system: nil
        }
    }
}

package enum GroupLookup {
    case found(ProcessGroup)
    case ambiguous([ProcessGroup])
    case notFound
}

/// Filtering, ranking and lookup rules. The app and the CLI both go through here.
package enum MemoryQuery {
    package static func normalized(_ search: String?) -> String {
        (search ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A process matches by name or by PID digits.
    package static func matches(_ process: ProcessMemory, _ term: String) -> Bool {
        process.name.localizedStandardContains(term) || String(process.id).contains(term)
    }

    /// A group matches by its name or by any of its processes.
    package static func matches(_ group: ProcessGroup, _ term: String) -> Bool {
        term.isEmpty || group.name.localizedStandardContains(term) || group.processes.contains { matches($0, term) }
    }

    /// Groups matching the search, largest first by the metric, then by name.
    ///
    /// Without a search, programs below `least` are left out before sorting: hundreds of idle ones
    /// have equal values, and comparing their names costs more than all the rest.
    package static func groups(in snapshot: ProcessSnapshot, metric: Metric, search: String? = nil, least: UInt64 = 0, keeping kept: ProcessGroup.ID? = nil) -> [ProcessGroup] {
        let term = normalized(search), least = term.isEmpty ? least : 0
        // Rows that stand for no program belong only to the resource they explain.
        return snapshot.groups.filter { matches($0, term) && (!$0.processes.isEmpty || metric.value($0) != nil) && (least == 0 || (metric.value($0) ?? 0) >= least || $0.id == kept) }.sorted { lhs, rhs in
            let a = metric.value(lhs) ?? 0, b = metric.value(rhs) ?? 0
            if a != b { return a > b }
            return byName(lhs, rhs)
        }
    }

    private static func byName(_ lhs: ProcessGroup, _ rhs: ProcessGroup) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }

    /// Only three to ten groups fit a summary. Once full, skip all readings below
    /// the last visible one without sorting or comparing the names of the rest.
    package static func leaders(in snapshot: ProcessSnapshot, metric: Metric, count: Int, programsOnly: Bool = true) -> [ProcessGroup] {
        guard count > 0 else { return [] }
        let least: UInt64 = metric.isMemory ? 1 : 10
        var best: [(group: ProcessGroup, value: UInt64)] = []
        best.reserveCapacity(min(snapshot.groups.count, count))
        var cutoff = least
        for group in snapshot.groups {
            guard !programsOnly || !group.processes.isEmpty, let value = metric.value(group), value >= cutoff else { continue }
            var index = best.count
            while index > 0 {
                let other = best[index - 1]
                guard value > other.value || (value == other.value && byName(group, other.group)) else { break }
                index -= 1
            }
            guard index < count else { continue }
            if best.count == count { best.removeLast() }
            best.insert((group, value), at: index)
            if best.count == count { cutoff = best[count - 1].value }
        }
        return best.map(\.group)
    }

    /// Processes of a group shown for a search: all of them when the group name matches,
    /// otherwise only the matching ones.
    package static func processes(
        in group: ProcessGroup, search: String? = nil,
        sort: ProcessSortKey, ascending: Bool? = nil
    ) -> [ProcessMemory] {
        let term = normalized(search)
        let matchesGroup = term.isEmpty || group.name.localizedStandardContains(term)
        let rows = matchesGroup ? group.processes : group.processes.filter { matches($0, term) }
        return sorted(rows, by: sort, ascending: ascending ?? sort.defaultAscending)
    }

    package static func sorted(_ processes: [ProcessMemory], by key: ProcessSortKey, ascending: Bool) -> [ProcessMemory] {
        processes.sorted { lhs, rhs in
            switch key {
            case .name:
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
            case .pid:
                break
            case .parent:
                let order = (lhs.parentName ?? "").localizedStandardCompare(rhs.parentName ?? "")
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
                let a = lhs.parentPID ?? 0, b = rhs.parentPID ?? 0
                if a != b { return ascending ? a < b : a > b }
            case .footprint, .compressed, .physical, .packed:
                let metric: Metric = key == .footprint ? .footprint : key == .compressed ? .compressed : key == .packed ? .packed : .physical
                let a = metric.value(lhs) ?? 0, b = metric.value(rhs) ?? 0
                if a != b { return ascending ? a < b : a > b }
            case .cpu:
                let a = lhs.cpu ?? -1, b = rhs.cpu ?? -1
                if a != b { return ascending ? a < b : a > b }
            case .gpu:
                let a = lhs.gpu ?? -1, b = rhs.gpu ?? -1
                if a != b { return ascending ? a < b : a > b }
            }
            return key == .pid && !ascending ? lhs.id > rhs.id : lhs.id < rhs.id
        }
    }

    /// The denominator of a group's share bar: total compressed size, or the largest group.
    package static func scale(snapshot: ProcessSnapshot, ranked: [ProcessGroup], metric: Metric) -> UInt64 {
        metric == .compressed ? snapshot.compressedTotal : ranked.first.flatMap(metric.value) ?? 0
    }

    /// Finds a group by id or path, exact name, a PID inside it, or a unique partial name.
    package static func lookup(_ query: String, in groups: [ProcessGroup]) -> GroupLookup {
        let term = normalized(query)
        guard !term.isEmpty else { return .notFound }
        if let group = groups.first(where: { $0.id == term || $0.kind.path == term }) { return .found(group) }
        let exact = groups.filter { $0.name.compare(term, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        if exact.count == 1 { return .found(exact[0]) }
        if let pid = Int32(term), let group = groups.first(where: { $0.processes.contains { $0.id == pid } }) {
            return .found(group)
        }
        if exact.count > 1 { return .ambiguous(exact) }
        let partial = groups.filter { $0.name.localizedStandardContains(term) }
        switch partial.count {
        case 0: return .notFound
        case 1: return .found(partial[0])
        default: return .ambiguous(partial)
        }
    }
}

/// How the CLI drives the running app: a distributed notification, or launch arguments.
package enum AppCommand {
    package static let bundleIdentifier = "local.macos.memory-lens"
    package static let notificationName = "local.macos.memory-lens.command"

    package struct Request: Sendable, Equatable {
        package var metric: Metric?
        package var search: String?
        package var group: String?
        package var refresh = false

        package init(metric: Metric? = nil, search: String? = nil, group: String? = nil, refresh: Bool = false) {
            self.metric = metric
            self.search = search
            self.group = group
            self.refresh = refresh
        }

        package var isEmpty: Bool { metric == nil && search == nil && group == nil && !refresh }

        package var userInfo: [String: String] {
            var info: [String: String] = [:]
            info["metric"] = metric?.id
            info["search"] = search
            info["group"] = group
            if refresh { info["refresh"] = "1" }
            return info
        }

        package init(userInfo: [AnyHashable: Any]?) {
            let info = userInfo ?? [:]
            metric = (info["metric"] as? String).flatMap(Metric.init(id:))
            search = info["search"] as? String
            group = info["group"] as? String
            refresh = info["refresh"] != nil
        }

        package var arguments: [String] {
            var arguments: [String] = []
            if let metric { arguments += ["--metric", metric.id] }
            if let search { arguments += ["--search", search] }
            if let group { arguments += ["--group", group] }
            return arguments
        }

        /// Reads `--metric`, `--search` and `--group` from launch arguments, ignoring anything else.
        package init(arguments: [String]) {
            var iterator = arguments.makeIterator()
            while let argument = iterator.next() {
                switch argument {
                case "--metric": metric = iterator.next().flatMap(Metric.init(id:))
                case "--search": search = iterator.next()
                case "--group": group = iterator.next()
                default: break
                }
            }
        }
    }
}
