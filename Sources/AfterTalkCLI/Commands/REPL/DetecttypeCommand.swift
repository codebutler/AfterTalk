// DetecttypeCommand.swift
// AfterTalkCLI
//
// Detect file type from remote file content

import ArgumentParser
import Shared
import ClassicMacFormats

struct Detecttype: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "detecttype", abstract: "Detect file type from content")
    @Argument(help: "Remote file path") var path: String
    @Flag(name: [.short, .long], help: "Apply detected type to file") var apply = false

    func run() async throws {
        let afpPath = AFPPath(path)
        let data = try await REPLCommands.state.readFileHead(afpPath, length: 1024)

        guard let result = FileTypeDetector.detect(data: data, filename: path) else {
            print("Unknown file type (no signature match)")
            return
        }

        printLine("Detected: \(result.displayString)")

        if apply {
            try await REPLCommands.state.setFileType(afpPath, type: result.type, creator: result.creator)
            printLine("Applied to: \(path)")
        }
    }
}
