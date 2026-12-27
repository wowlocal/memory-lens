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
    @MainActor static func part(_ used: UInt64, of total: UInt64) -> String {
        let used = Format.bytes(used).split(separator: " "), total = Format.bytes(total)
        guard used.count == 2 else { return "\(used.joined(separator: " ")) из \(total)" }
        return total.hasSuffix(" " + used[1]) ? "\(used[0]) из \(total)" : "\(used[0]) \(used[1]) из \(total)"
    }
}

extension RemoteMachine {
    package func reading(_ section: MachineSection) -> ResourceReading {
        switch section {
        case .memory:
            var reading = ResourceReading(memoryUse)
            guard let memory else { return reading }
            reading.memory = memory.physical
            reading.amount = ResourceReading.part(memory.physical.used, of: memory.physical.total)
            if let swap = memory.swapUsed { reading.note = "swap \(Format.bytes(swap))" }
            reading.brief = reading.note
            return reading
        case .cpu:
            var reading = ResourceReading(cpuUse)
            if let cores = info?.cores { reading.amount = Format.plural(cores, "ядро", "ядра", "ядер") }
            reading.brief = reading.amount
            return reading
        case .gpu:
            var reading = ResourceReading(gpuUse)
            guard let gpus = sample?.gpus, let gpu = gpus.first else {
                if sample != nil { (reading.amount, reading.brief) = ("GPU не найден", "не найден") }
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
            guard let sample, let total = sample.diskTotal, let free = sample.diskFree, total > 0 else { return ResourceReading(nil) }
            return .disk(used: total - min(free, total), total: total)
        case .agents: return ResourceReading(nil)
        }
    }
}

extension ResourceReading {
    @MainActor fileprivate static func disk(used: UInt64, total: UInt64) -> ResourceReading {
        var reading = ResourceReading(Double(used) / Double(total))
        let free = Format.bytes(total - used)
        reading.amount = part(used, of: total)
        reading.note = "свободно \(free)"
        reading.brief = "своб. \(free)"
        return reading
    }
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
            return disk.total > 0 ? .disk(used: disk.used, total: disk.total) : ResourceReading(nil)
        case .agents: return ResourceReading(nil)
        }
    }
}

extension RAMCategory {
    /// For a legend, where the whole bar is about RAM anyway.
    package var shortTitle: String {
        ["anonymous": "Несжатые", "compressed": "Сжатые", "wired": "Закреплённая", "files": "Файлы", "other": "Прочая"][id] ?? title
    }
}
