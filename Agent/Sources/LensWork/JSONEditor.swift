/// Changes one place in a JSON file that belongs to somebody else and leaves every other byte as it
/// was: the order, the spaces and the numbers.
struct JSONEditor {
    private(set) var bytes: [UInt8]

    /// Nil when the text is not one JSON object. An empty file counts as an empty object.
    init?(_ bytes: [UInt8]) {
        self.bytes = bytes.allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains($0) } ? Array("{}\n".utf8) : bytes
        guard case .object? = JSONText(parsing: self.bytes) else { return nil }
    }

    /// Adds an element to the list at a path of keys. Whatever is missing on the way is made. False
    /// when something else than objects and a list is in the way.
    mutating func append(_ element: String, to path: [String]) -> Bool {
        var place = root, rest = path[...]
        while let key = rest.first, let next = members(place)?.last(where: { $0.key == key }) {
            place = next.value
            rest = rest.dropFirst()
        }
        guard let inside = children(place), bytes[place.lowerBound] == (rest.isEmpty ? 0x5B : 0x7B) else { return false }
        var text = element
        if !rest.isEmpty {
            text = "[" + text + "]"
            for key in rest.dropFirst().reversed() { text = "{\(JSONText.text(key).encoded): \(text)}" }
            text = "\(JSONText.text(rest.first!).encoded): \(text)"
        }
        if let last = inside.last {
            // Under the last one, as far to the right as that.
            let lead = bytes[..<last.lowerBound].reversed().prefix { $0 == 0x20 || $0 == 0x09 }, start = last.lowerBound - lead.count
            let isOnItsLine = start > 0 && bytes[start - 1] == 0x0A
            bytes.insert(contentsOf: Array(",".utf8) + (isOnItsLine ? [0x0A] + lead.reversed() : [0x20]) + Array(text.utf8), at: last.upperBound)
        } else {
            bytes.replaceSubrange(place.lowerBound + 1..<place.upperBound - 1, with: Array(text.utf8))
        }
        return true
    }

    /// Removes elements of the list at a path, and then the lists and objects this leaves empty.
    mutating func remove(from path: [String], where isGone: (JSONText) -> Bool) {
        while let list = find(path), bytes[list.lowerBound] == 0x5B, let items = children(list),
              let index = items.firstIndex(where: { JSONText(parsing: Array(bytes[$0])).map(isGone) == true }) {
            cut(index, of: items, in: list)
            guard items.count == 1 else { continue }
            for count in stride(from: path.count, to: 0, by: -1) {
                guard let parent = find(Array(path.prefix(count - 1))), let members = members(parent), let index = members.lastIndex(where: { $0.key == path[count - 1] }),
                      children(members[index].value)?.isEmpty == true else { break }
                cut(index, of: members.map(\.whole), in: parent)
            }
        }
    }

    // MARK: Places

    private var root: Range<Int> {
        var reader = JSONReader(bytes: bytes)
        reader.skipSpace()
        let start = reader.position
        _ = reader.value(depth: 0)
        return start..<reader.position
    }

    private func find(_ path: [String]) -> Range<Int>? {
        path.reduce(root) { place, key in place.flatMap { members($0)?.last { $0.key == key }?.value } }
    }

    private func members(_ place: Range<Int>) -> [(key: String, whole: Range<Int>, value: Range<Int>)]? {
        guard bytes[place.lowerBound] == 0x7B else { return nil }
        var reader = JSONReader(bytes: bytes), result: [(key: String, whole: Range<Int>, value: Range<Int>)] = []
        reader.position = place.lowerBound + 1
        while true {
            reader.skipSpace()
            let start = reader.position
            guard bytes[start] == 0x22, case let .text(key)? = reader.value(depth: 0) else { return result }
            reader.skipSpace()
            reader.position += 1  // the colon
            reader.skipSpace()
            let value = reader.position
            guard reader.value(depth: 0) != nil else { return nil }
            result.append((key, start..<reader.position, value..<reader.position))
            reader.skipSpace()
            guard bytes[reader.position] == 0x2C else { return result }
            reader.position += 1
        }
    }

    private func children(_ place: Range<Int>) -> [Range<Int>]? {
        if let members = members(place) { return members.map(\.whole) }
        guard bytes[place.lowerBound] == 0x5B else { return nil }
        var reader = JSONReader(bytes: bytes), result: [Range<Int>] = []
        reader.position = place.lowerBound + 1
        while true {
            reader.skipSpace()
            let start = reader.position
            guard bytes[start] != 0x5D, reader.value(depth: 0) != nil else { return result }
            result.append(start..<reader.position)
            reader.skipSpace()
            guard bytes[reader.position] == 0x2C else { return result }
            reader.position += 1
        }
    }

    private mutating func cut(_ index: Int, of items: [Range<Int>], in place: Range<Int>) {
        if index > 0 {
            bytes.removeSubrange(items[index - 1].upperBound..<items[index].upperBound)
        } else if items.count > 1 {
            bytes.removeSubrange(items[0].lowerBound..<items[1].lowerBound)
        } else {
            bytes.removeSubrange(place.lowerBound + 1..<place.upperBound - 1)
        }
    }
}
