#if os(macOS)
import Foundation
import IOKit
import LensWire

enum DarwinGraphics {
    /// GPU load and memory from the accelerator driver's statistics, the source Activity Monitor
    /// uses. Apple does not document the keys, so any of them may be missing.
    static func read() -> [GPUSample] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [GPUSample] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let statistics = property("PerformanceStatistics", of: service) as? [String: Any] else { continue }
            func number(_ keys: String...) -> UInt64? {
                keys.lazy.compactMap { (statistics[$0] as? NSNumber)?.uint64Value }.first
            }
            result.append(GPUSample(
                name: name(of: service), utilization: number("Device Utilization %", "GPU Activity(%)"),
                memoryUsed: number("In use system memory", "vramUsedBytes"),
                memoryTotal: (property("VRAM,totalMB", of: service) as? NSNumber).map { $0.uint64Value << 20 },
                temperature: number("Temperature(C)"), watts: number("Total Power(W)")
            ))
        }
        return result
    }

    /// GPU time in nanoseconds by process, added up over its connections to the driver. The
    /// driver tells it to everybody.
    static func processTimes() -> [Int32: UInt64] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
        else { return [:] }
        defer { IOObjectRelease(iterator) }
        var times: [Int32: UInt64] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let client = IOIteratorNext(children), client != 0 {
                defer { IOObjectRelease(client) }
                func value(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(client, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                // "pid 433, WindowServer"
                guard let usage = value("AppUsage") as? [[String: Any]], !usage.isEmpty,
                      let creator = value("IOUserClientCreator") as? String,
                      let pid = Int32(creator.dropFirst(4).prefix { $0.isNumber }) else { continue }
                let spent = usage.reduce(UInt64(0)) { $0 &+ (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
                times[pid, default: 0] += spent
            }
        }
        return times
    }

    private static func name(of service: io_object_t) -> String {
        switch property("model", of: service) {
        case let text as String: text
        case let data as Data: String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        default: "GPU"
        }
    }

    private static func property(_ key: String, of service: io_object_t) -> Any? {
        IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                        IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
    }
}
#endif
