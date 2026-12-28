import Foundation
import LensDisk

/// Only used in the desktop app on the Mac that owns the startup disk.
/// A date would target every mounted disk, so the sole target is always "/".
struct TimeMachine: Sendable {
    enum Goal: Int, CaseIterable, Sendable {
        case ten = 10, fifty = 50, hundred = 100, quarter = 256, half = 512, oneTiB = 1024, all = 0

        var arguments: [String] {
            if self == .all { return ["deletelocalsnapshots", "/"] }
            return ["thinlocalsnapshots", "/", String(UInt64(rawValue) << 30), "1"]
        }

        var title: String {
            switch self {
            case .all: "Все локальные снимки"
            case .oneTiB: "Около 1 ТиБ"
            default: "Около \(rawValue) ГиБ"
            }
        }
    }

    struct Review: Sendable, Equatable {
        let snapshots: [String]
        let free: UInt64?
    }

    enum Problem: Error, Equatable {
        case unavailable, backupInProgress, changed, denied, failed, unavailableAfterCleanup
    }

    struct Output: Sendable {
        let status: Int32
        let text: String
    }

    var run: @Sendable ([String]) throws -> Output = { arguments in
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        if arguments == ["latestbackup", "-t"] {
            // A disconnected network destination can keep this read pending.
            // Never interrupt a backup or an operation that modifies snapshots.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6) {
                if process.isRunning { process.terminate() }
            }
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, text: String(decoding: output, as: UTF8.self))
    }
    var readFree: @Sendable () -> UInt64? = { DiskVolumes.root()?.free }

    private func checked(_ arguments: [String]) throws -> String {
        let output = try run(arguments)
        let text = output.text.lowercased()
        if ["not permitted", "permission denied", "full disk access", "requires root", "not authorized"].contains(where: { text.contains($0) }) {
            throw Problem.denied
        }
        guard output.status == 0 else { throw Problem.failed }
        return output.text
    }

    /// Ask for the latest completed backup on the destination. Do not mount
    /// backup volumes or infer success from the age of a local snapshot.
    func lastBackup() -> Date? {
        guard let value = try? checked(["latestbackup", "-t"]).trimmingCharacters(in: .whitespacesAndNewlines),
              value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}/) != nil else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.date(from: value)
    }

    /// Compare the actual set of local restore points, not just its count.
    func review() throws -> Review {
        let status = try checked(["status"]).split(whereSeparator: \.isNewline).map {
            $0.filter { !$0.isWhitespace && $0 != ";" }
        }
        if status.contains("Running=1") { throw Problem.backupInProgress }
        guard status.contains("Running=0") else { throw Problem.unavailable }
        let listing = try checked(["listlocalsnapshots", "/"])
        var names: [String] = []
        for line in listing.split(whereSeparator: \.isNewline) {
            let name = line.trimmingCharacters(in: .whitespaces)
            guard name.hasPrefix("com.apple.TimeMachine.") else { continue }
            guard name.wholeMatch(of: /com\.apple\.TimeMachine\.[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}\.local/) != nil else {
                throw Problem.unavailable
            }
            names.append(name)
        }
        return Review(snapshots: names.sorted(), free: readFree())
    }

    /// Called only after the second, local, destructive confirmation. Never
    /// repeat a mutation on an error, even if a subsequent read fails.
    func clean(_ goal: Goal, confirmed: Review) throws -> Review {
        let current = try review()
        guard !current.snapshots.isEmpty, current.snapshots == confirmed.snapshots else { throw Problem.changed }
        _ = try checked(goal.arguments)
        do { return try review() } catch { throw Problem.unavailableAfterCleanup }
    }
}
