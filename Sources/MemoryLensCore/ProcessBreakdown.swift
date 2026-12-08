/// Sums available process measurements while preserving the distinction between zero and missing.
package struct ProcessTotals {
    package private(set) var footprint: UInt64?
    package private(set) var compressed: UInt64?

    package init(_ processes: [ProcessMemory]) {
        for process in processes {
            if let value = process.footprint { footprint = (footprint ?? 0) + value }
            if let value = process.compressed { compressed = (compressed ?? 0) + value }
        }
    }
}

package struct ProcessBreakdown {
    package enum Band: Int, CaseIterable {
        case underTen, tenToHundred, hundredToTwoFifty, twoFiftyAndUp

        private static let mib: UInt64 = 1_048_576

        fileprivate init(bytes: UInt64) {
            switch bytes / Self.mib {
            case 0..<10: self = .underTen
            case 10..<100: self = .tenToHundred
            case 100..<250: self = .hundredToTwoFifty
            default: self = .twoFiftyAndUp
            }
        }
    }

    package struct Bucket {
        package fileprivate(set) var count = 0
        package fileprivate(set) var bytes: UInt64 = 0
    }

    package private(set) var totalBytes: UInt64 = 0
    package private(set) var measuredCount = 0
    package private(set) var missingCount = 0
    private var buckets = Array(repeating: Bucket(), count: Band.allCases.count)

    package var processCount: Int { measuredCount + missingCount }

    package subscript(_ band: Band) -> Bucket { buckets[band.rawValue] }

    package init<S: Sequence>(_ processes: S, metric: Metric) where S.Element == ProcessMemory {
        for process in processes {
            guard let value = metric.value(process) else {
                missingCount += 1
                continue
            }
            let index = Band(bytes: value).rawValue
            buckets[index].count += 1
            buckets[index].bytes += value
            totalBytes += value
            measuredCount += 1
        }
    }
}
