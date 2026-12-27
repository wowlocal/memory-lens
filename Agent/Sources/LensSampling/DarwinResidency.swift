#if os(macOS)
import Foundation

/// How long the GPU was busy, from the counters behind `powermetrics`, macmon and btop.
///
/// The driver's own "Device Utilization %" is a glimpse of the last moment: it jumps by twenty
/// points on a steady load and stays below 100 on a full one. These counters add up the time in
/// each power state, so the difference of two readings is a true average. No root needed.
///
/// The library has no header, hence every step may fail. Then, and on Intel, the driver's number
/// is shown instead.
final class GraphicsResidency {
    private typealias Copy = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?)
        -> Unmanaged<CFTypeRef>?
    private typealias Sample = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Name = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias Count = @convention(c) (CFDictionary) -> Int32
    private typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    private typealias Residency = @convention(c) (CFDictionary, Int32) -> Int64

    private let subscription: CFTypeRef
    private let channels: CFMutableDictionary
    private let sample: Sample
    private let name: Name
    private let count: Count
    private let stateName: StateName
    private let residency: Residency
    /// One IOReport subscription, with independent intervals for the charts and the minute log.
    struct Interval {
        private var previous: (time: UInt64, busy: Int64, total: Int64)?
        let maximumAge: UInt64

        init(maximumAge: UInt64) { self.maximumAge = maximumAge }

        mutating func update(busy: Int64, total: Int64, now: UInt64) -> Double? {
            defer { previous = (now, busy, total) }
            guard let previous, now > previous.time, now - previous.time <= maximumAge,
                  busy >= previous.busy, total > previous.total else { return nil }
            return GraphicsResidency.share(busy - previous.busy, of: total - previous.total)
        }
    }

    private var live = Interval(maximumAge: CPURates.maximumAge)
    private var history = Interval(maximumAge: AverageBaselines.maximumAge)

    init?() {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY) else { return nil }
        func find<T>(_ name: String, _ type: T.Type) -> T? { dlsym(library, name).map { unsafeBitCast($0, to: type) } }
        guard let copy = find("IOReportCopyChannelsInGroup", Copy.self), let subscribe = find("IOReportCreateSubscription", Subscribe.self),
              let sample = find("IOReportCreateSamples", Sample.self), let name = find("IOReportChannelGetChannelName", Name.self),
              let count = find("IOReportStateGetCount", Count.self), let stateName = find("IOReportStateGetNameForIndex", StateName.self),
              let residency = find("IOReportStateGetResidency", Residency.self),
              let channels = copy("GPU Stats" as CFString, "GPU Performance States" as CFString, 0, 0, 0)?.takeRetainedValue() else { return nil }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = subscribe(nil, channels, &subscribed, 0, nil)?.takeRetainedValue() else { return nil }
        subscribed?.release()
        (self.subscription, self.channels, self.sample, self.name) = (subscription, channels, sample, name)
        (self.count, self.stateName, self.residency) = (count, stateName, residency)
        guard read() != nil else { return nil }
    }

    /// The busy part of the time since the last call. Nil after a long pause.
    func busy(now: UInt64, forHistory: Bool = false) -> Double? {
        guard let (busy, total) = read() else { return nil }
        if forHistory { return history.update(busy: busy, total: total, now: now) }
        return live.update(busy: busy, total: total, now: now)
    }

    static func share(_ busy: Int64, of total: Int64) -> Double? { total > 0 && busy >= 0 ? min(1, Double(busy) / Double(total)) : nil }

    private func read() -> (busy: Int64, total: Int64)? {
        guard let reading = sample(subscription, channels, nil)?.takeRetainedValue() as? [String: Any],
              let list = reading["IOReportChannels"] as? [NSDictionary] else { return nil }
        for channel in list where name(channel)?.takeUnretainedValue() as String? == "GPUPH" {
            var busy: Int64 = 0, total: Int64 = 0
            let states = count(channel)
            guard states > 0 else { return nil }
            for index in 0..<states {
                let time = residency(channel, index)
                guard time >= 0, let state = stateName(channel, index)?.takeUnretainedValue() as String? else { return nil }
                total += time
                if !["OFF", "IDLE", "DOWN"].contains(state) { busy += time }
            }
            return total > 0 ? (busy, total) : nil
        }
        return nil
    }
}
#endif
