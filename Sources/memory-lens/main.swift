import Foundation
import LensDisk
import LensWork

// The disk command is shared with the agent and reads its own options.
if CommandLine.arguments.dropFirst().first == "disk" { exit(DiskCommand.run(Array(CommandLine.arguments.dropFirst(2)), users: WorkCommand.builders)) }

// So are the commands about coding agents.
if let name = CommandLine.arguments.dropFirst().first, WorkCommand.names.contains(name) {
    // The CLI lies inside of the app, which knows its version.
    let app = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    exit(WorkCommand.run(Array(CommandLine.arguments.dropFirst()), isApp: true, version: app?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"))
}

do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    exit(try CLI(options: options).run())
} catch let error as UsageError {
    FileHandle.standardError.write(Data("memory-lens: \(error)\n".utf8))
    exit(ExitCode.usage)
} catch {
    FileHandle.standardError.write(Data("memory-lens: \(error.localizedDescription)\n".utf8))
    exit(ExitCode.failure)
}
