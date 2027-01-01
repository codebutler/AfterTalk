import Testing
@testable import AfterTalkGUI

@Suite("ClassicSoftwareLinks Flow Wrapping")
@MainActor
struct ClassicSoftwareLinksTests {
    @Test("Keeps all tokens on one line when they fit within maxWidth")
    func singleLineFit() {
        let lines = ClassicSoftwareLinks.wrapTokenLines(
            widths: [90, 110, 140],
            spacing: 4,
            maxWidth: 400
        )
        #expect(lines == [[0, 1, 2]])
    }

    @Test("Wraps cleanly onto multiple lines when width is tight or font scales up")
    func wrapsWhenNarrowOrLargerFont() {
        // Total = 100 + 4 + 120 + 4 + 110 + 4 + 70 = 412 > 240
        let lines = ClassicSoftwareLinks.wrapTokenLines(
            widths: [100, 120, 110, 70],
            spacing: 4,
            maxWidth: 240
        )
        #expect(lines == [[0, 1], [2, 3]])
    }

    @Test("Single token wider than maxWidth stays on its own line without producing empty lines")
    func oversizedTokenDoesNotLoopOrCreateBlankLines() {
        let lines = ClassicSoftwareLinks.wrapTokenLines(
            widths: [40, 260, 50],
            spacing: 4,
            maxWidth: 120
        )
        #expect(lines == [[0], [1], [2]])
    }

    @Test("Empty input returns no lines")
    func emptyTokens() {
        #expect(ClassicSoftwareLinks.wrapTokenLines(widths: [], spacing: 4, maxWidth: 200).isEmpty)
    }
}
