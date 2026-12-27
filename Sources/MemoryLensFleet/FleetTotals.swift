import LensWire
import MemoryLensCore

/// All answering machines taken together. Each resource adds up only the machines that report it.
package struct FleetTotals: Equatable, Sendable {
    package struct Amount: Equatable, Sendable {
        package private(set) var used: UInt64 = 0
        package private(set) var total: UInt64 = 0
        package private(set) var machines = 0

        package var fraction: Double? { total > 0 ? Double(used) / Double(total) : nil }

        fileprivate mutating func add(used: UInt64?, total: UInt64?) {
            guard let used, let total, total > 0 else { return }
            self.used += min(used, total)
            self.total += total
            machines += 1
        }
    }

    package private(set) var memory = Amount()
    package private(set) var swap = Amount()
    package private(set) var disk = Amount()
    /// Dedicated video memory. Apple GPUs share RAM, which `memory` already counts.
    package private(set) var graphicsMemory = Amount()
    /// Busy cores, counted in thousandths.
    package private(set) var cpu = Amount()
    /// Load averaged over all GPUs, each counted as 100.
    package private(set) var gpu = Amount()

    package init(_ machines: [(sample: SystemSample, cores: Int)]) {
        for (sample, cores) in machines {
            memory.add(used: sample.total - min(sample.total, sample.free + sample.files), total: sample.total)
            swap.add(used: sample.swapUsed, total: sample.swapTotal)
            disk.add(used: sample.diskFree.map { (sample.diskTotal ?? $0) - min($0, sample.diskTotal ?? $0) }, total: sample.diskTotal)
            cpu.add(used: sample.cpu.map { $0 * UInt64(cores) }, total: UInt64(cores) * 1000)
            for card in sample.gpus {
                gpu.add(used: card.utilization, total: 100)
                graphicsMemory.add(used: card.memoryUsed, total: card.memoryTotal)
            }
        }
    }
}
