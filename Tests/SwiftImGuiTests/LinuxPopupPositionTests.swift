#if os(Linux)
import CImGui
import Testing
@testable import SwiftImGui

@MainActor
struct LinuxPopupPositionTests {
    @Test("A menu opened before the pointer entered a window does not crash")
    func noMousePosition() {
        let none = -Float.greatestFiniteMagnitude
        #expect(LinuxNativeWindowHost.popupOffset(ImVec2(none, none)) == (0, 0))
        #expect(LinuxNativeWindowHost.popupOffset(ImVec2(.nan, .infinity)) == (0, 0))
        #expect(LinuxNativeWindowHost.popupOffset(ImVec2(-12.4, 40.6)) == (-12, 41))
    }
}
#endif
