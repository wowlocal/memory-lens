import Foundation
import LensDisk

// The disk command is shared with the agent and reads its own options.
if CommandLine.arguments.dropFirst().first == "disk" { exit(DiskCommand.run(Array(CommandLine.arguments.dropFirst(2)))) }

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
