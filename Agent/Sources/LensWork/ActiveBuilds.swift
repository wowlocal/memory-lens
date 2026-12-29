import LensWire

/// Recognize a build or test *invocation*. Never infer one from a compiler,
/// an idle daemon, a folder left on disk or the name of the shell that ran it.
enum ActiveBuilds {
    /// Only a fixed label survives this call. Targets, arguments and environment
    /// variables can contain private information.
    static func tool(_ facts: ProcessFacts) -> String? {
        guard let command = facts.arguments.first, let executable = command.split(separator: "/").last else { return nil }
        var args = facts.arguments.dropFirst()
        var driver = executable
        if executable == "node", let script = args.first?.split(separator: "/").last {
            switch script {
            case "npm", "npm-cli.js": driver = "npm"
            case "pnpm", "pnpm.cjs": driver = "pnpm"
            case "yarn", "yarn.js": driver = "yarn"
            default: return nil
            }
            args = args.dropFirst()
        }
        switch driver {
        case "cargo", "cargo-nextest", "swift", "swift-build", "swift-test", "xcodebuild",
             "cmake", "ninja", "make", "gmake", "go", "java", "gradle", "gradlew",
             "npm", "pnpm", "yarn", "bun": break
        default: return nil
        }
        guard !args.contains(where: { ["--version", "--help", "-h", "--dry-run"].contains($0) }) else { return nil }
        switch driver {
        case "npm", "pnpm", "yarn", "bun":
            let action = args.first == "run" || args.first == "run-script" ? args.dropFirst().first : args.first
            if action == "test" { return "\(driver) test" }
            if action == "build", driver != "npm" || args.first != "build" { return "\(driver) build" }
        case "swift", "swift-build", "swift-test":
            guard !args.contains(where: { ["--show-bin-path", "--print-manifest-job-graph", "--list-tests"].contains($0) }) else { return nil }
            if executable == "swift-build" || args.first == "build" { return "swift build" }
            if executable == "swift-test" || args.first == "test" {
                guard args.first != "list", !args.starts(with: ["test", "list"]) else { return nil }
                return "swift test"
            }
        case "cargo", "cargo-nextest":
            let words = args.drop { $0.hasPrefix("+") || $0 == "-q" || $0 == "-v" || $0 == "--locked" }
            if executable == "cargo-nextest" || words.first == "nextest" {
                let action = words.first == "nextest" ? words.dropFirst().first : words.first
                return action == "run" ? "cargo nextest" : nil
            }
            switch words.first {
            case "build", "b": return "cargo build"
            case "test", "t": return "cargo test"
            case "check", "c": return "cargo check"
            case "clippy": return "cargo clippy"
            default: break
            }
        case "xcodebuild":
            let queries = ["-version", "-help", "-list", "-showBuildSettings", "-showdestinations",
                           "-showsdks", "-showTestPlans", "-resolvePackageDependencies", "-exportArchive"]
            guard !args.contains(where: queries.contains) else { return nil }
            if args.contains("test") || args.contains("test-without-building") { return "xcodebuild test" }
            if args.contains(where: { ["build", "build-for-testing", "archive", "analyze", "-scheme", "-project", "-workspace"].contains($0) }) {
                return "xcodebuild"
            }
        case "java", "gradle", "gradlew":
            var tasks = args
            if executable == "java" {
                guard let main = args.firstIndex(where: { $0 == "org.gradle.wrapper.GradleWrapperMain" || $0 == "org.gradle.launcher.GradleMain" }) else { return nil }
                tasks = args.suffix(from: main + 1)
            }
            for arg in tasks where !arg.hasPrefix("-") {
                guard let name = arg.split(separator: ":").last else { continue }
                if ["assemble", "bundle", "build", "check", "compile", "test", "lint", "connected"].contains(where: { name.hasPrefix($0) }) {
                    return "Gradle"
                }
            }
        case "go":
            if args.first == "build" { return "go build" }
            if args.first == "test" { return "go test" }
        case "cmake": return args.contains("--build") ? "cmake" : nil
        case "ninja": return args.contains("-t") || args.contains("-n") ? nil : "ninja"
        case "make", "gmake":
            if !args.contains("-n"), args.isEmpty || args.contains(where: { ["all", "build", "test", "check", "release", "debug"].contains($0) }) {
                return "make"
            }
        default: break
        }
        return nil
    }

    /// One row for a whole invocation, even when a test driver invokes a build
    /// driver of its own. A command lease is stronger evidence for that same tree.
    static func observed(_ tools: [Int32: String], entries: [Int32: ProcessEntry], claims: [Claim],
                         owner: (Int32) -> Int?, folder: (Int32) -> String?, project: (String) -> String?) -> [WorkReport.ActiveBuild] {
        guard !tools.isEmpty else { return [] }
        let leased = Set(claims.filter {
            $0.state == .held && $0.isCommand && $0.resources.contains { $0.kind == .build }
        }.map(\.owner))
        var result: [WorkReport.ActiveBuild] = []
        for (pid, tool) in tools {
            guard let entry = entries[pid], pid > 1, !leased.contains(entry.key) else { continue }
            var next = entry.parent, hops = 0, launcher = "", nested = false
            while next > 1, hops < 64, let ancestor = entries[next] {
                guard ancestor.key.started <= entry.key.started else { break }
                if tools[next] != nil || leased.contains(ancestor.key) { nested = true; break }
                if launcher.isEmpty {
                    switch ancestor.name {
                    case "rex", "Rex Server": launcher = "Rex"
                    case "sshd", "sshd-session": launcher = "SSH"
                    default: break
                    }
                }
                hops += 1
                next = ancestor.parent
            }
            guard !nested else { continue }
            let cwd = folder(pid)
            var label = cwd.flatMap(project) ?? ""
            if let cwd, cwd.includes("/.local/share/mojo-offload/jobs/") && (cwd.hasSuffix("/source") || cwd.includes("/source/")) {
                launcher = "Mojo"
                if label == "source" { label = "" }
            }
            result.append(.init(root: entry.key, tool: tool, project: label, launcher: launcher, session: owner(pid)))
        }
        return result.sorted { ($0.root.started, $0.root.pid) < ($1.root.started, $1.root.pid) }
    }
}
