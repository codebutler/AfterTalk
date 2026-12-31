// QuickDrawShape.swift
// Utilities
//
// Which pixels a QuickDraw oval, rounded rectangle, arc or polygon covers.

/// A QuickDraw shape that is not a rectangle, as horizontal runs of pixels.
///
/// The picture decoder and the Timbuktu screen decoder both draw these shapes, each into its own kind of
/// pixel buffer, so this type only says which pixels belong to a shape.
///
/// QuickDraw coordinates lie between the pixels: pixel (x, y) is the square from (x, y) to (x + 1, y + 1)
/// (*Inside Macintosh: Imaging With QuickDraw*, Ch. 2, "The Mathematical Foundations of QuickDraw"). A pixel is
/// part of a shape if its centre is.
package struct QuickDrawShape {
    package enum Kind {
        /// Ellipse that fills the bounds (`PaintOval`).
        case oval
        /// Rectangle whose corners are quarters of an ellipse of this size (`PaintRoundRect`).
        case roundRect(ovalWidth: Int, ovalHeight: Int)
        /// Wedge of the ellipse that fills the bounds (`PaintArc`). Angles are in degrees, clockwise from 12 o'clock,
        /// and stretch with the bounds: 45 always points to the top right corner (*Imaging With QuickDraw*,
        /// Ch. 3, "Arcs and Wedges").
        case arc(startAngle: Int, arcAngle: Int)
        /// Closed polygon; where it overlaps itself the inside alternates (`PaintPoly`).
        case polygon([(x: Int, y: Int)])
    }

    package let kind: Kind
    package let left: Int
    package let top: Int
    package let right: Int
    package let bottom: Int

    package init(_ kind: Kind, left: Int, top: Int, right: Int, bottom: Int) {
        self.kind = kind
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    /// A polygon with the bounds of its points.
    package init(polygon points: [(x: Int, y: Int)]) {
        self.init(
            .polygon(points),
            left: points.map(\.x).min() ?? 0, top: points.map(\.y).min() ?? 0,
            right: points.map(\.x).max() ?? 0, bottom: points.map(\.y).max() ?? 0
        )
    }

    /// The runs of the filled shape on row `y`, limited to `visible`, from left to right.
    ///
    /// An arc costs time for every pixel of `visible`, a polygon for each of its points.
    package func spans(onRow y: Int, within visible: Range<Int>) -> [Range<Int>] {
        guard y >= top, y < bottom, left < right else { return [] }
        switch kind {
        case .oval:
            return Self.clipped(ellipse(onRow: y), to: visible)

        case .roundRect(let ovalWidth, let ovalHeight):
            let radiusX = Double(min(max(ovalWidth, 0), right - left)) / 2
            let radiusY = Double(min(max(ovalHeight, 0), bottom - top)) / 2
            let centre = Double(y) + 0.5
            // Distance into the band of the upper or lower corners; not above 0 between them.
            let depth = max(Double(top) + radiusY - centre, centre - (Double(bottom) - radiusY))
            guard depth > 0, radiusX > 0 else { return Self.clipped(left..<right, to: visible) }
            let inset = radiusX - radiusX * max(0, 1 - (depth / radiusY) * (depth / radiusY)).squareRoot()
            return Self.clipped(Self.pixels(from: Double(left) + inset, to: Double(right) - inset), to: visible)

        case .arc(let startAngle, let arcAngle):
            guard arcAngle != 0, let row = Self.clipped(ellipse(onRow: y), to: visible).first else { return [] }
            guard abs(arcAngle) < 360 else { return [row] }
            // Always go clockwise from `start` to `end`.
            let start = Self.direction(degrees: arcAngle > 0 ? startAngle : startAngle + arcAngle)
            let end = Self.direction(degrees: arcAngle > 0 ? startAngle + arcAngle : startAngle)
            let pointY = -(Double(y) + 0.5 - Double(top + bottom) / 2) / (Double(bottom - top) / 2)
            var spans: [Range<Int>] = []
            var spanStart: Int?
            for x in row {
                let point = (x: (Double(x) + 0.5 - Double(left + right) / 2) / (Double(right - left) / 2), y: pointY)
                let isInside = if abs(arcAngle) <= 180 {
                    Self.isClockwise(from: start, to: point) && Self.isClockwise(from: point, to: end)
                } else {
                    // The rest of the circle is a wedge of less than 180 degrees.
                    !(Self.isClockwise(from: end, to: point) && Self.isClockwise(from: point, to: start))
                }
                if isInside {
                    if spanStart == nil { spanStart = x }
                } else if let first = spanStart {
                    spans.append(first..<x)
                    spanStart = nil
                }
            }
            if let first = spanStart { spans.append(first..<row.upperBound) }
            return spans

        case .polygon(let points):
            guard points.count >= 3 else { return [] }
            let centre = Double(y) + 0.5
            var crossings: [Double] = []
            var previous = points[points.count - 1]
            for point in points {
                // Every edge has integer ends, so none ends at the height of a pixel centre.
                if (Double(point.y) < centre) != (Double(previous.y) < centre) {
                    let part = (centre - Double(point.y)) / Double(previous.y - point.y)
                    crossings.append(Double(point.x) + part * Double(previous.x - point.x))
                }
                previous = point
            }
            crossings.sort()
            return stride(from: 0, to: crossings.count - 1, by: 2).flatMap { index in
                Self.clipped(Self.pixels(from: crossings[index], to: crossings[index + 1]), to: visible)
            }
        }
    }

    /// The runs of the shape's outline on row `y`: the pen hangs inside the bounds (*Imaging With QuickDraw*,
    /// Ch. 3, `FrameOval`). The straight sides of a wedge are not part of it (`FrameArc`).
    ///
    /// Polygons are framed with lines instead (`FramePoly`), so for them this returns the filled shape.
    package func frameSpans(onRow y: Int, within visible: Range<Int>, penWidth: Int, penHeight: Int) -> [Range<Int>] {
        let filled = spans(onRow: y, within: visible)
        let innerKind: Kind
        switch kind {
        case .polygon:
            return filled
        case .oval, .arc:
            innerKind = .oval
        case .roundRect(let ovalWidth, let ovalHeight):
            innerKind = .roundRect(ovalWidth: ovalWidth - 2 * penWidth, ovalHeight: ovalHeight - 2 * penHeight)
        }
        let inner = QuickDrawShape(
            innerKind, left: left + penWidth, top: top + penHeight, right: right - penWidth, bottom: bottom - penHeight
        )
        guard let hole = inner.spans(onRow: y, within: visible).first else { return filled }
        return filled.flatMap { span in
            [span.lowerBound..<min(span.upperBound, max(span.lowerBound, hole.lowerBound)),
             max(span.lowerBound, min(span.upperBound, hole.upperBound))..<span.upperBound].filter { !$0.isEmpty }
        }
    }

    /// The row of the ellipse that fills the bounds.
    private func ellipse(onRow y: Int) -> Range<Int> {
        let centreX = Double(left + right) / 2
        let height = (Double(y) + 0.5 - Double(top + bottom) / 2) / (Double(bottom - top) / 2)
        let halfWidth = Double(right - left) / 2 * max(0, 1 - height * height).squareRoot()
        return Self.pixels(from: centreX - halfWidth, to: centreX + halfWidth)
    }

    /// The pixels whose centres are between two points of a row.
    private static func pixels(from start: Double, to end: Double) -> Range<Int> {
        let first = Int((start - 0.5).rounded(.up))
        return first..<max(first, Int((end - 0.5).rounded(.up)))
    }

    private static func clipped(_ span: Range<Int>, to visible: Range<Int>) -> [Range<Int>] {
        let part = span.clamped(to: visible)
        return part.isEmpty ? [] : [part]
    }

    /// Unit vector for a QuickDraw angle, with y up.
    ///
    /// Turns the vector in steps of one degree, because this module has no `sin` in the browser build.
    private static func direction(degrees: Int) -> (x: Double, y: Double) {
        let cosine = 0.999_847_695_156_391_2, sine = 0.017_452_406_437_283_51
        var vector = (x: 0.0, y: 1.0)
        for _ in 0..<(((degrees % 360) + 360) % 360) {
            vector = (x: vector.x * cosine + vector.y * sine, y: vector.y * cosine - vector.x * sine)
        }
        return vector
    }

    /// Whether the shorter turn from `first` to `second` is clockwise.
    private static func isClockwise(from first: (x: Double, y: Double), to second: (x: Double, y: Double)) -> Bool {
        first.y * second.x - first.x * second.y >= 0
    }
}
