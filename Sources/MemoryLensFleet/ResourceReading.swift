import LensWire
import MemoryLensCore

/// One resource of a machine, or of all machines together, in words ready to show.
package struct ResourceReading: Equatable, Sendable {
    /// The number everybody looks for first.
    package var value = "—"
    /// How much that is, such as "45,4 из 64,0 ГиБ" or "16 ядер".
    package var amount = ""
    /// What else is worth knowing.
    package var note = ""
    /// The only words left when the column is narrow.
    package var brief = ""
    /// The share taken, from 0 to 1.
    package var fraction: Double?
    /// What the RAM consists of.
    package var memory: PhysicalMemory?

    /// Nothing is known.
    @MainActor package static var unknown: ResourceReading { ResourceReading(nil) }

    @MainActor fileprivate init(_ fraction: Double?) {
        self.fraction = fraction
        if let fraction { value = Self.percent(fraction) }
    }

    @MainActor package static func percent(_ fraction: Double) -> String { Format.percent((fraction * 100).rounded() / 100) }

    /// Adds the peak of the bars to the note, and the period where nothing else tells it.
    @MainActor package func adding(_ bars: LoadBars, namesPeriod: Bool = false) -> Self {
        // A bar averages several seconds, so the reading of this moment can be above them all.
        guard let peak = [bars.peak, fraction].compactMap({ $0 }).max(), bars.peak != nil else { return self }
        var reading = self
        let text = "пик \(Self.percent(peak))" + (namesPeriod ? " за 10 мин" : "")
        reading.note = note.isEmpty ? text : "\(text) · \(note)"
        return reading
    }

    /// For VoiceOver.
    package var spoken: String { ([value] + [amount, note].filter { !$0.isEmpty }).joined(separator: ", ") }

    /// "1,3 из 1,8 ТиБ", or both units when they differ.
    @MainActor package static func part(_ used: UInt64, of total: UInt64, disk: Bool = false, precise: Bool = false) -> String {
        let used = (disk ? Format.capacity(used) : Format.bytes(used, precise: precise)).split(separator: " ")
        let total = disk ? Format.capacity(total) : Format.bytes(total)
        guard used.count == 2 else { return "\(used.joined(separator: " ")) из \(total)" }
        return total.hasSuffix(" " + used[1]) ? "\(used[0]) из \(total)" : "\(used[0]) \(used[1]) из \(total)"
    }
}

extension SystemSample {
    package var cpuUse: Double? { cpu.map { Double($0) / 1000 } }
    package var gpuUse: Double? {
        let loads = gpus.compactMap(\.utilization)
        return loads.isEmpty ? nil : Double(loads.reduce(0, +)) / Double(loads.count) / 100
    }

    /// One resource of the machine this was read on.
    @MainActor package func reading(_ section: MachineSection, cores: Int?) -> ResourceReading {
        switch section {
        case .memory:
            var reading = ResourceReading(nil)
            guard let memory = SystemMemory(self) else { return reading }
            reading = ResourceReading(Double(memory.physical.used) / Double(memory.physical.total))
            reading.memory = memory.physical
            reading.amount = ResourceReading.part(memory.physical.used, of: memory.physical.total)
            if let swap = memory.swapUsed { reading.note = "swap \(Format.bytes(swap))" }
            reading.brief = reading.note
            return reading
        case .cpu:
            var reading = ResourceReading(cpuUse)
            if let cores { reading.amount = Format.plural(cores, "ядро", "ядра", "ядер") }
            reading.brief = reading.amount
            return reading
        case .gpu:
            var reading = ResourceReading(gpuUse)
            guard let gpu = gpus.first else {
                (reading.amount, reading.brief) = ("GPU не найден", "не найден")
                return reading
            }
            // Apple GPUs live in RAM, which is already counted there.
            if gpus.count > 1 {
                reading.amount = Format.plural(gpus.count, "видеокарта", "видеокарты", "видеокарт")
            } else if let used = gpu.memoryUsed, let total = gpu.memoryTotal {
                reading.amount = ResourceReading.part(used, of: total)
            } else {
                reading.amount = gpu.name
            }
            reading.note = gpus.compactMap(\.temperature).max().map { "\($0) °C" } ?? ""
            reading.brief = reading.note
            return reading
        case .disk:
            return rootVolume?.usage ?? .unknown
        case .overview, .agents: return ResourceReading(nil)
        }
    }

    /// One source for the live total, row, detail and the sum across hosts.
    package var rootVolume: DiskReply.Volume? {
        guard let total = diskTotal, let free = diskFree, total > 0 else { return nil }
        let raw = min(free, total)
        let available = diskReclaimable.flatMap { $0 <= total - raw ? raw + $0 : nil }
        return DiskReply.Volume(path: "/", name: "", total: total, free: raw, availableForImportantUsage: available)
    }
}

extension RemoteMachine {
    package func reading(_ section: MachineSection) -> ResourceReading {
        sample?.reading(section, cores: info?.cores) ?? .unknown
    }
}

extension ResourceReading {
    @MainActor fileprivate static func disk(used: UInt64, total: UInt64, estimated: Bool) -> ResourceReading {
        var reading = ResourceReading(Double(used) / Double(total))
        let free = Format.capacity(total - used)
        reading.amount = part(used, of: total, disk: true)
        reading.note = estimated ? "доступно ≈\(free)" : "свободно \(free)"
        reading.brief = estimated ? "дост. ≈\(free)" : "своб. \(free)"
        return reading
    }
}

extension DiskReply.Volume {
    /// The mount list supplies labels, other drives and the optional OS estimate.
    /// The root drive also has a live counter, shared by every overview.
    package func updatingRoot(from sample: SystemSample?) -> Self {
        guard path == "/", var live = sample?.rootVolume else { return self }
        live.name = name
        return live
    }

    /// The OS estimate already includes free blocks. Do not add them twice.
    package var available: UInt64 {
        guard let estimate = availableForImportantUsage, estimate <= total, estimate > free,
              estimate - free >= 1 << 20 else { return min(free, total) }
        return estimate
    }

    @MainActor package var usage: ResourceReading {
        total > 0 ? .disk(used: total - available, total: total, estimated: available > free) : .unknown
    }

    @MainActor package var estimate: String? {
        guard available > free else { return nil }
        return "Свободно сейчас \(Format.capacity(free)) · macOS может освободить ещё ≈\(Format.capacity(available - free))"
    }

    @MainActor package var primaryUsage: String {
        let reading = usage
        if available > free { return "Доступно ≈\(Format.capacity(available)) из \(Format.capacity(total)) · занято ≈\(Format.capacity(total - available))" }
        return "Занято \(reading.amount) · \(reading.note)"
    }

    /// Compare a scan of "/" with the raw block count, never with projected
    /// use after eviction. Cloned files can make the scan larger than usage.
    @MainActor package func comparison(with folder: DiskReply.Folder) -> DiskComparison? {
        guard path == "/", folder.path == "/", total > 0, free <= total else { return nil }
        let used = total - free, mapped = folder.allocated
        let delta = max(used, mapped) - min(used, mapped)
        let direction = used >= mapped ? "вне карты" : "сверх занятого места"
        let summary = "На диске занято \(Format.diskBytes(used)) · в файлах \(Format.diskBytes(mapped)) · разница \(Format.diskBytes(delta))"
        let availability = available > free
            ? "Доступно ≈\(Format.capacity(available)) (\(Format.diskBytes(available))) · свободно сейчас \(Format.capacity(free))"
            : "Свободно сейчас \(Format.capacity(free)) (\(Format.diskBytes(free)))"
        let note = "Карта показывает сумму размеров доступных файлов на момент подсчёта. Сейчас \(Format.diskBytes(delta)) \(direction). Снимки, другие тома, служебные данные и закрытые папки могут занимать место вне карты. Файлы с общими блоками могут учитываться несколько раз."
        return DiskComparison(summary: summary, availability: availability, note: note)
    }
}

package struct DiskComparison: Equatable, Sendable {
    package let summary: String
    package let availability: String
    package let note: String
}

extension FleetTotals {
    @MainActor package func reading(_ section: MachineSection) -> ResourceReading {
        switch section {
        case .memory:
            var reading = ResourceReading(memory.fraction)
            guard memory.machines > 0 else { return reading }
            reading.memory = composition
            reading.amount = ResourceReading.part(memory.used, of: memory.total)
            if swap.machines > 0 { reading.note = "swap \(Format.bytes(swap.used))" }
            reading.brief = reading.note
            return reading
        case .cpu:
            var reading = ResourceReading(cpu.fraction)
            if cpu.machines > 0 { reading.amount = Format.plural(Int(cpu.total / 1000), "ядро", "ядра", "ядер") }
            reading.brief = reading.amount
            return reading
        case .gpu:
            var reading = ResourceReading(gpu.fraction)
            if graphicsMemory.machines > 0 {
                reading.amount = ResourceReading.part(graphicsMemory.used, of: graphicsMemory.total)
            } else if gpu.machines > 0 {
                reading.amount = Format.plural(gpu.machines, "видеокарта", "видеокарты", "видеокарт")
            }
            return reading
        case .disk:
            return disk.total > 0 ? .disk(used: disk.used, total: disk.total, estimated: includesReclaimableSpace) : ResourceReading(nil)
        case .overview, .agents: return ResourceReading(nil)
        }
    }
}

extension RAMCategory {
    /// For a legend, where the whole bar is about RAM anyway.
    package var shortTitle: String {
        ["anonymous": "Несжатые", "compressed": "Сжатые", "wired": "Закреплённая", "files": "Файлы", "other": "Прочая"][id] ?? title
    }
}
