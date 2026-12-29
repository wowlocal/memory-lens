import Foundation

/// Russian number and size formatting shared by the apps.
@MainActor
package enum Format {
    /// How long ago, such as "5 мин назад". Takes Unix seconds.
    package static func age(since time: UInt64) -> String {
        let minutes = max(0, Int(Date().timeIntervalSince1970) - Int(clamping: time)) / 60
        return minutes < 1 ? "только что" : minutes < 60 ? "\(minutes) мин назад" : minutes < 1440 ? "\(minutes / 60) ч назад" : "\(minutes / 1440) дн назад"
    }

    private static let locale = Locale(identifier: "ru_RU")

    private static let decimal: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let tebibytes: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 3
        return formatter
    }()

    /// A tenth of a TiB can make a disk with tens of GiB free appear to
    /// have identical used and total sizes.
    package static func diskBytes(_ value: UInt64) -> String {
        guard value >= 1 << 40 else { return bytes(value) }
        let number = NSNumber(value: Double(value) / Double(1 << 40))
        return tebibytes.string(from: number).map { $0 + " ТиБ" } ?? bytes(value)
    }

    /// Drive capacities in macOS use powers of ten. Keep file allocations
    /// and RAM in binary units so old directory scans remain comparable.
    private static let driveFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    package static func capacity(_ bytes: UInt64) -> String {
        let divisor: Double, unit: String
        switch bytes {
        case 1_000_000_000_000...: (divisor, unit) = (1e12, "ТБ")
        case 1_000_000_000...: (divisor, unit) = (1e9, "ГБ")
        case 1_000_000...: (divisor, unit) = (1e6, "МБ")
        case 1_000...: (divisor, unit) = (1e3, "КБ")
        default: return "\(bytes) Б"
        }
        let amount = NSNumber(value: Double(bytes) / divisor)
        return driveFormatter.string(from: amount).map { $0 + " " + unit } ?? diskBytes(bytes)
    }

    private static let rateFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let percentFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .percent
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let integer: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = format
        return formatter
    }

    private static let clockFormatter = formatter("HH:mm")
    private static let dayFormatter = formatter("d MMM")

    package static func clock(_ date: Date) -> String { clockFormatter.string(from: date) }
    package static func day(_ date: Date) -> String { dayFormatter.string(from: date) }

    package static func bytes(_ bytes: UInt64?, precise: Bool = false) -> String {
        guard let bytes else { return "—" }
        let units: [(UInt64, String)] = [(1_099_511_627_776, "ТиБ"), (1_073_741_824, "ГиБ"), (1_048_576, "МиБ"), (1_024, "КиБ")]
        for (scale, unit) in units where bytes >= scale {
            let amount = Double(bytes) / Double(scale)
            let value = precise ? String(format: "%.2f", locale: locale, amount)
                : decimal.string(from: NSNumber(value: amount)) ?? ""
            return "\(value) \(unit)"
        }
        return "\(bytes) Б"
    }

    package static func rate(_ value: Double) -> String {
        rateFormatter.string(from: NSNumber(value: value)) ?? "0"
    }

    package static func percent(_ fraction: Double) -> String {
        percentFormatter.string(from: NSNumber(value: fraction)) ?? ""
    }

    package static func count(_ value: Int) -> String {
        integer.string(from: NSNumber(value: value)) ?? String(value)
    }

    package static func time(_ date: Date) -> String { time.string(from: date) }

    /// Russian plural: 1 процесс, 2 процесса, 5 процессов.
    package static func plural(_ value: Int, _ one: String, _ few: String, _ many: String) -> String {
        let mod10 = value % 10, mod100 = value % 100
        let word = if mod10 == 1 && mod100 != 11 { one }
            else if (2...4).contains(mod10) && !(12...14).contains(mod100) { few }
            else { many }
        return "\(count(value)) \(word)"
    }

    package static func processes(_ value: Int) -> String { plural(value, "процесс", "процесса", "процессов") }
}

extension ProcessGroup {
    /// Every process of the group with its PID, RAM and CPU, the largest first: to paste into a
    /// message, a table or a question to an agent.
    @MainActor package var listing: String {
        ([name + (kind.path.map { " · " + $0 } ?? "")] + MemoryQuery.processes(in: self, sort: .physical).map { $0.listing }).joined(separator: "\n")
    }
}

extension ProcessMemory {
    @MainActor package var listing: String {
        [name, "PID \(id)", Format.bytes(physical ?? footprint), cpu.map { "CPU " + Format.percent($0) },
         gpu.map { "GPU " + Format.percent($0) }, executablePath].compactMap { $0 }.joined(separator: "\t")
    }
}
