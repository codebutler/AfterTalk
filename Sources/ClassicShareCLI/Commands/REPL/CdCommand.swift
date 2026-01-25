// CdCommand.swift
// ClassicShareCLI
//
// Change directory command

import ArgumentParser

struct Cd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cd", abstract: "Change directory")
    @Argument(help: "Directory path") var path: String

    func run() async throws {
        try await REPLCommands.state.changeDirectory(AFPPath(path))
    }
}
