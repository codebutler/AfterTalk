// ShellQuotingTests.swift
// UtilitiesTests

import Foundation
import Testing
import Utilities

@Suite("Quoting for the shell")
struct ShellQuotingTests {
    @Test("The shell reads quoted text unchanged", arguments: [
        "", "plain", "it's", "a b $HOME `id` \\ \"x\"", "'", "it'\u{301}s; echo no", "''\u{301}'",
    ])
    func roundTrip(text: String) throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf %s \(text.shellSingleQuoted)"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(Array(data) == Array(text.utf8))
    }
}
