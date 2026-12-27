import LensSampling

/// `disk` of `memory-lens` and `memory-lens-agent`: the same words and output on every system.
public enum DiskCommand {
    public static let usage = """
    disk [PATH]     What takes space in a folder (default: the home folder), largest first.
                    The first call scans the disk; later calls for folders inside it answer from
                    that scan at once. Deletes nothing.

      -n, --limit N     Items per folder (default 20)
      -d, --depth N     Levels to show (default 1, at most 5)
      -r, --refresh     Bring the last scan up to date. On macOS only folders that changed are read
      --full            Scan everything again
      --threads N       Threads to scan with (default \(DiskScanner.defaultThreads) here)
      --max-age MIN     Scan again if the last scan is older (default 1440)
      --json            One JSON object: path, bytes, files, scannedAt, ageSeconds, unreadableFolders,
                        isPartial, omitted, omittedBytes, items [{name, type, bytes, files, items}]
    """

    public static func run(_ arguments: [String]) -> Int32 {
        var path = getenv("HOME").map { String(cString: $0) } ?? "/"
        var limit = 20, depth = 1, threads = DiskScanner.defaultThreads, maximumAge: UInt64 = 1440, isJSON = false, refresh = false, isFull = false
        var rest = arguments[...]
        func fail(_ text: String) -> Int32 {
            fputs("disk: \(text)\n", stderr)
            return 2
        }
        while let argument = rest.popFirst() {
            switch argument {
            case "--json": isJSON = true
            case "-r", "--refresh": refresh = true
            case "--full": (refresh, isFull) = (true, true)
            case "-h", "--help":
                print(usage)
                return 0
            case "-n", "--limit", "-d", "--depth", "--max-age", "--threads":
                guard let value = rest.popFirst().flatMap({ Int($0) }), value >= 0 else { return fail("\(argument) needs a number") }
                switch argument {
                case "-n", "--limit": limit = max(1, value)
                case "-d", "--depth": depth = min(5, max(1, value))
                case "--threads": threads = min(32, max(1, value))
                default: maximumAge = UInt64(value)
                }
            default:
                guard !argument.hasPrefix("-") else { return fail("unknown option \(argument)") }
                path = argument
            }
        }
        guard let resolved = realpath(path, nil) else { return fail("no such folder: \(path)") }
        path = String(cString: resolved)
        free(resolved)

        let cache = DiskCache()
        if !refresh, let tree = cache?.load(covering: path), Clock.now() <= tree.scannedAt + maximumAge * 60,
           let report = DiskReport(tree, path: path, limit: limit, depth: depth) {
            print(isJSON ? json(report) : text(report))
            return 0
        }
        if !isFull, let tree = cache?.updated(covering: path, threads: threads), let report = DiskReport(tree, path: path, limit: limit, depth: depth) {
            print(isJSON ? json(report) : text(report))
            return 0
        }
        guard let scanner = DiskScanner(path) else { return fail("not a readable folder: \(path)") }
        guard let tree = scanner.run(threads: threads), let report = DiskReport(tree, path: path, limit: limit, depth: depth) else { return fail("scan failed") }
        cache?.save(tree)
        print(isJSON ? json(report) : text(report))
        return 0
    }

    // MARK: Output

    static let partialNote = "Private folders (Desktop, Documents, Downloads, app containers and media) were passed over. Give the terminal Full Disk Access, or name such a folder."

    static func size(_ bytes: UInt64) -> String {
        for (scale, unit) in [(1 << 40, "TiB"), (1 << 30, "GiB"), (1 << 20, "MiB"), (1 << 10, "KiB")] as [(UInt64, String)] where bytes >= scale {
            let tenths = (bytes * 10 + scale / 2) / scale
            return "\(tenths / 10).\(tenths % 10) \(unit)"
        }
        return "\(bytes) B"
    }

    private static func pad(_ text: String, _ width: Int) -> String { String(repeating: " ", count: max(0, width - text.count)) + text }

    static func text(_ report: DiskReport) -> String {
        let age = Clock.now() - min(Clock.now(), report.scannedAt)
        var lines = ["\(report.path): \(size(report.allocated)) in \(report.files) files, scanned \(age < 60 ? "just now" : "\(age / 60) min ago")"]
        func add(_ items: [DiskReport.Item], _ indent: Int) {
            for item in items {
                let share = report.allocated > 0 ? item.allocated * 1000 / report.allocated : 0
                lines.append("\(pad(size(item.allocated), 11)) \(pad("\(share / 10).\(share % 10)%", 7))  \(String(repeating: "  ", count: indent))\(clean(item.name))\(item.isFolder ? "/" : "")")
                add(item.items, indent + 1)
            }
        }
        add(report.items, 0)
        if report.omittedBytes > 0 { lines.append("\(pad(size(report.omittedBytes), 11))          everything else") }
        if report.unreadable > 0 { lines.append("\(report.unreadable) folders could not be read") }
        if report.isPartial { lines.append(partialNote) }
        return lines.joined(separator: "\n")
    }

    /// File names may hold anything, including terminal commands.
    private static func clean(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { $0.value < 0x20 || (0x7F..<0xA0).contains($0.value) ? "?" : $0 }))
    }

    static func json(_ report: DiskReport) -> String {
        func quote(_ text: String) -> String {
            var result = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": result += "\\\""
                case "\\": result += "\\\\"
                case _ where scalar.value < 0x20 || (0x7F..<0xA0).contains(scalar.value):
                    let digits = String(scalar.value, radix: 16)
                    result += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
                default: result.unicodeScalars.append(scalar)
                }
            }
            return result + "\""
        }
        func list(_ items: [DiskReport.Item]) -> String {
            "[" + items.map { item in
                var fields = "\"name\":\(quote(item.name)),\"type\":\"\(item.isFolder ? "folder" : "file")\",\"bytes\":\(item.allocated)"
                if item.isFolder { fields += ",\"files\":\(item.files)" }
                if !item.items.isEmpty { fields += ",\"items\":\(list(item.items))" }
                return "{\(fields)}"
            }.joined(separator: ",") + "]"
        }
        let age = Clock.now() - min(Clock.now(), report.scannedAt)
        return "{\"path\":\(quote(report.path)),\"bytes\":\(report.allocated),\"files\":\(report.files),\"scannedAt\":\(report.scannedAt),\"ageSeconds\":\(age),\"unreadableFolders\":\(report.unreadable),\"isPartial\":\(report.isPartial),\"omitted\":\(report.omitted),\"omittedBytes\":\(report.omittedBytes),\"items\":\(list(report.items))}"
    }
}
