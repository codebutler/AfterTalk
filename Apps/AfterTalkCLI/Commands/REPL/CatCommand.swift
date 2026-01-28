// CatCommand.swift
// AfterTalkCLI
//
// Display file contents command

import ArgumentParser
import Foundation
import Utilities

struct Cat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cat", abstract: "Display file contents")
    @Argument(help: "File to display") var path: String

    func run() async throws {
        let result = try await REPLCommands.state.downloadFile(AFPPath(path))

        // Print file contents as text
        if let text = String(data: result.data, encoding: .utf8) {
            print(text, terminator: text.hasSuffix("\n") ? "" : "\n")
        } else if let text = String(data: result.data, encoding: .macOSRoman) {
            // Try MacRoman encoding for Classic Mac files
            print(text, terminator: text.hasSuffix("\n") ? "" : "\n")
        } else {
            print("(binary file, \(result.data.count) bytes)")
        }
    }
}
