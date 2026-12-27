enum Volume {
    /// Size and free space of the root volume, in bytes.
    static func root() -> (total: UInt64, free: UInt64)? {
        var info = statvfs()
        guard statvfs("/", &info) == 0, info.f_frsize > 0 else { return nil }
        let unit = UInt64(info.f_frsize)
        return (UInt64(info.f_blocks) * unit, UInt64(info.f_bavail) * unit)
    }
}

/// The one-minute load average, in hundredths.
func loadAverage() -> UInt64? {
    var loads = [0.0]
    guard getloadavg(&loads, 1) == 1, loads[0] >= 0 else { return nil }
    return UInt64((loads[0] * 100).rounded())
}
