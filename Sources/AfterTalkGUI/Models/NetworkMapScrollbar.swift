// NetworkMapScrollbar.swift
// AfterTalkGUI
//
// Position and click areas of the Network Map's two scrollbars. The map pans its own camera
// instead of scrolling a Dear ImGui child window, so it places its scrollbars itself.

/// One Network Map scrollbar, in screen points, as `platinum_draw_scrollbar` (CDEF 24) draws it.
///
/// A CDEF 24 scrollbar is 16pt thick including its own 1px black outline. Inside a resizable
/// WDEF 64 window that outline lies exactly on lines the window already draws: the inner window
/// frame, the line below the toolbar, the line above the bottom bar, and the left edge of the
/// grow box. The bar therefore reaches 1pt past the map viewport, or the lines would show double
/// or leave a gap.
struct NetworkMapScrollbar: Equatable {
    enum Axis: Equatable {
        case vertical
        case horizontal
    }

    /// What a mouse press on the bar does. Directions are -1 (up/left) or +1 (down/right).
    enum Press: Equatable {
        case arrow(Float)
        case page(Float)
        case thumb
    }

    /// 15pt grow box / bottom bar of WDEF 64 (`platinum_wdef.cpp`: lines at `s - 22` and `s - 7`).
    static let growBoxSize: Float = 15
    /// `ARROW_SIZE` in `platinum_cdef.cpp`. Both arrows sit at the bottom/right end of the bar.
    static let arrowSize: Float = 16
    /// `MIN_THUMB_SIZE` in `platinum_cdef.cpp`.
    static let minThumbSize: Float = 16

    let axis: Axis
    let minX: Float
    let minY: Float
    let maxX: Float
    let maxY: Float
    /// Visible part of the scrollable range, 0...1.
    let grabMin: Float
    let grabMax: Float
    /// Scrollable range (map content and current view together) in map coordinates.
    let rangeMin: Float
    let rangeMax: Float
    /// Length of the visible part in map coordinates.
    let viewSpan: Float

    /// - Parameters:
    ///   - viewport: Map area inside the window frame: top edge just below the toolbar's line,
    ///     right edge on the frame's inner black line, bottom edge on the line above the bottom bar.
    ///   - content: Extent of the map along `axis`, in map coordinates.
    ///   - view: Visible extent along `axis`, in map coordinates.
    init(
        axis: Axis,
        viewport: (minX: Float, minY: Float, maxX: Float, maxY: Float),
        content: ClosedRange<Float>,
        view: ClosedRange<Float>
    ) {
        self.axis = axis
        let growBoxX = viewport.maxX - Self.growBoxSize
        switch axis {
        case .vertical:
            minX = growBoxX
            minY = viewport.minY - 1
            maxX = viewport.maxX + 1
            maxY = viewport.maxY + 1
        case .horizontal:
            minX = viewport.minX - 1
            minY = viewport.maxY
            maxX = growBoxX + 1
            maxY = viewport.maxY + Self.growBoxSize + 1
        }
        rangeMin = min(content.lowerBound, view.lowerBound)
        rangeMax = max(content.upperBound, view.upperBound)
        let total = max(1, rangeMax - rangeMin)
        grabMin = min(1, max(0, (view.lowerBound - rangeMin) / total))
        grabMax = min(1, max(0, (view.upperBound - rangeMin) / total))
        viewSpan = view.upperBound - view.lowerBound
    }

    func contains(x: Float, y: Float) -> Bool {
        x >= minX && x < maxX && y >= minY && y < maxY
    }

    private var start: Float { axis == .vertical ? minY : minX }
    private var end: Float { axis == .vertical ? maxY : maxX }

    /// Length the thumb moves in. The two arrows and the track share their 1px black lines.
    var trackLength: Float {
        max(1, end - start - (Self.arrowSize * 2 - 2))
    }

    /// The points the thumb covers, along `axis`: the same whole points, cut off the same way, as
    /// `_draw_vertical_scrollbar` and `_draw_horizontal_scrollbar` in `platinum_cdef.cpp`.
    var thumb: Range<Float> {
        let start = start.rounded()
        let track = max(1, end.rounded() - start - (Self.arrowSize * 2 - 2))
        var top = (grabMin * track).rounded(.towardZero)
        var size = (grabMax * track).rounded(.towardZero) - top
        if size < Self.minThumbSize {
            size = Self.minThumbSize
            top = ((grabMin + grabMax) * 0.5 * track).rounded(.towardZero) - size * 0.5
        }
        top = min(max(top, 0), max(0, track - size))
        return (start + top)..<(start + top + size)
    }

    /// What a press at `position` (y for the vertical bar, x for the horizontal one) does.
    func press(at position: Float) -> Press {
        if position >= end - Self.arrowSize { return .arrow(1) }
        if position >= end - (Self.arrowSize * 2 - 1) { return .arrow(-1) }
        if thumb.contains(position) { return .thumb }
        return .page(position < thumb.lowerBound ? -1 : 1)
    }

    /// Camera center after dragging the thumb by `distance` points from a camera at `startPan`.
    func pan(from startPan: Float, draggedBy distance: Float) -> Float {
        let target = startPan + distance / trackLength * max(1, rangeMax - rangeMin)
        return min(rangeMax - viewSpan * 0.5, max(rangeMin + viewSpan * 0.5, target))
    }
}
