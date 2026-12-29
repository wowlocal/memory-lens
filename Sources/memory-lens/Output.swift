import Foundation
import MemoryLensCore

/// Human formatting (binary units, English) and JSON building blocks.
enum Text {
    nonisolated(unsafe) static var rawBytes = false

    static func bytes(_ value: UInt64?, precise: Bool = false) -> String {
        guard let value else { return "—" }
        if rawBytes { return String(value) }
        let units: [(UInt64, String)] = [(1 << 40, "TiB"), (1 << 30, "GiB"), (1 << 20, "MiB"), (1 << 10, "KiB")]
        for (scale, unit) in units where value >= scale {
            return String(format: precise ? "%.2f %@" : "%.1f %@", Double(value) / Double(scale), unit)
        }
        return "\(value) B"
    }

    static func percent(_ fraction: Double) -> String { String(format: "%.1f%%", fraction * 100) }

    static func rate(_ value: Double) -> String { String(format: "%.1f", value) }

    static func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
        let count = text.count
        guard count < width else { return text }
        let padding = String(repeating: " ", count: width - count)
        return right ? padding + text : text + padding
    }

    static func truncate(_ text: String, _ width: Int) -> String {
        guard text.count > width, width > 1 else { return text }
        let head = (width - 1) / 2, tail = width - 1 - head
        return String(text.prefix(head)) + "…" + String(text.suffix(tail))
    }

    /// Prints rows as aligned columns. `right` marks right-aligned columns.
    static func table(_ header: [String], _ rows: [[String]], right: Set<Int>, maxWidth: [Int: Int] = [:]) {
        let rows = rows.map { row in
            row.enumerated().map { item in maxWidth[item.offset].map { truncate(item.element, $0) } ?? item.element }
        }
        var widths = header.map(\.count)
        for row in rows { for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) } }
        func line(_ cells: [String]) -> String {
            cells.enumerated().map { pad($0.element, widths[$0.offset], right: right.contains($0.offset)) }
                .joined(separator: "  ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        print(line(header))
        rows.forEach { print(line($0)) }
    }
}

enum JSON {
    static func value(_ bytes: UInt64?) -> Any { bytes.map { NSNumber(value: $0) } ?? NSNull() }

    /// An optional as a JSON value: the value, or null.
    static func nullable<T>(_ value: T?) -> Any { value.map { $0 as Any } ?? NSNull() }

    static func print(_ object: Any, compact: Bool = false) {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if !compact { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options) else { return }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    static func date(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    static func ram(_ system: SystemMemory) -> [String: Any] {
        let physical = system.physical
        return [
            "totalBytes": physical.total,
            "usedBytes": physical.used,
            "appMemoryBytes": value(physical.appMemory),
            "cachedFilesBytes": value(physical.cachedFiles),
            "purgeableBytes": value(physical.purgeable),
            "reusableBytes": value(physical.reusable),
            "pressure": nullable(system.pressure?.id),
            "categories": RAMCategory.all.map { category in
                let bytes = category.bytes(physical)
                return [
                    "id": category.id,
                    "title": category.englishTitle,
                    "bytes": bytes,
                    "fraction": Double(bytes) / Double(physical.total),
                    "description": category.englishExplanation,
                ] as [String: Any]
            },
        ]
    }

    static func swap(_ system: SystemMemory, rates: SwapActivity?, interval: Double?) -> [String: Any] {
        [
            "usedBytes": value(system.swapUsed),
            "swapIns": system.swapIns,
            "swapOuts": system.swapOuts,
            "readPagesPerSecond": nullable(rates?.read),
            "writtenPagesPerSecond": nullable(rates?.written),
            "intervalSeconds": nullable(interval),
        ]
    }

    static func process(_ process: ProcessMemory, group: ProcessGroup? = nil) -> [String: Any] {
        var object: [String: Any] = [
            "pid": process.id,
            "name": process.name,
            "parentPid": nullable(process.parentPID),
            "parentName": nullable(process.parentName),
            "footprintBytes": value(process.footprint),
            "compressedBytes": value(process.compressed),
        ]
        if let group {
            object["group"] = group.name
            object["groupId"] = group.id
        }
        return object
    }

    static func group(_ group: ProcessGroup, metric: Metric, scale: UInt64,
                      processes: [ProcessMemory]? = nil) -> [String: Any] {
        var object: [String: Any] = [
            "id": group.id,
            "name": group.name,
            "kind": group.kind.id,
            "path": nullable(group.kind.path),
            "processCount": group.processes.count,
            "compressedBytes": value(group.compressed),
            "footprintBytes": value(group.footprint),
            "share": scale > 0 ? Double(metric.value(group) ?? 0) / Double(scale) : 0,
        ]
        if let processes { object["processes"] = processes.map { JSON.process($0) } }
        return object
    }

    static func snapshotHeader(_ sample: ProcessSample, metric: Metric) -> [String: Any] {
        let snapshot = sample.snapshot
        return [
            "date": date(snapshot.date),
            "metric": metric.id,
            "processCount": snapshot.processCount,
            "groupCount": snapshot.processGroupCount,
            "compressedTotalBytes": snapshot.compressedTotal,
            "footprintTotalBytes": snapshot.footprintTotal,
            "missingCompressedCount": snapshot.missingCompressedCount,
            "privilegedDataIncluded": sample.privilegedIncluded,
            "privilegedError": nullable(sample.privilegedError),
        ]
    }
}
