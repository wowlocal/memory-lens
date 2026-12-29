/// The used space on a volume estimates how much data we can find. It cannot
/// predict time remaining, and a single folder usually has no estimate at all.
package struct DiskScanProgress: Equatable, Sendable {
    package static let hint = "Папки можно открыть после подсчёта"
    package let allocated: UInt64
    package let expected: UInt64?

    package init(allocated: UInt64, expected: UInt64?) {
        self.allocated = allocated
        self.expected = expected.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Keep a gap until the scanner actually sends its final result.
    package var fraction: Double? {
        expected.map { min(0.99, Double(allocated) / Double($0)) }
    }

    @MainActor package var amount: String {
        let size = Format.diskBytes(allocated)
        guard let expected, allocated < expected else { return size }
        return "\(size) из \(Format.diskBytes(expected))"
    }
}
