import LensSampling

/// The patterns of one `.gitignore`, as git reads them.
struct IgnoreRules {
    struct Pattern {
        var isNegated = false
        var onlyFolders = false
        /// Holds for the path from the folder of the file, not for a name at any depth.
        var isAnchored = false
        var segments: [ArraySlice<UInt8>] = []
    }

    /// Number of path components above the names these rules look at.
    let depth: Int
    let patterns: [Pattern]
    /// Tools put `*` into the folders they make, so that nobody commits them.
    var ignoresEverything: Bool { patterns.contains { !$0.isNegated && !$0.isAnchored && $0.segments == [[42]] } && !patterns.contains(where: \.isNegated) }

    init(_ bytes: [UInt8], depth: Int) {
        self.depth = depth
        let text = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? bytes.dropFirst(3) : bytes[...]
        patterns = text.split(separator: 10).prefix(5000).compactMap(Self.parse)
    }

    private static func parse(_ line: ArraySlice<UInt8>) -> Pattern? {
        var line = line, pattern = Pattern()
        if line.last == 13 { line.removeLast() }
        // Spaces at the end count only after a backslash.
        while line.last == 32, line.dropLast().last != 92 { line.removeLast() }
        guard let first = line.first, first != 35 else { return nil }
        if first == 33 {
            pattern.isNegated = true
            line.removeFirst()
        }
        if line.last == 47 {
            pattern.onlyFolders = true
            line.removeLast()
        }
        pattern.isAnchored = line.contains(47)
        pattern.segments = line.split(separator: 47)
        return pattern.segments.isEmpty ? nil : pattern
    }

    /// What the last matching pattern says about a path, given by all its components. Nil when
    /// none matches.
    func verdict(_ path: [ArraySlice<UInt8>], isFolder: Bool) -> Bool? {
        guard path.count > depth, let name = path.last else { return nil }
        for pattern in patterns.reversed() where isFolder || !pattern.onlyFolders {
            if pattern.isAnchored ? Self.matches(pattern.segments, path[depth...]) : Self.matches(pattern.segments[0], name) { return !pattern.isNegated }
        }
        return nil
    }

    /// `**` stands for any number of folders, at the end for at least one name.
    private static func matches(_ pattern: [ArraySlice<UInt8>], _ path: ArraySlice<ArraySlice<UInt8>>) -> Bool {
        let any: ArraySlice<UInt8> = [42, 42]
        var place = 0, position = path.startIndex, retry: (place: Int, position: Int)?
        while position < path.endIndex {
            if place < pattern.count, pattern[place] == any {
                if place == pattern.count - 1 { return true }
                retry = (place + 1, position)
                place += 1
            } else if place < pattern.count, matches(pattern[place], path[position]) {
                place += 1
                position += 1
            } else if let last = retry {
                retry = (last.place, last.position + 1)
                (place, position) = (last.place, last.position + 1)
            } else {
                return false
            }
        }
        return place == pattern.count
    }

    /// `*`, `?` and `[a-z]` within one name. Only the last `*` is tried again, which is enough
    /// and keeps a hostile pattern from taking for ever.
    static func matches(_ pattern: ArraySlice<UInt8>, _ name: ArraySlice<UInt8>) -> Bool {
        var place = pattern.startIndex, position = name.startIndex, retry: (place: Int, position: Int)?
        while position < name.endIndex {
            if place < pattern.endIndex, pattern[place] == 42 {
                place += 1
                retry = (place, position)
            } else if place < pattern.endIndex, let next = step(pattern, place, name[position]) {
                place = next
                position += 1
            } else if let last = retry {
                retry = (last.place, last.position + 1)
                (place, position) = (last.place, last.position + 1)
            } else {
                return false
            }
        }
        return pattern[place...].allSatisfy { $0 == 42 }
    }

    /// The place after the one that matched the byte, or nil.
    private static func step(_ pattern: ArraySlice<UInt8>, _ place: Int, _ byte: UInt8) -> Int? {
        switch pattern[place] {
        case 63: return place + 1
        case 92 where place + 1 < pattern.endIndex: return fold(pattern[place + 1]) == fold(byte) ? place + 2 : nil
        case 91:
            var cursor = place + 1
            let isNegated = cursor < pattern.endIndex && (pattern[cursor] == 33 || pattern[cursor] == 94)
            if isNegated { cursor += 1 }
            let start = cursor
            var isInside = false
            while cursor < pattern.endIndex, pattern[cursor] != 93 || cursor == start {
                if pattern[cursor] == 92, cursor + 1 < pattern.endIndex { cursor += 1 }
                let low = pattern[cursor]
                var high = low
                if cursor + 2 < pattern.endIndex, pattern[cursor + 1] == 45, pattern[cursor + 2] != 93 {
                    high = pattern[cursor + 2]
                    cursor += 2
                }
                if low <= high, (low...high).contains(byte) || (fold(low)...max(fold(low), fold(high))).contains(fold(byte)) { isInside = true }
                cursor += 1
            }
            guard cursor < pattern.endIndex else { return nil }  // not closed: git takes such a pattern for a mistake
            return isInside != isNegated ? cursor + 1 : nil
        default: return fold(pattern[place]) == fold(byte) ? place + 1 : nil
        }
    }

    /// Git ignores case where the disk does.
    private static func fold(_ byte: UInt8) -> UInt8 {
        #if canImport(Darwin)
        (65...90).contains(byte) ? byte + 32 : byte
        #else
        byte
        #endif
    }
}

/// What git ignores at some place of a repository.
struct Repository {
    /// From the farthest rules to the nearest, which count most.
    private var rules: [IgnoreRules] = []
    /// The place itself is ignored, and so is everything in it.
    private(set) var ignoresEverything = false

    /// A repository that starts in a folder.
    init(at path: String) {
        let depth = path.utf8.split(separator: 47).count
        let own = SmallFile.read(path + "/.gitignore").map { IgnoreRules($0, depth: depth) }
        // A home folder kept in git ignores all but a few files. That says nothing about the rest.
        guard own?.ignoresEverything != true else { return }
        let home = getenv("HOME").map { String(cString: $0) }
        for file in [home.map { $0 + "/.config/git/ignore" }, path + "/.git/info/exclude"] {
            if let file, let bytes = SmallFile.read(file) { rules.append(IgnoreRules(bytes, depth: depth)) }
        }
        if let own { rules.append(own) }
    }

    /// The rules that hold inside a folder, wherever it is. Nil outside of repositories.
    init?(around path: String) {
        let parts = path.utf8.split(separator: 47).map(Array.init)
        func folder(_ count: Int) -> String { "/" + parts.prefix(count).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/") }
        guard let top = (0...parts.count).last(where: { SmallFile.exists((folder($0) == "/" ? "" : folder($0)) + "/.git") }) else { return nil }
        self.init(at: folder(top))
        for count in parts.indices.dropFirst(top).map({ $0 + 1 }) where !ignoresEverything {
            enter(parts.prefix(count).map { $0[...] }, path: folder(count), hasRules: true)
        }
    }

    func ignores(_ path: [ArraySlice<UInt8>], isFolder: Bool) -> Bool {
        if ignoresEverything { return true }
        for file in rules.reversed() { if let verdict = file.verdict(path, isFolder: isFolder) { return verdict } }
        return false
    }

    /// Goes into a folder and takes its own rules along. True when git ignores the folder.
    @discardableResult
    mutating func enter(_ parts: [ArraySlice<UInt8>], path: String, hasRules: Bool) -> Bool {
        if ignores(parts, isFolder: true) {
            ignoresEverything = true
        } else if hasRules, let bytes = SmallFile.read(path + "/.gitignore") {
            let own = IgnoreRules(bytes, depth: parts.count)
            ignoresEverything = own.ignoresEverything
            rules.append(own)
        }
        return ignoresEverything
    }
}

enum SmallFile {
    /// The start of a plain file. Nil for anything that could keep the reader waiting.
    static func read(_ path: String, limit: Int = 256 * 1024) -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var bytes = [UInt8](repeating: 0, count: min(limit, max(0, Int(info.st_size)))), offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { readBytes(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            guard count > 0 else { break }
            offset += count
        }
        return Array(bytes.prefix(offset))
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}
