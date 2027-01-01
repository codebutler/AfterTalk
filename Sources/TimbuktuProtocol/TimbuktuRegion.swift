/// A QuickDraw region as horizontal runs of pixels, in the coordinates it was sent in.
///
/// A region that isn't a rectangle comes as scan lines of X coordinates at which the line changes between outside
/// and inside, and each line lists only the changes from the line above (*Inside Macintosh: Imaging With
/// QuickDraw*, Ch. 2, "Regions"). Here every band of equal rows has all its edges, so that any row can be looked
/// up by itself. Timbuktu sends regions in `0x08` (clipping region), `0x09` (visible region) and `0x4A...0x4E`
/// (drawing).
struct TimbuktuRegion {
    /// Rows `top..<bottom`, whose runs are `edges[first] ..< edges[first + 1]` and so on, up to `end`.
    private struct Band {
        let top: Int
        let bottom: Int
        let first: Int
        let end: Int
    }

    /// Edges of all bands together. A region of 64 KB can describe far more, but no picture on a screen does.
    private static let maxEdges = 1_048_576

    private var bands: [Band] = []
    private var edges: [Int32] = []

    /// - Parameters:
    ///   - rows: The scan lines as sent, each with its Y and its changed X coordinates.
    ///   - bottom: The lower edge of the region's bounds, where the last band ends.
    ///   - charge: Called with the amount of work before it is done. May throw to refuse it.
    init(rows: [(y: Int, xs: [Int])], bottom: Int, charge: (Int) throws -> Void) throws {
        var active: [Int] = []
        for (index, row) in rows.enumerated() {
            try charge((row.xs.count + 1) * (active.count + row.xs.count + 1))
            for x in row.xs {
                if let existing = active.firstIndex(of: x) {
                    active.remove(at: existing)
                } else {
                    active.append(x)
                }
            }
            active.sort()
            let top = max(row.y, bands.last?.bottom ?? row.y)
            let next = index + 1 < rows.count ? rows[index + 1].y : bottom
            guard top < next else { continue }
            guard edges.count + active.count <= Self.maxEdges else {
                throw TimbuktuError.qdpDecodeFailed("Oversized region")
            }
            bands.append(Band(top: top, bottom: next, first: edges.count, end: edges.count + active.count))
            edges += active.map { Int32(clamping: $0) }
        }
    }

    /// The rows from the first to the last one that the region may cover.
    var rows: Range<Int> {
        guard let first = bands.first, let last = bands.last else { return 0..<0 }
        return first.top..<last.bottom
    }

    /// The runs inside the region on row `y`, from left to right.
    func spans(onRow y: Int) -> [Range<Int>] {
        guard let index = bandIndex(at: y) else { return [] }
        return spans(of: bands[index])
    }

    /// The runs of the region's outline on row `y`, as `FrameRgn` draws it: as wide and as high as the pen, and
    /// inside the region. That is what remains when the region shrunk by the pen's size (`InsetRgn`) is taken away.
    ///
    /// - Parameter charge: See `init`.
    func frameSpans(
        onRow y: Int, penWidth: Int, penHeight: Int, charge: (Int) throws -> Void
    ) throws -> [Range<Int>] {
        let filled = spans(onRow: y)
        // A pixel is in the shrunk region if everything within the pen's size of it is in the region.
        guard !filled.isEmpty, let first = bandIndex(at: y - penHeight), let last = bandIndex(at: y + penHeight) else {
            return filled
        }
        var inner = Self.shrunk(filled, by: penWidth)
        for band in bands[first...last] where !inner.isEmpty {
            try charge(band.end - band.first + inner.count)
            inner = Self.intersection(inner, Self.shrunk(spans(of: band), by: penWidth))
        }
        return Self.difference(filled, inner)
    }

    private func bandIndex(at y: Int) -> Int? {
        var low = 0, high = bands.count
        while low < high {
            let middle = (low + high) / 2
            if bands[middle].bottom <= y { low = middle + 1 } else { high = middle }
        }
        return low < bands.count && bands[low].top <= y ? low : nil
    }

    private func spans(of band: Band) -> [Range<Int>] {
        stride(from: band.first, to: band.end - 1, by: 2).map { Int(edges[$0])..<Int(edges[$0 + 1]) }
    }

    private static func shrunk(_ spans: [Range<Int>], by width: Int) -> [Range<Int>] {
        spans.compactMap { span in
            span.count > 2 * width ? (span.lowerBound + width)..<(span.upperBound - width) : nil
        }
    }

    /// What two lists of runs have in common. Both are sorted, and so is the result.
    static func intersection(_ a: [Range<Int>], _ b: [Range<Int>]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var i = 0, j = 0
        while i < a.count && j < b.count {
            let common = a[i].clamped(to: b[j])
            if !common.isEmpty { result.append(common) }
            if a[i].upperBound < b[j].upperBound { i += 1 } else { j += 1 }
        }
        return result
    }

    /// The parts of `a` that are not in `b`. Both are sorted, and every run of `b` lies within one of `a`.
    private static func difference(_ a: [Range<Int>], _ b: [Range<Int>]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var holes = b[...]
        for span in a {
            var start = span.lowerBound
            while let hole = holes.first, hole.lowerBound < span.upperBound {
                if start < hole.lowerBound { result.append(start..<hole.lowerBound) }
                start = hole.upperBound
                holes.removeFirst()
            }
            if start < span.upperBound { result.append(start..<span.upperBound) }
        }
        return result
    }
}
