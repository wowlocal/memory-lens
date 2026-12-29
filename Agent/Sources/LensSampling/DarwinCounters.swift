#if os(macOS)
import Darwin
import LensWire

public enum DarwinCounters {
    /// Physical memory in bytes. The categories do not overlap.
    public struct Memory: Sendable {
        public var total, anonymous, compressed, wired, files, free: UInt64
        /// Overlapping counters. Never add these to the physical breakdown.
        public var purgeable: UInt64
        public var reusable: UInt64?
        public var swapUsed, swapTotal: UInt64?
        /// Pages since boot.
        public var swapIns, swapOuts: UInt64
    }

    public static func memory() -> Memory? {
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
        // XNU includes speculative file pages in both the free and the file-backed count.
        guard status == KERN_SUCCESS, let total: UInt64 = number("hw.memsize"),
              statistics.free_count >= statistics.speculative_count else { return nil }
        let page = UInt64(pageSize)
        let reusablePages: UInt32? = number("vm.page_reusable_count")
        var swap = xsw_usage()
        let hasSwap = read("vm.swapusage", into: &swap)
        let memory = Memory(
            total: total, anonymous: UInt64(statistics.internal_page_count) * page,
            compressed: UInt64(statistics.compressor_page_count) * page, wired: UInt64(statistics.wire_count) * page,
            files: UInt64(statistics.external_page_count) * page,
            free: UInt64(statistics.free_count - statistics.speculative_count) * page,
            purgeable: UInt64(statistics.purgeable_count) * page,
            reusable: reusablePages.map { UInt64($0) * page },
            swapUsed: hasSwap ? swap.xsu_used : nil, swapTotal: hasSwap ? swap.xsu_total : nil,
            swapIns: statistics.swapins, swapOuts: statistics.swapouts
        )
        let accounted = memory.anonymous + memory.compressed + memory.wired + memory.files + memory.free
        return accounted <= total ? memory : nil
    }

    /// 1 normal, 2 elevated, 4 critical.
    public static func pressure() -> UInt8? {
        let level: UInt32? = number("kern.memorystatus_vm_pressure_level")
        return level.flatMap(UInt8.init(exactly:))
    }

    /// Ticks of all cores first, then of each core.
    static func cpu() -> [ProcText.CPUTicks] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS, let info
        else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        var all = ProcText.CPUTicks(busy: 0, total: 0)
        let cores = (0..<Int(count)).map { core in
            let ticks = (0..<Int(CPU_STATE_MAX)).map { UInt64(UInt32(bitPattern: info[core * Int(CPU_STATE_MAX) + $0])) }
            let total = ticks.reduce(0, +)
            let core = ProcText.CPUTicks(busy: total - ticks[Int(CPU_STATE_IDLE)], total: total, system: ticks[Int(CPU_STATE_SYSTEM)])
            all.busy += core.busy
            all.total += core.total
            all.system += core.system
            return core
        }
        return [all] + cores
    }

    /// XNU keeps lifetime CPU time of tasks that have exited since boot, in Mach ticks.
    static func expiredCPU() -> DarwinCPU.Time? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var data = task_power_info_data_t()
        let capacity = MemoryLayout.size(ofValue: data) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &data) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_EXPIRED_TASK_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count >= capacity else { return nil }
        return .init(userTicks: data.total_user, systemTicks: data.total_system)
    }
}
#endif
