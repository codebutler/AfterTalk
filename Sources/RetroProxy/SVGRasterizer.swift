// SVGRasterizer.swift
// RetroProxy
//
// Cross-platform SVG 1.1 (W3C REC-SVG11) to CompuServe GIF89a rasterizer for
// Classic Mac OS web browsers (Netscape 1–4, IE 3–5, MacWeb, Classilla) that
// have no native `image/svg+xml` support:
// - Parses XML DOM via `SwiftSoup` (`Parser.xmlParser()`, zero regex hacks)
// - Parses `viewBox`, CSS lengths, inline `style`, CSS colors, `transform`
//   matrices (SVG 1.1 §7.6), basic shapes (`<rect>`, `<circle>`, `<ellipse>`,
//   `<line>`, `<polyline>`, `<polygon>`), and full `<path d="...">` command
//   streams (`M/L/H/V/C/S/Q/T/A/Z`, SVG 1.1 §8.3 & Appendix F.6.5) via proper
//   character-level lexical state machines
// - Renders via `CoreGraphics` + `ImageIO` on macOS and via a pure-Swift RGBA
//   scanline rasterizer + CompuServe GIF89a LZW encoder (GIF89a Spec Appendix F)
//   on Linux and WASI so every platform produces valid `image/gif` bytes.

#if !os(WASI)
public import Foundation
import SwiftSoup
import Utilities
#if canImport(ImageIO) && canImport(CoreGraphics)
import ImageIO
import CoreGraphics
#endif

// MARK: - SVG Rasterizer

/// Draws an SVG picture and saves it as GIF, for browsers that don't know SVG.
///
/// It covers a part of W3C SVG 1.1, enough for icons and illustrations, and writes GIF89a.
public enum SVGRasterizer {
    /// Default fallback pixel width/height when an `<svg>` omits both `width`/`height`
    /// and `viewBox` (W3C SVG 1.1 §5.1.2).
    public static let defaultFallbackDimension = 32
    /// Hard upper bound on rasterized output width or height (in pixels) to prevent
    /// unbounded framebuffer allocations on adversarial SVG dimensions.
    public static let hardMaxDimension = 1024
    /// Upper bound on pixel and edge visits of the software rasterizer.
    static let maxRasterWork = 200_000_000
    /// Most lines and curves of all shapes. Each one can need about a kilobyte to draw, but only a few bytes in the file.
    static let maxPathSegments = 100_000

    /// Rasterizes raw `image/svg+xml` bytes into a Classic-compatible CompuServe GIF89a
    /// (`image/gif`) image, scaling down to `maxWidth` while preserving aspect ratio.
    ///
    /// Returns `nil` only if `data` is empty or does not contain a valid `<svg>` XML root.
    /// When a valid `<svg>` contains no supported vector geometry (e.g. text-only or
    /// `<use>`-only icons), renders a clean 1px-bordered Classic placeholder bitmap so
    /// vintage browsers never show a broken image icon or raw XML source.
    ///
    /// - Parameters:
    ///   - data: Raw UTF-8 or ISO-8859-1 SVG XML document bytes.
    ///   - maxWidth: Maximum output pixel width (`0` uses ``hardMaxDimension``).
    /// - Returns: Valid CompuServe GIF89a bytes, or `nil` if `data` is not an SVG document.
    public static func rasterizeToGIF(data: Data, maxWidth: Int = 640) -> Data? {
        guard !data.isEmpty else { return nil }
        guard let scene = parseSVGDocument(data: data, maxWidth: maxWidth) else {
            return nil
        }

        #if canImport(ImageIO) && canImport(CoreGraphics)
        if let cgGIF = rasterizeWithCoreGraphicsToGIF(scene: scene) {
            return cgGIF
        }
        #endif

        // Cross-platform pure-Swift software rasterizer + CompuServe GIF89a LZW encoder
        // (primary path on Linux/WASI, and safe fallback if CoreGraphics/ImageIO fails).
        let rgba = rasterizeSoftwareRGBA(scene: scene)
        return encodeGIF89a(rgba: rgba, width: scene.pixelWidth, height: scene.pixelHeight)
    }

    /// Rasterizes `data` using the pure-Swift software scanline renderer and CompuServe
    /// GIF89a LZW encoder directly (bypassing `CoreGraphics`/`ImageIO`).
    ///
    /// This is the exact rendering path used on Linux and WASI, exposed publicly so
    /// cross-platform tests on macOS can also validate the software rasterizer and LZW
    /// GIF89a encoder end-to-end.
    public static func rasterizeSoftwareToGIF(data: Data, maxWidth: Int = 640) -> Data? {
        guard !data.isEmpty, let scene = parseSVGDocument(data: data, maxWidth: maxWidth) else {
            return nil
        }
        let rgba = rasterizeSoftwareRGBA(scene: scene)
        return encodeGIF89a(rgba: rgba, width: scene.pixelWidth, height: scene.pixelHeight)
    }

    /// Converts to `Int` within `range`. `Int(_:)` traps on NaN, infinity and values beyond
    /// `Int`, all of which numbers in an SVG file can produce.
    private static func clamped(_ value: Double, to range: ClosedRange<Int>) -> Int {
        guard !value.isNaN else { return range.lowerBound }
        return Int(max(Double(range.lowerBound), min(Double(range.upperBound), value)))
    }

    // MARK: - Parsed Scene Model

    /// 2D floating-point coordinate in SVG user space.
    struct Point: Sendable {
        var x: Double
        var y: Double
    }

    /// 2D affine transform matrix `[a c e; b d f; 0 0 1]` matching W3C SVG 1.1 §7.4.
    struct AffineMatrix: Sendable {
        var a: Double = 1
        var b: Double = 0
        var c: Double = 0
        var d: Double = 1
        var e: Double = 0
        var f: Double = 0

        static let identity = AffineMatrix()

        /// Applies this transform matrix to a 2D point `(x, y)`.
        func apply(to p: Point) -> Point {
            Point(
                x: a * p.x + c * p.y + e,
                y: b * p.x + d * p.y + f
            )
        }

        /// Returns the matrix product `self * other` (apply `other` first, then `self`).
        func concatenating(_ other: AffineMatrix) -> AffineMatrix {
            AffineMatrix(
                a: a * other.a + c * other.b,
                b: b * other.a + d * other.b,
                c: a * other.c + c * other.d,
                d: b * other.c + d * other.d,
                e: a * other.e + c * other.f + e,
                f: b * other.e + d * other.f + f
            )
        }

        /// Approximates the isotropic stroke-width scale factor from this matrix.
        var approximateScale: Double {
            let sx = hypot(a, b)
            let sy = hypot(c, d)
            let avg = (sx + sy) * 0.5
            return avg > 1e-6 ? avg : 1.0
        }
    }

    /// Non-premultiplied sRGB color with normalized alpha (`0.0...1.0`).
    struct RGBAColor: Sendable, Equatable {
        var r: UInt8
        var g: UInt8
        var b: UInt8
        var a: Double

        static let black = RGBAColor(r: 0, g: 0, b: 0, a: 1.0)
        static let white = RGBAColor(r: 255, g: 255, b: 255, a: 1.0)

        func withMultipliedAlpha(_ factor: Double) -> RGBAColor {
            RGBAColor(r: r, g: g, b: b, a: max(0.0, min(1.0, a * factor)))
        }
    }

    /// Normalized path drawing primitive emitted by the SVG 1.1 §8.3 `<path>` lexer and
    /// basic shape converters.
    enum PathSegment: Sendable {
        case moveTo(Point)
        case lineTo(Point)
        case quadTo(control: Point, end: Point)
        case cubicTo(c1: Point, c2: Point, end: Point)
        case closePath
    }

    /// Inherited SVG 1.1 presentation state propagated down `<svg>` and `<g>` containers.
    struct PaintState: Sendable {
        var fill: RGBAColor? = .black
        var stroke: RGBAColor? = nil
        var strokeWidth: Double = 1.0
        var fillOpacity: Double = 1.0
        var strokeOpacity: Double = 1.0
        var opacity: Double = 1.0
        var evenOddFill: Bool = false
        var isHidden = false
        var transform: AffineMatrix = .identity
    }

    /// Single drawable vector shape with resolved world-space transform and paint attributes.
    struct DrawableShape: Sendable {
        var segments: [PathSegment]
        var fill: RGBAColor?
        var stroke: RGBAColor?
        var strokeWidth: Double
        var evenOddFill: Bool
        var transform: AffineMatrix
    }

    /// Complete parsed SVG viewport and flattened list of vector drawables.
    struct ParsedScene: Sendable {
        var pixelWidth: Int
        var pixelHeight: Int
        var viewBoxMinX: Double
        var viewBoxMinY: Double
        var viewBoxWidth: Double
        var viewBoxHeight: Double
        var aspectRatio = AspectRatio()
        var shapes: [DrawableShape]

        /// Maps the `viewBox` to the pixels of the image (SVG 1.1 §7.7 and §7.8).
        var viewport: AffineMatrix {
            var sx = Double(pixelWidth) / viewBoxWidth
            var sy = Double(pixelHeight) / viewBoxHeight
            if !aspectRatio.isStretched {
                sx = aspectRatio.fillsViewport ? max(sx, sy) : min(sx, sy)
                sy = sx
            }
            let spareWidth = Double(pixelWidth) - viewBoxWidth * sx
            let spareHeight = Double(pixelHeight) - viewBoxHeight * sy
            return AffineMatrix(
                a: sx, b: 0, c: 0, d: sy,
                e: spareWidth * aspectRatio.alignX - viewBoxMinX * sx,
                f: spareHeight * aspectRatio.alignY - viewBoxMinY * sy
            )
        }
    }

    /// The `preserveAspectRatio` attribute (SVG 1.1 §7.8). Without it an image keeps its shape, fits the
    /// viewport and is centered (`xMidYMid meet`).
    struct AspectRatio: Sendable {
        /// `none`: width and height are scaled separately.
        var isStretched = false
        /// `slice`: covers the whole viewport, and what sticks out is cut off.
        var fillsViewport = false
        /// Share of the spare room left of and above the image: 0, 0.5 or 1.
        var alignX = 0.5
        var alignY = 0.5

        init(_ attribute: String = "") {
            // `defer` only matters for images inside another image.
            let words = attribute.split(whereSeparator: \.isWhitespace).filter { $0 != "defer" }
            guard let align = words.first else { return }
            isStretched = align == "none"
            fillsViewport = words.dropFirst().first == "slice"
            let shares: [Substring: Double] = ["Min": 0, "Mid": 0.5, "Max": 1]
            if align.count == 8, align.hasPrefix("x"), align.dropFirst(4).hasPrefix("Y"),
               let x = shares[align.dropFirst().prefix(3)], let y = shares[align.suffix(3)] {
                (alignX, alignY) = (x, y)
            }
        }
    }

    // MARK: - XML DOM Parsing (SwiftSoup XML Parser, Zero Regexes)

    /// Parses SVG XML into a ``ParsedScene`` via `SwiftSoup.parse(..., Parser.xmlParser())`.
    static func parseSVGDocument(data: Data, maxWidth: Int) -> ParsedScene? {
        let svgText: String
        if let utf8 = String(data: data, encoding: .utf8) {
            svgText = utf8
        } else if let latin1 = String(data: data, encoding: .isoLatin1) {
            svgText = latin1
        } else {
            return nil
        }

        // Quick structural precheck before invoking the XML DOM parser so non-SVG
        // binary payloads fail fast.
        guard svgText.lowercased().contains("<svg") else {
            return nil
        }

        guard !HTMLParsingCost.hasTooManyTags(svgText.utf8),
              let doc = try? SwiftSoup.parse(svgText, "", Parser.xmlParser()),
              let svgRoot = try? doc.select("svg").first() else {
            return nil
        }

        // Parse optional `viewBox="minX minY width height"` per W3C SVG 1.1 §7.7.
        let viewBoxValues = parseNumberList((try? svgRoot.attr("viewBox")) ?? "")
        let hasViewBox = viewBoxValues.count == 4 && viewBoxValues[2] > 0 && viewBoxValues[3] > 0
        let vbMinX = hasViewBox ? viewBoxValues[0] : 0.0
        let vbMinY = hasViewBox ? viewBoxValues[1] : 0.0

        let rawWidth = parseSVGLength((try? svgRoot.attr("width")) ?? "")
        let rawHeight = parseSVGLength((try? svgRoot.attr("height")) ?? "")

        let vbWidth: Double
        let vbHeight: Double
        if hasViewBox {
            vbWidth = viewBoxValues[2]
            vbHeight = viewBoxValues[3]
        } else {
            vbWidth = rawWidth ?? Double(defaultFallbackDimension)
            vbHeight = rawHeight ?? Double(defaultFallbackDimension)
        }

        // Compute natural output pixel dimensions preserving viewBox aspect ratio.
        var targetW: Double
        var targetH: Double
        if let w = rawWidth, let h = rawHeight {
            targetW = w
            targetH = h
        } else if let w = rawWidth {
            targetW = w
            targetH = w * (vbHeight / max(1e-6, vbWidth))
        } else if let h = rawHeight {
            targetH = h
            targetW = h * (vbWidth / max(1e-6, vbHeight))
        } else {
            targetW = vbWidth
            targetH = vbHeight
        }

        let effectiveMaxW = maxWidth > 0 ? min(maxWidth, hardMaxDimension) : hardMaxDimension
        if targetW > Double(effectiveMaxW) {
            let scale = Double(effectiveMaxW) / targetW
            targetW = Double(effectiveMaxW)
            targetH *= scale
        }
        if targetH > Double(hardMaxDimension) {
            let scale = Double(hardMaxDimension) / targetH
            targetH = Double(hardMaxDimension)
            targetW *= scale
        }

        let pixelW = clamped(targetW.rounded(), to: 1...hardMaxDimension)
        let pixelH = clamped(targetH.rounded(), to: 1...hardMaxDimension)

        var shapes: [DrawableShape] = []
        collectShapes(
            from: svgRoot, inherited: PaintState(), viewBox: Point(x: vbWidth, y: vbHeight), into: &shapes
        )

        return ParsedScene(
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            viewBoxMinX: vbMinX,
            viewBoxMinY: vbMinY,
            viewBoxWidth: max(1e-6, vbWidth),
            viewBoxHeight: max(1e-6, vbHeight),
            aspectRatio: AspectRatio((try? svgRoot.attr("preserveAspectRatio")) ?? ""),
            shapes: shapes
        )
    }

    /// Walks `<svg>` and `<g>` subtrees collecting drawable vector primitives while
    /// propagating inherited presentation attributes and `transform` matrices.
    private static func collectShapes(
        from element: Element,
        inherited: PaintState,
        viewBox: Point,
        into shapes: inout [DrawableShape]
    ) {
        // Not recursive: the file chooses the nesting depth (up to the parser's limit), and the
        // proxy runs this on threads with small stacks. Children go on the list in reverse, so shapes keep document (paint) order.
        var remaining = [(element, inherited)]
        var segments = 0
        while let (current, state) = remaining.popLast() {
            if WorkLimit.isOver { return }
            let count = shapes.count
            let childState = collectShape(from: current, inherited: state, viewBox: viewBox, into: &shapes)
            segments += shapes[count...].reduce(0) { $0 + $1.segments.count }
            if segments > maxPathSegments {
                // Only a part of the last shape fits.
                shapes[shapes.count - 1].segments.removeLast(segments - maxPathSegments)
                return
            }
            guard let childState else { continue }
            for child in current.children().array().reversed() {
                remaining.append((child, childState))
            }
        }
    }

    /// Appends the shape `element` itself draws.
    /// - Returns: The paint state its children inherit, or `nil` if they are not rendered.
    private static func collectShape(
        from element: Element,
        inherited: PaintState,
        viewBox: Point,
        into shapes: inout [DrawableShape]
    ) -> PaintState? {
        let tag = element.tagName().lowercased()
        // Skip non-rendered definition/metadata containers (W3C SVG 1.1 §5.3.3).
        if tag == "defs" || tag == "clippath" || tag == "mask" || tag == "pattern" ||
           tag == "lineargradient" || tag == "radialgradient" || tag == "metadata" ||
           tag == "symbol" || // drawn only where a `<use>` names it (§5.5)
           tag == "title" || tag == "desc" || tag == "style" || tag == "script" {
            return nil
        }

        let state = applyPresentationAttributes(from: element, base: inherited, viewBox: viewBox)
        if state.opacity <= 0.001 { return nil }

        // Check `display: none` in attribute or inline style.
        let inlineStyle = parseInlineCSSDeclarations((try? element.attr("style")) ?? "")
        let displayVal = (inlineStyle["display"] ?? (try? element.attr("display")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if displayVal == "none" { return nil }

        if !state.isHidden {
            let segments: [PathSegment]?
            switch tag {
            case "path":
                let d = (try? element.attr("d")) ?? ""
                segments = parseSVGPathData(d)
            case "rect":
                segments = makeRectSegments(element, in: viewBox)
            case "circle":
                segments = makeCircleSegments(element, in: viewBox)
            case "ellipse":
                segments = makeEllipseSegments(element, in: viewBox)
            case "line":
                segments = makeLineSegments(element, in: viewBox)
            case "polyline":
                segments = makePolySegments(element, closed: false)
            case "polygon":
                segments = makePolySegments(element, closed: true)
            default:
                segments = nil
            }

            if let segs = segments, !segs.isEmpty {
                let effectiveFill = state.fill?.withMultipliedAlpha(state.fillOpacity * state.opacity)
                let effectiveStroke = state.stroke?.withMultipliedAlpha(state.strokeOpacity * state.opacity)
                if effectiveFill != nil || (effectiveStroke != nil && state.strokeWidth > 0) {
                    shapes.append(DrawableShape(
                        segments: segs,
                        fill: effectiveFill,
                        stroke: effectiveStroke,
                        strokeWidth: state.strokeWidth,
                        evenOddFill: state.evenOddFill,
                        transform: state.transform
                    ))
                }
            }
        }

        return state
    }

    /// Merges presentation attributes and inline CSS `style="..."` properties on `element`
    /// onto `base` per W3C SVG 1.1 §6.4 (inline `style` takes precedence over attributes).
    private static func applyPresentationAttributes(
        from element: Element, base: PaintState, viewBox: Point
    ) -> PaintState {
        var state = base
        let styleMap = parseInlineCSSDeclarations((try? element.attr("style")) ?? "")

        func prop(_ name: String) -> String? {
            if let s = styleMap[name], !s.isEmpty { return s }
            if element.hasAttr(name), let a = try? element.attr(name), !a.isEmpty { return a }
            return nil
        }

        if let fillStr = prop("fill") {
            let trimmed = fillStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "none" || trimmed == "transparent" {
                state.fill = nil
            } else if let color = parseCSSColor(trimmed) {
                state.fill = color
            }
        }

        if let strokeStr = prop("stroke") {
            let trimmed = strokeStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "none" || trimmed == "transparent" {
                state.stroke = nil
            } else if let color = parseCSSColor(trimmed) {
                state.stroke = color
            }
        }

        if let swStr = prop("stroke-width"), let sw = parseSVGLength(swStr, percentOf: diagonal(of: viewBox)) {
            state.strokeWidth = max(0.0, sw)
        }

        if let opStr = prop("opacity"), let op = Double(opStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            state.opacity *= max(0.0, min(1.0, op))
        }
        if let fopStr = prop("fill-opacity"), let op = Double(fopStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            state.fillOpacity = max(0.0, min(1.0, op))
        }
        if let sopStr = prop("stroke-opacity"), let op = Double(sopStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            state.strokeOpacity = max(0.0, min(1.0, op))
        }
        if let ruleStr = prop("fill-rule") {
            let r = ruleStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if r == "evenodd" { state.evenOddFill = true }
            else if r == "nonzero" { state.evenOddFill = false }
        }

        // Inherited, so a visible shape can be in a hidden group (SVG 1.1 §11.5).
        switch prop("visibility")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hidden", "collapse": state.isHidden = true
        case "visible": state.isHidden = false
        default: break
        }

        if let transformStr = (try? element.attr("transform")), !transformStr.isEmpty {
            let local = parseTransformList(transformStr)
            state.transform = state.transform.concatenating(local)
        }

        return state
    }

    // MARK: - Basic SVG 1.1 Shape Converters (W3C SVG 1.1 §9)

    /// Converts `<rect x y width height rx ry>` (SVG 1.1 §9.2) into path segments.
    private static func makeRectSegments(_ el: Element, in viewBox: Point) -> [PathSegment]? {
        let x = parseSVGLength((try? el.attr("x")) ?? "", percentOf: viewBox.x) ?? 0.0
        let y = parseSVGLength((try? el.attr("y")) ?? "", percentOf: viewBox.y) ?? 0.0
        guard let w = parseSVGLength((try? el.attr("width")) ?? "", percentOf: viewBox.x), w > 0,
              let h = parseSVGLength((try? el.attr("height")) ?? "", percentOf: viewBox.y), h > 0 else {
            return nil
        }

        let rawRx = parseSVGLength((try? el.attr("rx")) ?? "", percentOf: viewBox.x)
        let rawRy = parseSVGLength((try? el.attr("ry")) ?? "", percentOf: viewBox.y)
        let rx = min(w * 0.5, max(0.0, rawRx ?? rawRy ?? 0.0))
        let ry = min(h * 0.5, max(0.0, rawRy ?? rawRx ?? 0.0))

        if rx <= 1e-6 || ry <= 1e-6 {
            return [
                .moveTo(Point(x: x, y: y)),
                .lineTo(Point(x: x + w, y: y)),
                .lineTo(Point(x: x + w, y: y + h)),
                .lineTo(Point(x: x, y: y + h)),
                .closePath,
            ]
        }

        // Rounded rectangle approximated with 4 cubic Bezier quarter-ellipses (kappa ≈ 0.55228475).
        let kx = rx * 0.5522847498
        let ky = ry * 0.5522847498
        return [
            .moveTo(Point(x: x + rx, y: y)),
            .lineTo(Point(x: x + w - rx, y: y)),
            .cubicTo(
                c1: Point(x: x + w - rx + kx, y: y),
                c2: Point(x: x + w, y: y + ry - ky),
                end: Point(x: x + w, y: y + ry)
            ),
            .lineTo(Point(x: x + w, y: y + h - ry)),
            .cubicTo(
                c1: Point(x: x + w, y: y + h - ry + ky),
                c2: Point(x: x + w - rx + kx, y: y + h),
                end: Point(x: x + w - rx, y: y + h)
            ),
            .lineTo(Point(x: x + rx, y: y + h)),
            .cubicTo(
                c1: Point(x: x + rx - kx, y: y + h),
                c2: Point(x: x, y: y + h - ry + ky),
                end: Point(x: x, y: y + h - ry)
            ),
            .lineTo(Point(x: x, y: y + ry)),
            .cubicTo(
                c1: Point(x: x, y: y + ry - ky),
                c2: Point(x: x + rx - kx, y: y),
                end: Point(x: x + rx, y: y)
            ),
            .closePath,
        ]
    }

    /// Converts `<circle cx cy r>` (SVG 1.1 §9.3) into a 4-cubic-Bezier ellipse path.
    private static func makeCircleSegments(_ el: Element, in viewBox: Point) -> [PathSegment]? {
        let cx = parseSVGLength((try? el.attr("cx")) ?? "", percentOf: viewBox.x) ?? 0.0
        let cy = parseSVGLength((try? el.attr("cy")) ?? "", percentOf: viewBox.y) ?? 0.0
        guard let r = parseSVGLength((try? el.attr("r")) ?? "", percentOf: diagonal(of: viewBox)), r > 0 else { return nil }
        return makeEllipsePath(cx: cx, cy: cy, rx: r, ry: r)
    }

    /// Converts `<ellipse cx cy rx ry>` (SVG 1.1 §9.4) into a 4-cubic-Bezier ellipse path.
    private static func makeEllipseSegments(_ el: Element, in viewBox: Point) -> [PathSegment]? {
        let cx = parseSVGLength((try? el.attr("cx")) ?? "", percentOf: viewBox.x) ?? 0.0
        let cy = parseSVGLength((try? el.attr("cy")) ?? "", percentOf: viewBox.y) ?? 0.0
        guard let rx = parseSVGLength((try? el.attr("rx")) ?? "", percentOf: viewBox.x), rx > 0,
              let ry = parseSVGLength((try? el.attr("ry")) ?? "", percentOf: viewBox.y), ry > 0 else {
            return nil
        }
        return makeEllipsePath(cx: cx, cy: cy, rx: rx, ry: ry)
    }

    private static func makeEllipsePath(cx: Double, cy: Double, rx: Double, ry: Double) -> [PathSegment] {
        let kx = rx * 0.5522847498
        let ky = ry * 0.5522847498
        return [
            .moveTo(Point(x: cx + rx, y: cy)),
            .cubicTo(c1: Point(x: cx + rx, y: cy + ky), c2: Point(x: cx + kx, y: cy + ry), end: Point(x: cx, y: cy + ry)),
            .cubicTo(c1: Point(x: cx - kx, y: cy + ry), c2: Point(x: cx - rx, y: cy + ky), end: Point(x: cx - rx, y: cy)),
            .cubicTo(c1: Point(x: cx - rx, y: cy - ky), c2: Point(x: cx - kx, y: cy - ry), end: Point(x: cx, y: cy - ry)),
            .cubicTo(c1: Point(x: cx + kx, y: cy - ry), c2: Point(x: cx + rx, y: cy - ky), end: Point(x: cx + rx, y: cy)),
            .closePath,
        ]
    }

    /// Converts `<line x1 y1 x2 y2>` (SVG 1.1 §9.5) into a 2-point path.
    private static func makeLineSegments(_ el: Element, in viewBox: Point) -> [PathSegment]? {
        let x1 = parseSVGLength((try? el.attr("x1")) ?? "", percentOf: viewBox.x) ?? 0.0
        let y1 = parseSVGLength((try? el.attr("y1")) ?? "", percentOf: viewBox.y) ?? 0.0
        let x2 = parseSVGLength((try? el.attr("x2")) ?? "", percentOf: viewBox.x) ?? 0.0
        let y2 = parseSVGLength((try? el.attr("y2")) ?? "", percentOf: viewBox.y) ?? 0.0
        return [.moveTo(Point(x: x1, y: y1)), .lineTo(Point(x: x2, y: y2))]
    }

    /// Converts `<polyline points="...">` / `<polygon points="...">` (SVG 1.1 §9.6–§9.7).
    private static func makePolySegments(_ el: Element, closed: Bool) -> [PathSegment]? {
        let nums = parseNumberList((try? el.attr("points")) ?? "")
        guard nums.count >= 4 else { return nil }
        var segs: [PathSegment] = [.moveTo(Point(x: nums[0], y: nums[1]))]
        var idx = 2
        while idx + 1 < nums.count, segs.count < maxPathSegments {
            segs.append(.lineTo(Point(x: nums[idx], y: nums[idx + 1])))
            idx += 2
        }
        if closed { segs.append(.closePath) }
        return segs
    }

    // MARK: - SVG 1.1 §8.3 `<path d="...">` Character Lexer (No Regexes)

    /// Reads the letters, numbers and flags of SVG path data.
    private struct PathLexer {
        private let chars: [UnicodeScalar]
        private var i = 0

        init(_ text: String) {
            chars = Array(text.unicodeScalars)
        }

        /// Whether everything is read, apart from separators at the end.
        mutating func isAtEnd() -> Bool {
            skipSeparators()
            return i >= chars.count
        }

        /// The command letter at this position, or nil if something else is there.
        mutating func readCommand() -> UnicodeScalar? {
            guard i < chars.count, Self.isCommandLetter(chars[i]) else { return nil }
            defer { i += 1 }
            return chars[i]
        }

        /// A point, as an offset from `origin` or by itself.
        mutating func readPoint(from origin: Point?) -> Point? {
            guard let x = readNumber(), let y = readNumber() else { return nil }
            return origin.map { Point(x: $0.x + x, y: $0.y + y) } ?? Point(x: x, y: y)
        }

        private mutating func skipSeparators() {
            while i < chars.count {
                let v = chars[i].value
                if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D || v == 0x2C { // whitespace or ','
                    i += 1
                } else {
                    break
                }
            }
        }

        private static func isCommandLetter(_ s: UnicodeScalar) -> Bool {
            switch s.value {
            case 0x4D, 0x6D, // M, m
                 0x4C, 0x6C, // L, l
                 0x48, 0x68, // H, h
                 0x56, 0x76, // V, v
                 0x43, 0x63, // C, c
                 0x53, 0x73, // S, s
                 0x51, 0x71, // Q, q
                 0x54, 0x74, // T, t
                 0x41, 0x61, // A, a
                 0x5A, 0x7A: // Z, z
                return true
            default:
                return false
            }
        }

        private static func isDigit(_ s: UnicodeScalar) -> Bool {
            s.value >= 0x30 && s.value <= 0x39
        }

        mutating func readNumber() -> Double? {
            skipSeparators()
            guard i < chars.count else { return nil }
            let start = i
            var hasDigits = false

            if chars[i] == "+" || chars[i] == "-" {
                i += 1
            }
            while i < chars.count && Self.isDigit(chars[i]) {
                hasDigits = true
                i += 1
            }
            if i < chars.count && chars[i] == "." {
                i += 1
                while i < chars.count && Self.isDigit(chars[i]) {
                    hasDigits = true
                    i += 1
                }
            }
            guard hasDigits else {
                i = start
                return nil
            }
            // Optional scientific exponent (`e` / `E` followed by optional sign and digits).
            if i < chars.count && (chars[i] == "e" || chars[i] == "E") {
                let expStart = i
                i += 1
                if i < chars.count && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                var expDigits = false
                while i < chars.count && Self.isDigit(chars[i]) {
                    expDigits = true
                    i += 1
                }
                if !expDigits {
                    i = expStart
                }
            }

            let token = String(String.UnicodeScalarView(chars[start..<i]))
            return Double(token).flatMap { $0.isFinite ? $0 : nil }
        }

        /// Reads a single 1-bit SVG elliptical arc flag (`0` or `1`) per SVG 1.1 §8.3.9.
        mutating func readArcFlag() -> Bool? {
            skipSeparators()
            guard i < chars.count else { return nil }
            if chars[i] == "0" { i += 1; return false }
            if chars[i] == "1" { i += 1; return true }
            return nil
        }
    }

    /// Character-level lexical state machine for W3C SVG 1.1 §8.3.9 path data grammar.
    ///
    /// Correctly handles compact SVG syntax without whitespace separators (such as
    /// Hacker News's `y18.svg` path `m8.33 10.22-3.43-6.22h1.68...`, consecutive decimal
    /// tokens `.5.5`, scientific notation `1e-3`, and compact arc flag digits `01`).
    static func parseSVGPathData(_ d: String) -> [PathSegment] {
        var lexer = PathLexer(d)
        var path = PathBuilder()
        var activeCmd: UnicodeScalar?
        while path.segments.count < maxPathSegments, !lexer.isAtEnd() {
            if let command = lexer.readCommand() { activeCmd = command }
            // Without any command yet, the data is wrong: bail cleanly.
            guard let command = activeCmd, path.append(command, from: &lexer) else { break }
            switch command {
            case "M": activeCmd = "L" // SVG 1.1 §8.3.2: subsequent coordinate pairs after M/m are implicit L/l.
            case "m": activeCmd = "l"
            case "Z", "z": activeCmd = nil
            default: break
            }
        }
        return path.segments
    }

    /// Turns path commands into segments with absolute coordinates.
    private struct PathBuilder {
        private(set) var segments: [PathSegment] = []
        private var cur = Point(x: 0, y: 0)
        private var subpathStart = Point(x: 0, y: 0)
        private var lastCubicControl: Point?
        private var lastQuadControl: Point?

        /// Appends one command with the numbers that `lexer` has for it. Returns false if they are missing or wrong.
        mutating func append(_ command: UnicodeScalar, from lexer: inout PathLexer) -> Bool {
            let isRel = (command.value >= 0x61 && command.value <= 0x7A)
            let origin = isRel ? cur : nil
            var cubicControl: Point?
            var quadControl: Point?

            switch command {
            case "M", "m":
                guard let pt = lexer.readPoint(from: origin) else { return false }
                segments.append(.moveTo(pt))
                cur = pt
                subpathStart = pt

            case "L", "l":
                guard let pt = lexer.readPoint(from: origin) else { return false }
                segments.append(.lineTo(pt))
                cur = pt

            case "H", "h":
                guard let x = lexer.readNumber() else { return false }
                cur = Point(x: isRel ? cur.x + x : x, y: cur.y)
                segments.append(.lineTo(cur))

            case "V", "v":
                guard let y = lexer.readNumber() else { return false }
                cur = Point(x: cur.x, y: isRel ? cur.y + y : y)
                segments.append(.lineTo(cur))

            case "C", "c":
                guard let c1 = lexer.readPoint(from: origin), let c2 = lexer.readPoint(from: origin),
                      let end = lexer.readPoint(from: origin) else { return false }
                segments.append(.cubicTo(c1: c1, c2: c2, end: end))
                cur = end
                cubicControl = c2

            case "S", "s":
                guard let c2 = lexer.readPoint(from: origin), let end = lexer.readPoint(from: origin) else { return false }
                // SVG 1.1 §8.3.6: reflect previous cubic control point across current point.
                segments.append(.cubicTo(c1: reflected(lastCubicControl), c2: c2, end: end))
                cur = end
                cubicControl = c2

            case "Q", "q":
                guard let ctrl = lexer.readPoint(from: origin), let end = lexer.readPoint(from: origin) else { return false }
                segments.append(.quadTo(control: ctrl, end: end))
                cur = end
                quadControl = ctrl

            case "T", "t":
                guard let end = lexer.readPoint(from: origin) else { return false }
                let ctrl = reflected(lastQuadControl)
                segments.append(.quadTo(control: ctrl, end: end))
                cur = end
                quadControl = ctrl

            case "A", "a":
                guard let rx = lexer.readNumber(), let ry = lexer.readNumber(),
                      let xAxisRotation = lexer.readNumber(),
                      let largeArc = lexer.readArcFlag(),
                      let sweep = lexer.readArcFlag(),
                      let end = lexer.readPoint(from: origin) else { return false }
                segments.append(contentsOf: SVGRasterizer.convertEllipticalArcToCubics(
                    from: cur,
                    to: end,
                    rx: rx,
                    ry: ry,
                    xAxisRotationDegrees: xAxisRotation,
                    largeArc: largeArc,
                    sweep: sweep
                ))
                cur = end

            case "Z", "z":
                segments.append(.closePath)
                cur = subpathStart

            default:
                return false
            }
            lastCubicControl = cubicControl
            lastQuadControl = quadControl
            return true
        }

        /// The control point of the curve before this one, mirrored at the current point.
        private func reflected(_ control: Point?) -> Point {
            control.map { Point(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
        }
    }

    /// Converts an SVG 1.1 elliptical arc command (`A`/`a`) to cubic Bezier segments
    /// following W3C SVG 1.1 Appendix F.6.5 ("Conversion from endpoint to center
    /// parameterization") and F.6.6 ("Correction of out-of-range radii").
    private static func convertEllipticalArcToCubics(
        from p1: Point,
        to p2: Point,
        rx rawRx: Double,
        ry rawRy: Double,
        xAxisRotationDegrees: Double,
        largeArc: Bool,
        sweep: Bool
    ) -> [PathSegment] {
        let dx2 = (p1.x - p2.x) * 0.5
        let dy2 = (p1.y - p2.y) * 0.5
        if abs(dx2) < 1e-9 && abs(dy2) < 1e-9 { return [] }

        var rx = abs(rawRx)
        var ry = abs(rawRy)
        if rx < 1e-9 || ry < 1e-9 {
            return [.lineTo(p2)]
        }

        let phi = xAxisRotationDegrees * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        // Step 1 (F.6.5.1): transform midpoint into rotated ellipse coordinates.
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        // Step 2 (F.6.6.2–3): scale up radii if too small to span p1 -> p2.
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1.0 {
            let root = sqrt(lambda)
            rx *= root
            ry *= root
        }

        // Step 3 (F.6.5.2): compute rotated center (cxp, cyp).
        let rx2 = rx * rx
        let ry2 = ry * ry
        let x1p2 = x1p * x1p
        let y1p2 = y1p * y1p
        let num = max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let den = rx2 * y1p2 + ry2 * x1p2
        let factor = (largeArc == sweep ? -1.0 : 1.0) * (den > 1e-12 ? sqrt(num / den) : 0.0)
        let cxp = factor * (rx * y1p / ry)
        let cyp = factor * (-ry * x1p / rx)

        // Step 4 (F.6.5.3): map center back to user space.
        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) * 0.5
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) * 0.5

        func vectorAngle(ux: Double, uy: Double, vx: Double, vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let len = hypot(ux, uy) * hypot(vx, vy)
            let clamped = max(-1.0, min(1.0, len > 1e-12 ? dot / len : 1.0))
            let sign = (ux * vy - uy * vx) < 0 ? -1.0 : 1.0
            return sign * acos(clamped)
        }

        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry

        let theta1 = vectorAngle(ux: 1, uy: 0, vx: ux, vy: uy)
        var dTheta = vectorAngle(ux: ux, uy: uy, vx: vx, vy: vy)
        if !sweep && dTheta > 0 {
            dTheta -= 2.0 * .pi
        } else if sweep && dTheta < 0 {
            dTheta += 2.0 * .pi
        }

        // Split arc into <= 90-degree cubic Bezier segments.
        let segCount = clamped(ceil(abs(dTheta) / (.pi * 0.5)), to: 1...4)
        let delta = dTheta / Double(segCount)
        let alpha = (4.0 / 3.0) * tan(delta * 0.25)

        var out: [PathSegment] = []
        var angle = theta1
        for _ in 0..<segCount {
            let nextAngle = angle + delta
            let cos1 = cos(angle), sin1 = sin(angle)
            let cos2 = cos(nextAngle), sin2 = sin(nextAngle)

            let e1x = cos1 - alpha * sin1
            let e1y = sin1 + alpha * cos1
            let e2x = cos2 + alpha * sin2
            let e2y = sin2 - alpha * cos2

            func mapUnit(_ ux: Double, _ uy: Double) -> Point {
                Point(
                    x: cx + cosPhi * (rx * ux) - sinPhi * (ry * uy),
                    y: cy + sinPhi * (rx * ux) + cosPhi * (ry * uy)
                )
            }

            out.append(.cubicTo(
                c1: mapUnit(e1x, e1y),
                c2: mapUnit(e2x, e2y),
                end: mapUnit(cos2, sin2)
            ))
            angle = nextAngle
        }
        return out
    }

    // MARK: - SVG Attribute Lexers (Lengths, Style, Colors, Transforms — Zero Regexes)

    /// What a percentage refers to when it is neither a width nor a height (SVG 1.1 §7.10).
    private static func diagonal(of viewBox: Point) -> Double {
        ((viewBox.x * viewBox.x + viewBox.y * viewBox.y) / 2).squareRoot()
    }

    /// Parses an SVG length, which may be a percentage of the `viewBox` (SVG 1.1 §7.10).
    private static func parseSVGLength(_ raw: String, percentOf reference: Double) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("%") else { return parseSVGLength(trimmed) }
        return parseSVGLength(String(trimmed.dropLast())).map { $0 / 100 * reference }
    }

    /// Parses an SVG numeric length (`"18"`, `"18px"`, `"18.5pt"`, `"100%"`), returning
    /// `nil` for percentage or unparseable values when used for intrinsic dimensions.
    private static func parseSVGLength(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix("%") else { return nil }
        let scalars = Array(trimmed.unicodeScalars)
        var idx = 0
        if idx < scalars.count && (scalars[idx] == "+" || scalars[idx] == "-") { idx += 1 }
        var sawDigit = false
        while idx < scalars.count && scalars[idx].value >= 0x30 && scalars[idx].value <= 0x39 {
            sawDigit = true
            idx += 1
        }
        if idx < scalars.count && scalars[idx] == "." {
            idx += 1
            while idx < scalars.count && scalars[idx].value >= 0x30 && scalars[idx].value <= 0x39 {
                sawDigit = true
                idx += 1
            }
        }
        guard sawDigit else { return nil }
        if idx < scalars.count && (scalars[idx] == "e" || scalars[idx] == "E") {
            let saved = idx
            idx += 1
            if idx < scalars.count && (scalars[idx] == "+" || scalars[idx] == "-") { idx += 1 }
            var expDigit = false
            while idx < scalars.count && scalars[idx].value >= 0x30 && scalars[idx].value <= 0x39 {
                expDigit = true
                idx += 1
            }
            if !expDigit { idx = saved }
        }
        guard let value = Double(String(String.UnicodeScalarView(scalars[0..<idx]))), value.isFinite else { return nil }
        let unit = String(String.UnicodeScalarView(scalars[idx...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch unit {
        case "", "px": return value
        case "pt": return value * (96.0 / 72.0)
        case "pc": return value * 16.0
        case "em", "rem": return value * 16.0
        case "in": return value * 96.0
        case "cm": return value * (96.0 / 2.54)
        case "mm": return value * (96.0 / 25.4)
        default: return value
        }
    }

    /// Parses a whitespace/comma-separated list of SVG floating-point numbers.
    private static func parseNumberList(_ raw: String) -> [Double] {
        let chars = Array(raw.unicodeScalars)
        let count = chars.count
        var i = 0
        var out: [Double] = []

        while i < count {
            while i < count && (chars[i].value <= 0x20 || chars[i] == ",") { i += 1 }
            guard i < count else { break }
            let start = i
            var hasDigit = false
            if chars[i] == "+" || chars[i] == "-" { i += 1 }
            while i < count && chars[i].value >= 0x30 && chars[i].value <= 0x39 {
                hasDigit = true
                i += 1
            }
            if i < count && chars[i] == "." {
                i += 1
                while i < count && chars[i].value >= 0x30 && chars[i].value <= 0x39 {
                    hasDigit = true
                    i += 1
                }
            }
            guard hasDigit else { break }
            if i < count && (chars[i] == "e" || chars[i] == "E") {
                let saved = i
                i += 1
                if i < count && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                var expDigit = false
                while i < count && chars[i].value >= 0x30 && chars[i].value <= 0x39 {
                    expDigit = true
                    i += 1
                }
                if !expDigit { i = saved }
            }
            if let num = Double(String(String.UnicodeScalarView(chars[start..<i]))), num.isFinite {
                out.append(num)
            }
        }
        return out
    }

    /// Tokenizes an inline CSS `style="prop: val; ..."` attribute into a lowercased map.
    private static func parseInlineCSSDeclarations(_ style: String) -> [String: String] {
        guard !style.isEmpty else { return [:] }
        var map: [String: String] = [:]
        for decl in style.split(separator: ";") {
            guard let colon = decl.firstIndex(of: ":") else { continue }
            let key = decl[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = decl[decl.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !val.isEmpty {
                map[key] = val
            }
        }
        return map
    }

    /// Parses a W3C CSS Color Module Level 3 / SVG 1.1 color token (`#rgb`, `#rgba`,
    /// `#rrggbb`, `#rrggbbaa`, `rgb(...)`, `rgba(...)`, or standard CSS named color).
    private static func parseCSSColor(_ raw: String) -> RGBAColor? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("#") {
            let hex = Array(lower.dropFirst())
            func hexVal(_ c: Character) -> UInt8? {
                guard let v = UInt8(String(c), radix: 16) else { return nil }
                return v
            }
            if hex.count == 3 || hex.count == 4 {
                guard let r = hexVal(hex[0]), let g = hexVal(hex[1]), let b = hexVal(hex[2]) else { return nil }
                let a: Double
                if hex.count == 4, let av = hexVal(hex[3]) {
                    a = Double(av * 17) / 255.0
                } else {
                    a = 1.0
                }
                return RGBAColor(r: r * 17, g: g * 17, b: b * 17, a: a)
            }
            if hex.count == 6 || hex.count == 8 {
                guard let r = UInt8(String(hex[0...1]), radix: 16),
                      let g = UInt8(String(hex[2...3]), radix: 16),
                      let b = UInt8(String(hex[4...5]), radix: 16) else { return nil }
                let a: Double
                if hex.count == 8, let av = UInt8(String(hex[6...7]), radix: 16) {
                    a = Double(av) / 255.0
                } else {
                    a = 1.0
                }
                return RGBAColor(r: r, g: g, b: b, a: a)
            }
            return nil
        }

        if (lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(")),
           let open = lower.firstIndex(of: "("),
           let close = lower.lastIndex(of: ")") {
            let inner = String(lower[lower.index(after: open)..<close])
            let parts = inner.split { $0 == "," || $0 == "/" || $0.isWhitespace }
            /// A number, or a percentage of `whole` (CSS Color Module Level 4 §5.1).
            func value(_ part: Substring, percentOf whole: Double) -> Double? {
                let isPercentage = part.last == "%"
                guard let number = Double(isPercentage ? part.dropLast() : part), number.isFinite else { return nil }
                return isPercentage ? number / 100 * whole : number
            }
            let channels = parts.prefix(3).compactMap { value($0, percentOf: 255) }
                .map { UInt8(clamped($0.rounded(), to: 0...255)) }
            guard channels.count == 3 else { return nil }
            let alpha = parts.count > 3 ? value(parts[3], percentOf: 1) ?? 1 : 1
            return RGBAColor(r: channels[0], g: channels[1], b: channels[2], a: min(max(alpha, 0), 1))
        }

        if lower == "currentcolor" { return .black }
        return namedCSSColors[lower].map {
            RGBAColor(r: UInt8($0 >> 16), g: UInt8($0 >> 8 & 0xFF), b: UInt8($0 & 0xFF), a: 1)
        }
    }

    /// The named colors of CSS (CSS Color Module Level 4 §6.1), as red, green and blue.
    private static let namedCSSColors: [String: UInt32] = [
        "aliceblue": 0xF0F8FF, "antiquewhite": 0xFAEBD7, "aqua": 0x00FFFF, "aquamarine": 0x7FFFD4, "azure": 0xF0FFFF,
        "beige": 0xF5F5DC, "bisque": 0xFFE4C4, "black": 0x000000, "blanchedalmond": 0xFFEBCD, "blue": 0x0000FF,
        "blueviolet": 0x8A2BE2, "brown": 0xA52A2A, "burlywood": 0xDEB887, "cadetblue": 0x5F9EA0,
        "chartreuse": 0x7FFF00, "chocolate": 0xD2691E, "coral": 0xFF7F50, "cornflowerblue": 0x6495ED,
        "cornsilk": 0xFFF8DC, "crimson": 0xDC143C, "cyan": 0x00FFFF, "darkblue": 0x00008B, "darkcyan": 0x008B8B,
        "darkgoldenrod": 0xB8860B, "darkgray": 0xA9A9A9, "darkgreen": 0x006400, "darkgrey": 0xA9A9A9,
        "darkkhaki": 0xBDB76B, "darkmagenta": 0x8B008B, "darkolivegreen": 0x556B2F, "darkorange": 0xFF8C00,
        "darkorchid": 0x9932CC, "darkred": 0x8B0000, "darksalmon": 0xE9967A, "darkseagreen": 0x8FBC8F,
        "darkslateblue": 0x483D8B, "darkslategray": 0x2F4F4F, "darkslategrey": 0x2F4F4F, "darkturquoise": 0x00CED1,
        "darkviolet": 0x9400D3, "deeppink": 0xFF1493, "deepskyblue": 0x00BFFF, "dimgray": 0x696969,
        "dimgrey": 0x696969, "dodgerblue": 0x1E90FF, "firebrick": 0xB22222, "floralwhite": 0xFFFAF0,
        "forestgreen": 0x228B22, "fuchsia": 0xFF00FF, "gainsboro": 0xDCDCDC, "ghostwhite": 0xF8F8FF, "gold": 0xFFD700,
        "goldenrod": 0xDAA520, "gray": 0x808080, "green": 0x008000, "greenyellow": 0xADFF2F, "grey": 0x808080,
        "honeydew": 0xF0FFF0, "hotpink": 0xFF69B4, "indianred": 0xCD5C5C, "indigo": 0x4B0082, "ivory": 0xFFFFF0,
        "khaki": 0xF0E68C, "lavender": 0xE6E6FA, "lavenderblush": 0xFFF0F5, "lawngreen": 0x7CFC00,
        "lemonchiffon": 0xFFFACD, "lightblue": 0xADD8E6, "lightcoral": 0xF08080, "lightcyan": 0xE0FFFF,
        "lightgoldenrodyellow": 0xFAFAD2, "lightgray": 0xD3D3D3, "lightgreen": 0x90EE90, "lightgrey": 0xD3D3D3,
        "lightpink": 0xFFB6C1, "lightsalmon": 0xFFA07A, "lightseagreen": 0x20B2AA, "lightskyblue": 0x87CEFA,
        "lightslategray": 0x778899, "lightslategrey": 0x778899, "lightsteelblue": 0xB0C4DE, "lightyellow": 0xFFFFE0,
        "lime": 0x00FF00, "limegreen": 0x32CD32, "linen": 0xFAF0E6, "magenta": 0xFF00FF, "maroon": 0x800000,
        "mediumaquamarine": 0x66CDAA, "mediumblue": 0x0000CD, "mediumorchid": 0xBA55D3, "mediumpurple": 0x9370DB,
        "mediumseagreen": 0x3CB371, "mediumslateblue": 0x7B68EE, "mediumspringgreen": 0x00FA9A,
        "mediumturquoise": 0x48D1CC, "mediumvioletred": 0xC71585, "midnightblue": 0x191970, "mintcream": 0xF5FFFA,
        "mistyrose": 0xFFE4E1, "moccasin": 0xFFE4B5, "navajowhite": 0xFFDEAD, "navy": 0x000080, "oldlace": 0xFDF5E6,
        "olive": 0x808000, "olivedrab": 0x6B8E23, "orange": 0xFFA500, "orangered": 0xFF4500, "orchid": 0xDA70D6,
        "palegoldenrod": 0xEEE8AA, "palegreen": 0x98FB98, "paleturquoise": 0xAFEEEE, "palevioletred": 0xDB7093,
        "papayawhip": 0xFFEFD5, "peachpuff": 0xFFDAB9, "peru": 0xCD853F, "pink": 0xFFC0CB, "plum": 0xDDA0DD,
        "powderblue": 0xB0E0E6, "purple": 0x800080, "rebeccapurple": 0x663399, "red": 0xFF0000, "rosybrown": 0xBC8F8F,
        "royalblue": 0x4169E1, "saddlebrown": 0x8B4513, "salmon": 0xFA8072, "sandybrown": 0xF4A460,
        "seagreen": 0x2E8B57, "seashell": 0xFFF5EE, "sienna": 0xA0522D, "silver": 0xC0C0C0, "skyblue": 0x87CEEB,
        "slateblue": 0x6A5ACD, "slategray": 0x708090, "slategrey": 0x708090, "snow": 0xFFFAFA,
        "springgreen": 0x00FF7F, "steelblue": 0x4682B4, "tan": 0xD2B48C, "teal": 0x008080, "thistle": 0xD8BFD8,
        "tomato": 0xFF6347, "turquoise": 0x40E0D0, "violet": 0xEE82EE, "wheat": 0xF5DEB3, "white": 0xFFFFFF,
        "whitesmoke": 0xF5F5F5, "yellow": 0xFFFF00, "yellowgreen": 0x9ACD32,
    ]

    /// Parses an SVG 1.1 §7.6 `transform` attribute list (`matrix`, `translate`, `scale`,
    /// `rotate`, `skewX`, `skewY`) left-to-right into a single ``AffineMatrix``.
    private static func parseTransformList(_ raw: String) -> AffineMatrix {
        let chars = Array(raw)
        let count = chars.count
        var i = 0
        var result = AffineMatrix.identity

        while i < count {
            while i < count && (chars[i].isWhitespace || chars[i] == ",") { i += 1 }
            let nameStart = i
            while i < count && chars[i].isLetter { i += 1 }
            let fnName = String(chars[nameStart..<i]).lowercased()
            while i < count && chars[i].isWhitespace { i += 1 }
            guard i < count && chars[i] == "(" else { break }
            i += 1
            let argsStart = i
            while i < count && chars[i] != ")" { i += 1 }
            let args = parseNumberList(String(chars[argsStart..<i]))
            if i < count && chars[i] == ")" { i += 1 }

            let next: AffineMatrix
            switch fnName {
            case "matrix" where args.count >= 6:
                next = AffineMatrix(a: args[0], b: args[1], c: args[2], d: args[3], e: args[4], f: args[5])
            case "translate" where args.count >= 1:
                let tx = args[0]
                let ty = args.count >= 2 ? args[1] : 0.0
                next = AffineMatrix(a: 1, b: 0, c: 0, d: 1, e: tx, f: ty)
            case "scale" where args.count >= 1:
                let sx = args[0]
                let sy = args.count >= 2 ? args[1] : sx
                next = AffineMatrix(a: sx, b: 0, c: 0, d: sy, e: 0, f: 0)
            case "rotate" where args.count >= 1:
                let rad = args[0] * .pi / 180.0
                let cosA = cos(rad), sinA = sin(rad)
                if args.count >= 3 {
                    let cx = args[1], cy = args[2]
                    let t1 = AffineMatrix(a: 1, b: 0, c: 0, d: 1, e: cx, f: cy)
                    let r = AffineMatrix(a: cosA, b: sinA, c: -sinA, d: cosA, e: 0, f: 0)
                    let t2 = AffineMatrix(a: 1, b: 0, c: 0, d: 1, e: -cx, f: -cy)
                    next = t1.concatenating(r).concatenating(t2)
                } else {
                    next = AffineMatrix(a: cosA, b: sinA, c: -sinA, d: cosA, e: 0, f: 0)
                }
            case "skewx" where args.count >= 1:
                next = AffineMatrix(a: 1, b: 0, c: tan(args[0] * .pi / 180.0), d: 1, e: 0, f: 0)
            case "skewy" where args.count >= 1:
                next = AffineMatrix(a: 1, b: tan(args[0] * .pi / 180.0), c: 0, d: 1, e: 0, f: 0)
            default:
                continue
            }
            result = result.concatenating(next)
        }
        return result
    }

    // MARK: - macOS CoreGraphics + ImageIO GIF89a Rasterizer

    #if canImport(ImageIO) && canImport(CoreGraphics)
    /// Renders `scene` into an RGBA `CGContext` and encodes it as CompuServe GIF89a
    /// (`com.compuserve.gif`) via `CGImageDestination`.
    private static func rasterizeWithCoreGraphicsToGIF(scene: ParsedScene) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: scene.pixelWidth,
            height: scene.pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        if scene.shapes.isEmpty {
            // Render a subtle 1px-bordered Classic placeholder box so text-only or
            // unsupported SVGs never appear as broken image icons in vintage browsers.
            let w = CGFloat(scene.pixelWidth)
            let h = CGFloat(scene.pixelHeight)
            ctx.setFillColor(red: 0.93, green: 0.93, blue: 0.93, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setStrokeColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
            ctx.setLineWidth(1.0)
            ctx.stroke(CGRect(x: 0.5, y: 0.5, width: max(0, w - 1), height: max(0, h - 1)))
        } else {
            // Flip CGContext Y axis so origin is top-left (matching W3C SVG 1.1 §7.3),
            // then map viewBox onto (pixelWidth, pixelHeight).
            ctx.translateBy(x: 0, y: CGFloat(scene.pixelHeight))
            ctx.scaleBy(x: 1, y: -1)
            let viewport = scene.viewport
            ctx.concatenate(CGAffineTransform(
                a: CGFloat(viewport.a), b: 0, c: 0, d: CGFloat(viewport.d),
                tx: CGFloat(viewport.e), ty: CGFloat(viewport.f)
            ))

            for shape in scene.shapes {
                if WorkLimit.isOver { return nil }
                ctx.saveGState()
                let t = shape.transform
                ctx.concatenate(CGAffineTransform(
                    a: CGFloat(t.a), b: CGFloat(t.b),
                    c: CGFloat(t.c), d: CGFloat(t.d),
                    tx: CGFloat(t.e), ty: CGFloat(t.f)
                ))

                let cgPath = CGMutablePath()
                for seg in shape.segments {
                    switch seg {
                    case .moveTo(let p):
                        cgPath.move(to: CGPoint(x: p.x, y: p.y))
                    case .lineTo(let p):
                        cgPath.addLine(to: CGPoint(x: p.x, y: p.y))
                    case .quadTo(let ctrl, let end):
                        cgPath.addQuadCurve(to: CGPoint(x: end.x, y: end.y), control: CGPoint(x: ctrl.x, y: ctrl.y))
                    case .cubicTo(let c1, let c2, let end):
                        cgPath.addCurve(
                            to: CGPoint(x: end.x, y: end.y),
                            control1: CGPoint(x: c1.x, y: c1.y),
                            control2: CGPoint(x: c2.x, y: c2.y)
                        )
                    case .closePath:
                        cgPath.closeSubpath()
                    }
                }

                if let fill = shape.fill {
                    ctx.addPath(cgPath)
                    ctx.setFillColor(
                        red: CGFloat(fill.r) / 255.0,
                        green: CGFloat(fill.g) / 255.0,
                        blue: CGFloat(fill.b) / 255.0,
                        alpha: CGFloat(fill.a)
                    )
                    ctx.fillPath(using: shape.evenOddFill ? .evenOdd : .winding)
                }

                if let stroke = shape.stroke, shape.strokeWidth > 0 {
                    ctx.addPath(cgPath)
                    ctx.setStrokeColor(
                        red: CGFloat(stroke.r) / 255.0,
                        green: CGFloat(stroke.g) / 255.0,
                        blue: CGFloat(stroke.b) / 255.0,
                        alpha: CGFloat(stroke.a)
                    )
                    ctx.setLineWidth(CGFloat(shape.strokeWidth))
                    ctx.strokePath()
                }

                ctx.restoreGState()
            }
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, "com.compuserve.gif" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest), outData.length > 0 else {
            return nil
        }
        return outData as Data
    }
    #endif

    // MARK: - Pure-Swift Cross-Platform Software Rasterizer (Linux / WASI)

    /// Pure-Swift scanline polygon & stroke rasterizer producing non-premultiplied RGBA
    /// bytes (`width * height * 4`) with zero platform framework dependencies.
    static func rasterizeSoftwareRGBA(scene: ParsedScene, maxRasterWork: Int = maxRasterWork) -> [UInt8] {
        var canvas = SoftwareCanvas(width: scene.pixelWidth, height: scene.pixelHeight, maxWork: maxRasterWork)
        guard !scene.shapes.isEmpty else {
            canvas.drawPlaceholder()
            return canvas.buf
        }
        for shape in scene.shapes {
            let matrix = scene.viewport.concatenating(shape.transform)
            if WorkLimit.isOver || !canvas.draw(shape, transform: matrix) { break }
        }
        return canvas.buf
    }

    /// An RGBA image that shapes are drawn on, within a limit of work.
    private struct SoftwareCanvas {
        let w: Int
        let h: Int
        private(set) var buf: [UInt8]
        private let maxWork: Int
        // Pixels and edges looked at so far. A small file can ask for hours of drawing (many
        // overlapping shapes over the whole image); what is done when the budget ends is used.
        private var work = 0

        init(width: Int, height: Int, maxWork: Int) {
            w = width
            h = height
            buf = [UInt8](repeating: 0, count: width * height * 4)
            self.maxWork = maxWork
        }

        private mutating func blendPixel(x: Int, y: Int, color: RGBAColor) {
            guard x >= 0 && x < w && y >= 0 && y < h else { return }
            let sa = color.a
            if sa <= 0.001 { return }
            let off = (y * w + x) * 4
            let da = Double(buf[off + 3]) / 255.0
            let outA = sa + da * (1.0 - sa)
            if outA <= 1e-6 { return }
            let r = (Double(color.r) * sa + Double(buf[off]) * da * (1.0 - sa)) / outA
            let g = (Double(color.g) * sa + Double(buf[off + 1]) * da * (1.0 - sa)) / outA
            let b = (Double(color.b) * sa + Double(buf[off + 2]) * da * (1.0 - sa)) / outA
            buf[off] = UInt8(clamped(r.rounded(), to: 0...255))
            buf[off + 1] = UInt8(clamped(g.rounded(), to: 0...255))
            buf[off + 2] = UInt8(clamped(b.rounded(), to: 0...255))
            buf[off + 3] = UInt8(clamped((outA * 255.0).rounded(), to: 0...255))
        }

        /// Fills the image with a gray box, for a picture without any shapes that can be drawn.
        mutating func drawPlaceholder() {
            let fill = RGBAColor(r: 238, g: 238, b: 238, a: 1.0)
            let border = RGBAColor(r: 128, g: 128, b: 128, a: 1.0)
            for y in 0..<h {
                for x in 0..<w {
                    let isEdge = (x == 0 || y == 0 || x == w - 1 || y == h - 1)
                    blendPixel(x: x, y: y, color: isEdge ? border : fill)
                }
            }
        }

        /// Draws the inside and the outline of a shape. Returns false when the work limit is reached.
        mutating func draw(_ shape: DrawableShape, transform matrix: AffineMatrix) -> Bool {
            let subpaths = SVGRasterizer.flattenPathSegments(shape.segments, transform: matrix)
            if let fillColor = shape.fill, !fill(subpaths, evenOdd: shape.evenOddFill, color: fillColor) { return false }
            if let strokeColor = shape.stroke, shape.strokeWidth > 0 {
                let halfWidth = max(0.5, shape.strokeWidth * matrix.approximateScale * 0.5)
                return stroke(subpaths, halfWidth: halfWidth, color: strokeColor)
            }
            return true
        }

        /// One side of a polygon, from top to bottom.
        private struct Edge {
            var yMin: Double
            var yMax: Double
            var xAtYMin: Double
            var invSlope: Double
            var direction: Int
        }

        private static func edges(of subpaths: [FlattenedSubpath]) -> [Edge] {
            var edges: [Edge] = []
            for sub in subpaths where sub.points.count >= 3 {
                let pts = sub.points
                for idx in 0..<pts.count {
                    let p0 = pts[idx]
                    let p1 = pts[(idx + 1) % pts.count]
                    if abs(p1.y - p0.y) < 1e-6 { continue }
                    if p0.y < p1.y {
                        edges.append(Edge(
                            yMin: p0.y, yMax: p1.y,
                            xAtYMin: p0.x,
                            invSlope: (p1.x - p0.x) / (p1.y - p0.y),
                            direction: 1
                        ))
                    } else {
                        edges.append(Edge(
                            yMin: p1.y, yMax: p0.y,
                            xAtYMin: p1.x,
                            invSlope: (p0.x - p1.x) / (p0.y - p1.y),
                            direction: -1
                        ))
                    }
                }
            }
            return edges
        }

        /// Fills polygons line by line, by the even-odd or the nonzero winding rule.
        private mutating func fill(_ subpaths: [FlattenedSubpath], evenOdd: Bool, color: RGBAColor) -> Bool {
            let edges = Self.edges(of: subpaths)
            guard !edges.isEmpty else { return true }
            var crossings: [(x: Double, dir: Int)] = []
            for py in 0..<h {
                work += edges.count + w
                if work > maxWork || WorkLimit.isOver { return false }
                let scanY = Double(py) + 0.5
                crossings.removeAll(keepingCapacity: true)
                for edge in edges where scanY >= edge.yMin && scanY < edge.yMax {
                    let x = edge.xAtYMin + (scanY - edge.yMin) * edge.invSlope
                    crossings.append((x, edge.direction))
                }
                guard !crossings.isEmpty else { continue }
                crossings.sort { $0.x < $1.x }

                var winding = 0
                for idx in 0..<(crossings.count - 1) {
                    winding += crossings[idx].dir
                    guard evenOdd ? idx % 2 == 0 : winding != 0 else { continue }
                    let xStart = clamped(ceil(crossings[idx].x - 0.5), to: 0...w)
                    let xEnd = clamped(floor(crossings[idx + 1].x - 0.5), to: -1...(w - 1))
                    if xStart <= xEnd {
                        for px in xStart...xEnd {
                            blendPixel(x: px, y: py, color: color)
                        }
                    }
                }
            }
            return true
        }

        /// Draws thick lines along the sides of polygons.
        private mutating func stroke(_ subpaths: [FlattenedSubpath], halfWidth: Double, color: RGBAColor) -> Bool {
            let radiusCeil = clamped(ceil(halfWidth), to: 1...Int(Int32.max))
            for sub in subpaths where sub.points.count >= 2 {
                let pts = sub.points
                let edgeCount = sub.closed ? pts.count : pts.count - 1
                for idx in 0..<edgeCount {
                    let p0 = pts[idx]
                    let p1 = pts[(idx + 1) % pts.count]
                    let dx = p1.x - p0.x
                    let dy = p1.y - p0.y
                    let len2 = dx * dx + dy * dy
                    let minX = clamped(floor(min(p0.x, p1.x) - halfWidth), to: 0...w)
                    let maxX = clamped(ceil(max(p0.x, p1.x) + halfWidth), to: -1...(w - 1))
                    let minY = clamped(floor(min(p0.y, p1.y) - halfWidth), to: 0...h)
                    let maxY = clamped(ceil(max(p0.y, p1.y) + halfWidth), to: -1...(h - 1))
                    if minX > maxX || minY > maxY { continue }
                    work += (maxX - minX + 1) * (maxY - minY + 1)
                    if work > maxWork || WorkLimit.isOver { return false }
                    let maxDist2 = halfWidth * halfWidth
                    for py in minY...maxY {
                        let cy = Double(py) + 0.5
                        for px in minX...maxX {
                            let cx = Double(px) + 0.5
                            let t = len2 > 1e-9 ? max(0.0, min(1.0, ((cx - p0.x) * dx + (cy - p0.y) * dy) / len2)) : 0.0
                            let projX = p0.x + t * dx
                            let projY = p0.y + t * dy
                            let d2 = (cx - projX) * (cx - projX) + (cy - projY) * (cy - projY)
                            if d2 <= maxDist2 || (radiusCeil <= 1 && d2 <= 0.5) {
                                blendPixel(x: px, y: py, color: color)
                            }
                        }
                    }
                }
            }
            return true
        }
    }

    private struct FlattenedSubpath {
        var points: [Point]
        var closed: Bool
    }

    /// Subdivides quadratic and cubic Bezier curves into polyline vertices in pixel space.
    private static func flattenPathSegments(_ segments: [PathSegment], transform: AffineMatrix) -> [FlattenedSubpath] {
        var subpaths: [FlattenedSubpath] = []
        var current: [Point] = []
        var curPt = Point(x: 0, y: 0)

        for seg in segments {
            switch seg {
            case .moveTo(let raw):
                if !current.isEmpty {
                    subpaths.append(FlattenedSubpath(points: current, closed: false))
                    current = []
                }
                let p = transform.apply(to: raw)
                current.append(p)
                curPt = p

            case .lineTo(let raw):
                let p = transform.apply(to: raw)
                if current.isEmpty { current.append(curPt) }
                current.append(p)
                curPt = p

            case .quadTo(let rawCtrl, let rawEnd):
                let p0 = curPt
                let p1 = transform.apply(to: rawCtrl)
                let p2 = transform.apply(to: rawEnd)
                let steps = 12
                for step in 1...steps {
                    let t = Double(step) / Double(steps)
                    let mt = 1.0 - t
                    let x = mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x
                    let y = mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y
                    current.append(Point(x: x, y: y))
                }
                curPt = p2

            case .cubicTo(let rawC1, let rawC2, let rawEnd):
                let p0 = curPt
                let p1 = transform.apply(to: rawC1)
                let p2 = transform.apply(to: rawC2)
                let p3 = transform.apply(to: rawEnd)
                let steps = 16
                for step in 1...steps {
                    let t = Double(step) / Double(steps)
                    let mt = 1.0 - t
                    let mt2 = mt * mt
                    let t2 = t * t
                    let x = mt2 * mt * p0.x + 3 * mt2 * t * p1.x + 3 * mt * t2 * p2.x + t2 * t * p3.x
                    let y = mt2 * mt * p0.y + 3 * mt2 * t * p1.y + 3 * mt * t2 * p2.y + t2 * t * p3.y
                    current.append(Point(x: x, y: y))
                }
                curPt = p3

            case .closePath:
                if !current.isEmpty {
                    subpaths.append(FlattenedSubpath(points: current, closed: true))
                    curPt = current[0]
                    current = []
                }
            }
        }
        if !current.isEmpty {
            subpaths.append(FlattenedSubpath(points: current, closed: false))
        }
        return subpaths
    }

    // MARK: - Pure-Swift CompuServe GIF89a LZW Encoder (GIF89a Specification Appendix F)

    /// Encodes an RGBA pixel buffer (`width * height * 4`) into a spec-compliant
    /// CompuServe GIF89a byte stream (CompuServe GIF89a Specification §17–§24 &
    /// Appendix F variable-length LZW compression).
    static func encodeGIF89a(rgba: [UInt8], width: Int, height: Int) -> Data {
        let w = max(1, min(65535, width))
        let h = max(1, min(65535, height))
        let pixelCount = w * h
        let transparentIndex: UInt8 = 255

        let (paletteRGB, indices, hasTransparency) = quantize(rgba, pixelCount: pixelCount, transparentIndex: transparentIndex)

        // 1. Emit GIF89a Header (§17) + Logical Screen Descriptor (§18) + Global Color Table (§19).
        var out = Data()
        out.reserveCapacity(1024 + pixelCount)
        out.append(contentsOf: [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]) // "GIF89a"
        out.append(UInt8(w & 0xFF))
        out.append(UInt8((w >> 8) & 0xFF))
        out.append(UInt8(h & 0xFF))
        out.append(UInt8((h >> 8) & 0xFF))
        out.append(0xF7) // GCT=1, colorRes=7 (8-bit), sort=0, size=7 (256 entries)
        out.append(hasTransparency ? transparentIndex : 0x00)
        out.append(0x00) // pixel aspect ratio

        for (r, g, b) in paletteRGB {
            out.append(r)
            out.append(g)
            out.append(b)
        }

        // 2. Emit Graphic Control Extension (§23) when transparency is present.
        if hasTransparency {
            out.append(contentsOf: [
                0x21, 0xF9, 0x04, // Extension Introducer, GCE Label, Block Size = 4
                0x01,             // Packed: Transparent Color Flag = 1
                0x00, 0x00,       // Delay Time = 0
                transparentIndex, // Transparent Color Index = 255
                0x00,             // Block Terminator
            ])
        }

        // 3. Emit Image Descriptor (§20).
        out.append(0x2C) // Image Separator
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // Left=0, Top=0
        out.append(UInt8(w & 0xFF))
        out.append(UInt8((w >> 8) & 0xFF))
        out.append(UInt8(h & 0xFF))
        out.append(UInt8((h >> 8) & 0xFF))
        out.append(0x00) // No LCT, not interlaced

        // 4. Emit Table-Based Image Data (§22 & Appendix F LZW Compression, minCodeSize = 8).
        let minCodeSize: UInt8 = 8
        out.append(minCodeSize)
        let lzwBytes = lzwCompressGIF(indices: indices, minCodeSize: Int(minCodeSize))

        // Partition LZW stream into GIF Data Sub-blocks (§15, <= 255 bytes each).
        var cursor = 0
        while cursor < lzwBytes.count {
            let chunkLen = min(255, lzwBytes.count - cursor)
            out.append(UInt8(chunkLen))
            out.append(contentsOf: lzwBytes[cursor..<(cursor + chunkLen)])
            cursor += chunkLen
        }
        out.append(0x00) // Block Terminator

        // 5. Emit GIF Trailer (§27).
        out.append(0x3B)
        return out
    }

    /// Chooses up to 256 colors for an image and the color number of each pixel.
    ///
    /// Index 255 is reserved for transparency.
    /// Exact colors are preserved when the image uses <= 255 distinct RGB colors
    /// (standard for vector SVG logos like `y18.svg`); otherwise falls back to a
    /// 6x6x6 web-safe RGB cube (216 colors) + 39-step grayscale ramp.
    private static func quantize(
        _ rgba: [UInt8], pixelCount: Int, transparentIndex: UInt8
    ) -> (palette: [(UInt8, UInt8, UInt8)], indices: [UInt8], hasTransparency: Bool) {
        var paletteRGB: [(UInt8, UInt8, UInt8)] = []
        paletteRGB.reserveCapacity(256)
        var exactLookup: [UInt32: UInt8] = [:]
        var hasTransparency = false
        var overflowedExact = false

        for p in 0..<pixelCount {
            let off = p * 4
            guard off + 3 < rgba.count else { break }
            let a = rgba[off + 3]
            if a < 128 {
                hasTransparency = true
                continue
            }
            if !overflowedExact {
                let key = (UInt32(rgba[off]) << 16) | (UInt32(rgba[off + 1]) << 8) | UInt32(rgba[off + 2])
                if exactLookup[key] == nil {
                    if paletteRGB.count < 255 {
                        let idx = UInt8(paletteRGB.count)
                        paletteRGB.append((rgba[off], rgba[off + 1], rgba[off + 2]))
                        exactLookup[key] = idx
                    } else {
                        overflowedExact = true
                    }
                }
            }
        }

        var indices = [UInt8](repeating: 0, count: pixelCount)
        if !overflowedExact {
            while paletteRGB.count < 256 {
                paletteRGB.append((0, 0, 0))
            }
            for p in 0..<pixelCount {
                let off = p * 4
                guard off + 3 < rgba.count else { break }
                if rgba[off + 3] < 128 {
                    indices[p] = transparentIndex
                } else {
                    let key = (UInt32(rgba[off]) << 16) | (UInt32(rgba[off + 1]) << 8) | UInt32(rgba[off + 2])
                    indices[p] = exactLookup[key] ?? 0
                }
            }
        } else {
            // 6x6x6 = 216 uniform RGB cube (indices 0..215) + 39 black slots + transparent 255.
            paletteRGB.removeAll(keepingCapacity: true)
            for ri in 0..<6 {
                for gi in 0..<6 {
                    for bi in 0..<6 {
                        paletteRGB.append((UInt8(ri * 51), UInt8(gi * 51), UInt8(bi * 51)))
                    }
                }
            }
            while paletteRGB.count < 256 {
                paletteRGB.append((0, 0, 0))
            }
            for p in 0..<pixelCount {
                let off = p * 4
                guard off + 3 < rgba.count else { break }
                if rgba[off + 3] < 128 {
                    indices[p] = transparentIndex
                } else {
                    let ri = (Int(rgba[off]) * 5 + 127) / 255
                    let gi = (Int(rgba[off + 1]) * 5 + 127) / 255
                    let bi = (Int(rgba[off + 2]) * 5 + 127) / 255
                    indices[p] = UInt8(ri * 36 + gi * 6 + bi)
                }
            }
        }
        return (paletteRGB, indices, hasTransparency)
    }

    /// CompuServe GIF89a Appendix F variable-length-code LSB-first LZW compressor.
    private static func lzwCompressGIF(indices: [UInt8], minCodeSize: Int) -> [UInt8] {
        let clearCode = 1 << minCodeSize
        let eoiCode = clearCode + 1
        var codeSize = minCodeSize + 1
        var nextCode = eoiCode + 1

        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(indices.count / 2 + 16)

        func emit(_ code: Int) {
            bitBuffer |= UInt32(code) << bitCount
            bitCount += codeSize
            while bitCount >= 8 {
                bytes.append(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
            }
        }

        emit(clearCode)
        guard let first = indices.first else {
            emit(eoiCode)
            if bitCount > 0 { bytes.append(UInt8(bitBuffer & 0xFF)) }
            return bytes
        }

        var table: [UInt32: Int] = [:]
        table.reserveCapacity(4096)
        var prefix = Int(first)

        for idx in 1..<indices.count {
            let k = Int(indices[idx])
            let key = (UInt32(prefix) << 8) | UInt32(k)
            if let existing = table[key] {
                prefix = existing
            } else {
                emit(prefix)
                if nextCode < 4096 {
                    table[key] = nextCode
                    nextCode += 1
                    if nextCode > (1 << codeSize) && codeSize < 12 {
                        codeSize += 1
                    }
                } else {
                    emit(clearCode)
                    table.removeAll(keepingCapacity: true)
                    codeSize = minCodeSize + 1
                    nextCode = eoiCode + 1
                }
                prefix = k
            }
        }

        emit(prefix)
        emit(eoiCode)
        if bitCount > 0 {
            bytes.append(UInt8(bitBuffer & 0xFF))
        }
        return bytes
    }
}
#endif
