// MenuOriginTests.swift
// SwiftImGuiTests

import CImGui
@testable import SwiftImGui
import Testing

@Suite("Where a bevel button's menu opens")
struct MenuOriginTests {
    @Test(arguments: [
        (ImVec2(300, 100), ImVec2(100, 100)),  // Below the button, right edges in line
        (ImVec2(300, 500), ImVec2(100, 178)),  // Above it: the button is 22 high, the menu 300
        (ImVec2(150, 100), ImVec2(0, 100)),    // Not beyond the left edge
        (ImVec2(300, 310), ImVec2(100, 300)),  // No room below or above
    ])
    func staysOnTheSurface(anchor: ImVec2, expected: ImVec2) {
        let origin = PlatinumBevelButton.menuOrigin(
            anchor: anchor, pivot: 1, buttonHeight: 22, size: ImVec2(200, 300), limit: ImVec2(800, 600)
        )
        #expect(origin.x == expected.x && origin.y == expected.y)
    }
}
