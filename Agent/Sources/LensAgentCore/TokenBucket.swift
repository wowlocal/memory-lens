import LensSampling

/// Bounds how much public-key work strangers can cause.
struct TokenBucket {
    let capacity: Double
    let perSecond: Double
    private var tokens: Double
    private var time: UInt64 = 0

    init(capacity: Double, perSecond: Double) {
        self.capacity = capacity
        self.perSecond = perSecond
        tokens = capacity
    }

    mutating func take(now: UInt64) -> Bool {
        tokens = min(capacity, tokens + Double(now - min(now, time)) / 1000 * perSecond)
        time = now
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}

/// Goes to the system journal, or to the log file on macOS. Never contains tokens or keys.
func log(_ message: String) {
    _ = Files.write(Array("memory-lens-agent: \(message)\n".utf8), to: 2)
}
