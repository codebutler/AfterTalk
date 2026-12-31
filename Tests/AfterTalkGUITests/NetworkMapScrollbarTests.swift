// NetworkMapScrollbarTests.swift
// AfterTalkGUITests

import Testing
@testable import AfterTalkGUI

@Suite("Network Map scrollbars")
struct NetworkMapScrollbarTests {
    /// A 752x524 window at 0,0. WDEF 64 draws black lines at width - 7 (frame), height - 7 (frame),
    /// width - 22 (grow box) and height - 22 (bottom bar).
    private let viewport = (minX: Float(6), minY: Float(80), maxX: Float(745), maxY: Float(502))

    private func bar(_ axis: NetworkMapScrollbar.Axis, view: ClosedRange<Float> = 25...75) -> NetworkMapScrollbar {
        NetworkMapScrollbar(axis: axis, viewport: viewport, content: 0...100, view: view)
    }

    @Test("Outlines lie exactly on the window's own lines")
    func sharedLines() {
        let vertical = bar(.vertical)
        #expect(vertical.minX == 752 - 22)
        #expect(vertical.maxX - 1 == 752 - 7)
        #expect(vertical.minY == 79)
        #expect(vertical.maxY - 1 == 524 - 22)

        let horizontal = bar(.horizontal)
        #expect(horizontal.minX == 5)
        #expect(horizontal.minY == 524 - 22)
        #expect(horizontal.maxY - 1 == 524 - 7)
        #expect(horizontal.maxX - 1 == 752 - 22)
    }

    @Test("Both arrows are at the end of the bar", arguments: [NetworkMapScrollbar.Axis.vertical, .horizontal])
    func arrows(axis: NetworkMapScrollbar.Axis) {
        let bar = bar(axis)
        let start = axis == .vertical ? bar.minY : bar.minX
        let end = axis == .vertical ? bar.maxY : bar.maxX
        #expect(bar.press(at: end - 1) == .arrow(1))
        #expect(bar.press(at: end - 16) == .arrow(1))
        #expect(bar.press(at: end - 17) == .arrow(-1))
        #expect(bar.press(at: end - 31) == .arrow(-1))
        #expect(bar.press(at: end - 32) == .page(1))
        #expect(bar.press(at: start) == .page(-1))
        #expect(bar.press(at: (start + end - 30) / 2) == .thumb)
    }

    @Test("Dragging the thumb stops at the ends of the map")
    func dragging() {
        let bar = bar(.vertical)
        #expect(bar.pan(from: 50, draggedBy: 0) == 50)
        #expect(bar.pan(from: 50, draggedBy: bar.trackLength * 0.1) == 60)
        #expect(bar.pan(from: 50, draggedBy: 10_000) == 75)
        #expect(bar.pan(from: 50, draggedBy: -10_000) == 25)
    }

    @Test("A tiny visible part still gets a thumb that can be grabbed")
    func smallestThumb() {
        let bar = bar(.vertical, view: 0...0.1)
        #expect(bar.thumb == bar.minY...(bar.minY + 16))
    }
}
