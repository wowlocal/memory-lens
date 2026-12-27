#if os(Linux)
import LensWire

extension HostSampler {
    /// ZFS keeps its file cache outside the page cache.
    func arcSize() -> UInt64 {
        guard let text = files.read("/proc/spl/kstat/zfs/arcstats") else { return 0 }
        for line in text.split(separator: 10) where line.starts(with: "size ".utf8) {
            return line.split(separator: 32).last.flatMap { ProcText.number($0) } ?? 0
        }
        return 0
    }

    /// RAM a compressed swap device occupies: the third field of `mm_stat`.
    func zramMemory(_ device: String) -> UInt64 {
        guard let text = files.read("/sys/block/\(device)/mm_stat") else { return 0 }
        let fields = text.split(separator: 32)
        return fields.count > 2 ? ProcText.number(fields[2]) ?? 0 : 0
    }

    /// Pages swapped in and out since boot.
    func pagingCounters() -> (read: UInt64, written: UInt64) {
        guard let text = files.read("/proc/vmstat") else { return (0, 0) }
        var result: (read: UInt64, written: UInt64) = (0, 0)
        for line in text.split(separator: 10) {
            if line.starts(with: "pswpin ".utf8) {
                result.read = ProcText.number(line.dropFirst(7)) ?? 0
            } else if line.starts(with: "pswpout ".utf8) {
                result.written = ProcText.number(line.dropFirst(8)) ?? 0
                break
            }
        }
        return result
    }

    /// Linux has no single pressure level. Stall time says whether programs actually wait for
    /// memory; the amount available catches a machine about to run out.
    func pressure(_ memory: ProcText.Memory) -> UInt8 {
        let stalls = files.read("/proc/pressure/memory").flatMap { ProcText.pressure($0) } ?? (0, 0)
        return ProcText.pressureLevel(stalls: stalls, available: memory.available, total: memory.total)
    }
}
#endif
