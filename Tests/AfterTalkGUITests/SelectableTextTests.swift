// SelectableTextTests.swift
// AfterTalkGUITests

import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("Selectable text")
struct SelectableTextTests {
    @Test("Finds how many characters fit on a line", arguments: [0, 1, 5, 63, 64, 65, 127, 128, 129, 1000])
    func longestPrefix(count: Int) {
        for limit in [0, 1, 5, 63, 64, 65, 128, 129, 999, 1000, 5000] {
            #expect(SelectableText.longestPrefix(of: count) { $0 <= limit } == min(count, limit))
        }
    }

    /// A file can be one long word, such as Base64. Measuring the rest of it for every line froze the app.
    @Test("Looks only at characters near the end of the line")
    func boundedMeasuring() {
        var measured = 0
        _ = SelectableText.longestPrefix(of: 256 * 1024) {
            measured += $0
            return $0 <= 80
        }
        #expect(measured < 1000)
    }
}

@MainActor
@Suite("Agent instructions")
struct MCPAgentInstructionsStateTests {
    @Test("Shows the first snippet when the selected one is gone")
    func missingSnippet() {
        let state = MCPAgentInstructionsState()
        state.selectSnippet(2)
        #expect(state.shownSnippet(of: 3) == 2)
        #expect(state.shownSnippet(of: 2) == 0)
    }
}
