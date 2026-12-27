import CoreGraphics
import LensWire

/// One rectangle of the map of a folder.
package struct TreemapTile: Sendable {
    package var title: String
    package var path: String
    package var bytes: UInt64
    package var isFolder: Bool
    package var kind: DiskKind
    /// Row of the list next to the map.
    package var row: Int?
    package var frame = CGRect.zero
    package var level = 0
    package var hasInside = false
    /// The folder a gathered rest belongs to.
    var owner = ""
    /// The same for the same thing after its size changed.
    package var identity: String { path.isEmpty ? owner + "/…" : path }
    /// A rectangle gathering small entries has no single path to put on the clipboard.
    package var copyPath: String? { path.isEmpty ? nil : path }

    /// Height of the line above the parts of a folder.
    package static let header: CGFloat = 24

    /// A folder's contents as areas. Big folders show what is inside them; those parts come
    /// after their folder.
    package static func tiles(of folder: DiskReply.Folder, kinds: [DiskKind], in area: CGRect) -> [TreemapTile] {
        guard area.width > 1, area.height > 1 else { return [] }
        var tiles: [TreemapTile] = []
        // What is too small to see or hit is gathered into one tile.
        let smallest = folder.allocated / 1500
        var outer: [TreemapTile] = [], rest = folder.omittedBytes
        for (row, item) in folder.items.enumerated() where item.allocated > 0 {
            guard item.allocated >= smallest, outer.count < 160 else {
                rest += item.allocated
                continue
            }
            outer.append(TreemapTile(title: folder.shortName(of: item), path: folder.path(of: item), bytes: item.allocated, isFolder: item.isFolder,
                              kind: kinds.indices.contains(row) ? kinds[row] : .other, row: row))
        }
        if rest > 0 { outer.append(TreemapTile(title: "Остальное", path: "", bytes: rest, isFolder: false, kind: .other, row: nil)) }
        outer.sort { $0.bytes > $1.bytes }
        for (tile, frame) in zip(outer, squarify(outer.map { Double($0.bytes) }, in: area)) {
            var tile = tile
            tile.frame = frame
            let inside = tile.row.map { folder.items[$0].inside } ?? []
            let inner = CGRect(x: frame.minX + 4, y: frame.minY + header, width: frame.width - 8, height: frame.height - header - 4)
            tile.hasInside = !inside.isEmpty && inner.width > 90 && inner.height > 60
            tiles.append(tile)
            guard tile.hasInside else { continue }
            var parts = inside.filter { $0.allocated * 200 >= tile.bytes }.map { part in
                TreemapTile(title: part.name, path: "\(tile.path)/\(part.name)", bytes: part.allocated, isFolder: part.isFolder,
                     kind: DiskKind.of(part, at: "\(tile.path)/\(part.name)"), row: tile.row, level: 1)
            }
            let left = tile.bytes - min(tile.bytes, parts.reduce(0) { $0 + $1.bytes })
            if left * 200 >= tile.bytes { parts.append(TreemapTile(title: "Остальное", path: "", bytes: left, isFolder: false, kind: tile.kind, row: tile.row, level: 1, owner: tile.path)) }
            parts.sort { $0.bytes > $1.bytes }
            for (part, frame) in zip(parts, squarify(parts.map { Double($0.bytes) }, in: inner)) {
                var part = part
                part.frame = frame
                if part.kind == .other || part.kind == .system { part.kind = tile.kind }
                tiles.append(part)
            }
        }
        return tiles
    }

    /// Fills the rectangle row by row and keeps the tiles close to squares, after Bruls, Huizing
    /// and van Wijk. `sizes` must fall.
    package static func squarify(_ sizes: [Double], in area: CGRect) -> [CGRect] {
        let total = sizes.reduce(0, +)
        guard total > 0, area.width > 0, area.height > 0 else { return sizes.map { _ in .zero } }
        let scale = area.width * area.height / total
        var result: [CGRect] = [], left = area, start = 0
        func worst(_ sum: Double, _ smallest: Double, _ largest: Double, _ side: Double) -> Double {
            max(side * side * largest / (sum * sum), sum * sum / (side * side * smallest))
        }
        while start < sizes.count {
            let side = Double(min(left.width, left.height))
            guard side > 0 else {
                result += sizes[start...].map { _ in .zero }
                break
            }
            let first = sizes[start] * scale
            var end = start + 1, sum = first
            while end < sizes.count {
                let next = sizes[end] * scale
                guard next > 0, worst(sum + next, next, first, side) <= worst(sum, sizes[end - 1] * scale, first, side) else { break }
                sum += next
                end += 1
            }
            let thickness = sum / side
            var offset = 0.0
            for index in start..<end {
                let length = sizes[index] * scale / thickness
                result.append(left.width >= left.height
                    ? CGRect(x: left.minX, y: left.minY + offset, width: thickness, height: length)
                    : CGRect(x: left.minX + offset, y: left.minY, width: length, height: thickness))
                offset += length
            }
            if left.width >= left.height {
                left = CGRect(x: left.minX + thickness, y: left.minY, width: max(0, left.width - thickness), height: left.height)
            } else {
                left = CGRect(x: left.minX, y: left.minY + thickness, width: left.width, height: max(0, left.height - thickness))
            }
            start = end
        }
        return result
    }
}
