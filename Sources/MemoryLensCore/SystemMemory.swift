import Darwin
import Foundation

package enum Pressure: UInt32, Sendable {
    case normal = 1
    case elevated = 2
    case critical = 4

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

package struct SystemMemory: Sendable {
    package let physical: PhysicalMemory
    package let pressure: Pressure?
    package let swapUsed: UInt64?
    package let swapIns: UInt64
    package let swapOuts: UInt64
    package let uptime: TimeInterval

    package static func read() -> Self? {
        var statistics = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        let status = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS, let physical = PhysicalMemory(
            total: ProcessInfo.processInfo.physicalMemory,
            pageSize: UInt64(pageSize),
            anonymousPages: UInt64(statistics.internal_page_count),
            compressorPages: UInt64(statistics.compressor_page_count),
            wiredPages: UInt64(statistics.wire_count),
            filePages: UInt64(statistics.external_page_count),
            freePages: UInt64(statistics.free_count),
            speculativePages: UInt64(statistics.speculative_count)
        ) else { return nil }

        var swap = xsw_usage()
        var pressure: UInt32 = 0
        let hasSwap = readSysctl("vm.swapusage", into: &swap)
        let hasPressure = readSysctl("kern.memorystatus_vm_pressure_level", into: &pressure)

        return Self(
            physical: physical,
            pressure: hasPressure ? Pressure(rawValue: pressure) : nil,
            swapUsed: hasSwap ? swap.xsu_used : nil,
            swapIns: statistics.swapins,
            swapOuts: statistics.swapouts,
            uptime: ProcessInfo.processInfo.systemUptime
        )
    }

    private static func readSysctl<T>(_ name: String, into value: inout T) -> Bool {
        withUnsafeMutableBytes(of: &value) { buffer in
            var size = buffer.count
            return sysctlbyname(name, buffer.baseAddress, &size, nil, 0) == 0 && size == buffer.count
        }
    }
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
