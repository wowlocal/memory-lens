import Foundation
import LensWire
#if os(macOS)
import LensSampling
#endif

package enum Pressure: UInt32, Sendable {
    case normal = 1
    case elevated = 2
    case critical = 4

    /// When shown outside the memory section, always name the resource.
    package var status: String {
        switch self {
        case .normal: "Память в норме"
        case .elevated: "Память под нагрузкой"
        case .critical: "Нехватка памяти"
        }
    }

    package var title: String {
        switch self {
        case .normal: "В норме"
        case .elevated: "Повышенная"
        case .critical: "Критическая"
        }
    }
}

package struct PhysicalMemory: Equatable, Sendable {
    package let total: UInt64
    package let anonymous: UInt64
    package let compressed: UInt64
    package let wired: UInt64
    package let files: UInt64
    package let other: UInt64
    package let free: UInt64
    /// Supplemental macOS counters, not extra segments of the physical memory bar.
    package private(set) var purgeable: UInt64?
    package private(set) var reusable: UInt64?

    package init?(
        total: UInt64,
        pageSize: UInt64,
        anonymousPages: UInt64,
        compressorPages: UInt64,
        wiredPages: UInt64,
        filePages: UInt64,
        freePages: UInt64,
        speculativePages: UInt64
    ) {
        // XNU includes speculative file pages in both the free and file-backed counts.
        guard total > 0, pageSize > 0, freePages >= speculativePages else { return nil }

        self.total = total
        anonymous = anonymousPages * pageSize
        compressed = compressorPages * pageSize
        wired = wiredPages * pageSize
        files = filePages * pageSize
        free = (freePages - speculativePages) * pageSize
        let accounted = anonymous + compressed + wired + files + free
        guard accounted <= total else { return nil }
        other = total - accounted
    }
}

extension PhysicalMemory {
    /// Bytes of each category. `other` is what they leave of the installed memory.
    package init?(total: UInt64, anonymous: UInt64, compressed: UInt64, wired: UInt64, files: UInt64, free: UInt64,
                  purgeable: UInt64? = nil, reusable: UInt64? = nil) {
        self.init(total: total, pageSize: 1, anonymousPages: anonymous, compressorPages: compressed, wiredPages: wired,
                  filePages: files, freePages: free, speculativePages: 0)
        // A separately sampled or stale detail must not invalidate the main reading.
        self.purgeable = purgeable.flatMap { $0 <= anonymous ? $0 : nil }
        self.reusable = reusable.flatMap { $0 <= anonymous ? $0 : nil }
    }

    /// Activity Monitor's Memory Used. File-backed pages already include speculative reads.
    /// Some anonymous pages can be reclaimed too, but still count here while resident.
    package var used: UInt64 { total - free - files }

    /// Activity Monitor includes purgeable pages in both Memory Used and Cached Files.
    package var cachedFiles: UInt64? { purgeable.map { files + $0 } }
    package var appMemory: UInt64? { purgeable.map { anonymous - $0 } }
}

package struct SystemMemory: Sendable {
    package let physical: PhysicalMemory
    package let pressure: Pressure?
    package let swapUsed: UInt64?
    package let swapIns: UInt64
    package let swapOuts: UInt64
    package let uptime: TimeInterval

    package init(physical: PhysicalMemory, pressure: Pressure?, swapUsed: UInt64?, swapIns: UInt64, swapOuts: UInt64,
                 uptime: TimeInterval) {
        self.physical = physical
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.swapIns = swapIns
        self.swapOuts = swapOuts
        self.uptime = uptime
    }

    /// A reading an agent sent.
    package init?(_ sample: SystemSample) {
        guard let physical = PhysicalMemory(
            total: sample.total, anonymous: sample.anonymous, compressed: sample.compressed, wired: sample.wired,
            files: sample.files, free: sample.free, purgeable: sample.purgeable, reusable: sample.reusable
        ) else { return nil }
        self.init(physical: physical, pressure: sample.pressure.flatMap { Pressure(rawValue: UInt32($0)) },
                  swapUsed: sample.swapUsed, swapIns: sample.swapIns, swapOuts: sample.swapOuts,
                  uptime: Double(sample.uptimeMilliseconds) / 1000)
    }

    #if os(macOS)
    package static func read() -> Self? {
        guard let memory = DarwinCounters.memory(), let physical = PhysicalMemory(
            total: memory.total, anonymous: memory.anonymous, compressed: memory.compressed, wired: memory.wired,
            files: memory.files, free: memory.free, purgeable: memory.purgeable, reusable: memory.reusable
        ) else { return nil }
        return Self(
            physical: physical, pressure: DarwinCounters.pressure().flatMap { Pressure(rawValue: UInt32($0)) },
            swapUsed: memory.swapUsed, swapIns: memory.swapIns, swapOuts: memory.swapOuts,
            uptime: ProcessInfo.processInfo.systemUptime
        )
    }
    #endif
}

package struct SwapActivity: Sendable {
    package let read: Double
    package let written: Double

    package init?(previous: SystemMemory, current: SystemMemory) {
        let elapsed = current.uptime - previous.uptime
        guard elapsed > 0, current.swapIns >= previous.swapIns, current.swapOuts >= previous.swapOuts else {
            return nil
        }
        read = Double(current.swapIns - previous.swapIns) / elapsed
        written = Double(current.swapOuts - previous.swapOuts) / elapsed
    }
}
