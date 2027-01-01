// RmCommand.swift
// AfterTalkCLI
//
// Delete file command

import ArgumentParser
import Shared

struct Rm: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rm", abstract: "Delete file")
    @Argument(help: "File to delete") var path: String

    func run() async throws {
        try await REPLCommands.state.deleteFile(AFPPath(path))
        printLine("Deleted: \(path)")
    }
}
