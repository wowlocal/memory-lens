#if os(macOS)
import Foundation
import LensSampling

/// The kernel reader in the terms of the app. The agent uses the same one.
package enum NativeProcessReader {
    package static func read() -> [ProcessRecord] {
        KernelProcesses.read().map {
            ProcessRecord(pid: $0.pid, parent: $0.parent, path: $0.path, name: $0.name,
                          footprint: $0.footprint, compressed: $0.compressed)
        }
    }

    package static func executablePath(for pid: Int32) -> String? { KernelProcesses.executablePath(for: pid) }
}

/// `top` carries the `system-task-ports.read` entitlement, so it sees root daemons that an
/// unprivileged app cannot. It costs 0.2–0.9 s of system time per run, so it runs rarely and
/// only fills in processes the native reader could not measure.
package enum PrivilegedReader {
    package typealias Values = TopText.Memory

    package static func read() throws -> [Int32: Values] { TopText.parse(try output(of: "/usr/bin/top", TopText.arguments)) }

    /// CPU times of all processes, also of those that belong to other users. About 30 ms.
    package static func cpuTimes() throws -> String { try output(of: PsText.path, PsText.arguments) }

    private static func output(of program: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SamplingError.commandFailed((program as NSString).lastPathComponent, process.terminationStatus)
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// CPU seconds all finished helper programs have used so far.
    package static func timeSpent() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_CHILDREN, &usage)
        func seconds(_ time: timeval) -> TimeInterval { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    package static func parse(_ output: String) -> [Int32: Values] { TopText.parse(output) }
    package static func bytes(_ field: Substring) -> UInt64? { TopText.bytes(field) }
}

/// Combines fresh native samples with the last privileged sample.
/// Confined to the monitor's sampling queue.
package final class ProcessSampler: @unchecked Sendable {
    package init() {}
    package private(set) var privilegedError: String?
    private var pathCache: [String: ProcessSnapshot.PathClass] = [:]
    private let host = HostSampler()
    package var hasGraphicsRates: Bool { host.hasGraphicsRates }

    package func updatePrivileged(_ result: Result<[Int32: PrivilegedReader.Values], any Error>) {
        switch result {
        case let .success(values):
            host.helpers.otherUsers = values
            privilegedError = nil
        case let .failure(error):
            privilegedError = error.localizedDescription
        }
    }

    /// Nil means this was the baseline. Do not spend a process walk on it.
    package func graphicsSample() -> [Int32: UInt64]? {
        let rates = host.graphicsLoads()
        return host.hasGraphicsRates ? rates : nil
    }

    /// Without `everything`, sleeping processes keep their last reading for up to ten samples.
    package func sample(everything: Bool = true, graphics: [Int32: UInt64] = [:], withOthers: Bool = false, accountCPU: Bool = false) throws -> ProcessSnapshot {
        if pathCache.count > 20_000 { pathCache.removeAll(keepingCapacity: true) }
        if withOthers, let times = try? PrivilegedReader.cpuTimes() { host.updateOthers(times) } else { host.forgetOthers() }
        var snapshot = try ProcessSnapshot.build(
            host.processes(everything: everything, accountCPU: accountCPU).map { ProcessRecord($0, graphics: graphics[$0.pid]) }, pathCache: &pathCache)
        snapshot.attribution = host.attribution
        return snapshot
    }

    package static func merge(_ records: [ProcessRecord], privileged: [Int32: PrivilegedReader.Values]) -> [ProcessRecord] {
        guard !privileged.isEmpty else { return records }
        var records = records
        for index in records.indices where records[index].compressed == nil {
            guard let values = privileged[records[index].pid] else { continue }
            records[index].compressed = values.compressed
            if records[index].footprint == nil { records[index].footprint = values.footprint }
        }
        return records
    }
}
#endif
