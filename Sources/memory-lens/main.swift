import Foundation
import LensDisk
import LensWork

// The disk command is shared with the agent and reads its own options.
if CommandLine.arguments.dropFirst().first == "disk" { exit(DiskCommand.run(Array(CommandLine.arguments.dropFirst(2)), users: WorkCommand.builders)) }

// So are the commands about coding agents.
if let name = CommandLine.arguments.dropFirst().first, WorkCommand.names.contains(name) {
    exit(WorkCommand.run(Array(CommandLine.arguments.dropFirst()), isApp: true, version: AppLocator.version))
}

do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    exit(try CLI(options: options).run())
} catch let error as UsageError {
    FileHandle.standardError.write(Data("tyto: \(error)\n".utf8))
    exit(ExitCode.usage)
} catch {
    FileHandle.standardError.write(Data("tyto: \(error.localizedDescription)\n".utf8))
    exit(ExitCode.failure)
}
