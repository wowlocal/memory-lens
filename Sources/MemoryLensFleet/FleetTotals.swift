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
    /// What all the RAM together consists of.
    package private(set) var composition: PhysicalMemory?
    package private(set) var swap = Amount()
    package private(set) var disk = Amount()
    package private(set) var includesReclaimableSpace = false
    /// Dedicated video memory. Apple GPUs share RAM, which `memory` already counts.
    package private(set) var graphicsMemory = Amount()
    /// Busy cores, counted in thousandths.
    package private(set) var cpu = Amount()
    /// Load averaged over all GPUs, each counted as 100.
    package private(set) var gpu = Amount()

    package init(_ machines: [(sample: SystemSample, cores: Int)]) {
        func sum(_ part: (SystemSample) -> UInt64) -> UInt64 { machines.reduce(0) { $0 + part($1.sample) } }
        composition = PhysicalMemory(total: sum { $0.total }, anonymous: sum { $0.anonymous }, compressed: sum { $0.compressed },
                                     wired: sum { $0.wired }, files: sum { $0.files }, free: sum { $0.free })
        for (sample, cores) in machines {
            memory.add(used: sample.total - min(sample.total, sample.free + sample.files), total: sample.total)
            swap.add(used: sample.swapUsed, total: sample.swapTotal)
            if let volume = sample.rootVolume {
                disk.add(used: volume.total - volume.available, total: volume.total)
                if volume.available > volume.free { includesReclaimableSpace = true }
            }
            cpu.add(used: sample.cpu.map { $0 * UInt64(cores) }, total: UInt64(cores) * 1000)
            for card in sample.gpus {
                gpu.add(used: card.utilization, total: 100)
                graphicsMemory.add(used: card.memoryUsed, total: card.memoryTotal)
            }
        }
    }
}
