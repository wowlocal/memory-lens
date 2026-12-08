import Foundation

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
