package struct GroupListSections {
    package let leaders: [ProcessGroup]
    package let remainder: [ProcessGroup]
    package let remainderBytes: UInt64?
    package let remainderProcessCount: Int

    package init(ranked: [ProcessGroup], metric: Metric, compact: Bool, pinnedID: ProcessGroup.ID?) {
        let limit = compact ? 12 : ranked.count
        var leaders = Array(ranked.prefix(limit))
        var remainder: [ProcessGroup] = []
        var bytes: UInt64?
        var processCount = 0

        for group in ranked.dropFirst(limit) {
            if group.id == pinnedID {
                leaders.append(group)
                continue
            }
            remainder.append(group)
            if let value = metric.value(group) { bytes = (bytes ?? 0) + value }
            processCount += group.processes.count
        }

        self.leaders = leaders
        self.remainder = remainder
        remainderBytes = bytes
        remainderProcessCount = processCount
    }
}
