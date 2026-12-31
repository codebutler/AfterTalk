#if os(Linux)
import CImGui
import Testing
@testable import SwiftImGui

@MainActor
struct LinuxRecentResizeTests {
    private let resize = RecentResize(from: ImVec2(420, 160), to: ImVec2(600, 466), deadline: 0)

    @Test("A window back at its old size has lost the resize")
    func backAtOldSize() {
        #expect(resize.wasUndone(currentSize: ImVec2(420, 160)))
        #expect(resize.wasUndone(currentSize: ImVec2(420.4, 159.8)))
    }

    @Test("The new size and any other size are left alone")
    func otherSizes() {
        #expect(!resize.wasUndone(currentSize: ImVec2(600, 466)))
        #expect(!resize.wasUndone(currentSize: ImVec2(420, 466)))
        #expect(!resize.wasUndone(currentSize: ImVec2(700, 500)))
    }

    @Test("A resize to the same size cannot be lost")
    func sameSize() {
        let same = RecentResize(from: ImVec2(420, 160), to: ImVec2(420, 160), deadline: 0)
        #expect(!same.wasUndone(currentSize: ImVec2(420, 160)))
    }
}
#endif
