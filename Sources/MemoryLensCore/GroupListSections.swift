package enum GroupListSections {
    package enum Band: Int, CaseIterable, Sendable {
        case gigabyteAndUp, twoHundredToGigabyte, belowTwoHundred, unavailable

        fileprivate init(bytes: UInt64?) {
            guard let bytes else {
                self = .unavailable
                return
            }
            switch bytes {
            case 0..<(200 * 1_048_576): self = .belowTwoHundred
            case (200 * 1_048_576)..<1_073_741_824: self = .twoHundredToGigabyte
            default: self = .gigabyteAndUp
            }
        }
    }

    package struct Section: Sendable {
        package let band: Band
        package let groups: [ProcessGroup]
        package let bytes: UInt64?
        package let processCount: Int

        fileprivate init(band: Band, groups: [ProcessGroup], metric: Metric) {
            self.band = band
            self.groups = groups
            var bytes: UInt64?
            var processCount = 0
            for group in groups {
                if let value = metric.value(group) { bytes = (bytes ?? 0) + value }
                processCount += group.processes.count
            }
            self.bytes = bytes
            self.processCount = processCount
        }
    }

    package static func partition(_ ranked: [ProcessGroup], metric: Metric) -> [Section] {
        let grouped = Dictionary(grouping: ranked) { Band(bytes: metric.value($0)) }
        return Band.allCases.compactMap { band in
            grouped[band].map { Section(band: band, groups: $0, metric: metric) }
        }
    }
}
