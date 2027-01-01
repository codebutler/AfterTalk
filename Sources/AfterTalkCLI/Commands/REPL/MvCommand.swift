// MvCommand.swift
// AfterTalkCLI
//
// Rename file/directory command

import ArgumentParser
import Shared

struct Mv: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mv", abstract: "Rename file or directory")
    @Argument(help: "Current name") var oldName: String
    @Argument(help: "New name") var newName: String

    func run() async throws {
        try await REPLCommands.state.renameFile(AFPPath(oldName), to: AFPPath(newName))
        printLine("Renamed: \(oldName) -> \(newName)")
    }
}
