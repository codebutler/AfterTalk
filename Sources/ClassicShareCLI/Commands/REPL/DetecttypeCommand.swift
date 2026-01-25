// DetecttypeCommand.swift
// ClassicShareCLI
//
// Detect file type from remote file content

import ArgumentParser

struct Detecttype: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "detecttype", abstract: "Detect file type from content")
    @Argument(help: "Remote file path") var path: String
    @Flag(name: [.short, .long], help: "Apply detected type to file") var apply = false

    func run() async throws {
        let data = try await REPLCommands.state.readFileHead(path, length: 1024)

        guard let result = FileTypeDetector.detect(data: data, filename: path) else {
            print("Unknown file type (no signature match)")
            return
        }

        print("Detected: \(result.displayString)")

        if apply {
            try await REPLCommands.state.setFileType(path, type: result.type, creator: result.creator)
            print("Applied to: \(path)")
        }
    }
}
