import Foundation
import Testing
@testable import AfterTalkGUI

@Suite struct AppleScriptCommandTests {
    @Test func textsStayOutOfTheScript() {
        let body = "A \"quoted\" \\ text & more"
        let arguments = AppleScriptCommand.notification(title: "Title", body: body)
        #expect(arguments.suffix(2) == ["Title", body])
        #expect(arguments.dropLast(2) == AppleScriptCommand.notification(title: "Other", body: "").dropLast(2))
        #expect(AppleScriptCommand.administratorShell("true").last == "true")
    }

    #if os(macOS)
    /// Runs a script of the same form that gives the texts back instead of showing them.
    @Test func osascriptReadsTheTextsUnchanged() throws {
        let texts = ["AfterTalk Peer Request", "-A \"quoted\" \\ text & more — „ü“"]
        var arguments = AppleScriptCommand.notification(title: texts[0], body: texts[1])
        let script = try #require(arguments.firstIndex { $0.hasPrefix("display notification") })
        arguments[script] = "return (item 1 of argv) & linefeed & (item 2 of argv)"
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // `Process` may pass "ü" as two code points, which `String` counts as the same text.
        #expect(String(decoding: data, as: UTF8.self) == texts.joined(separator: "\n") + "\n")
    }
    #endif
}
