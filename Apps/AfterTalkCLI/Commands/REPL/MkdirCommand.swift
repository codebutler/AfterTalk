// MkdirCommand.swift
// AfterTalkCLI
//
// Create directory command

import ArgumentParser
import Utilities

struct Mkdir: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mkdir", abstract: "Create directory")
    @Argument(help: "Directory name") var name: String

    func run() async throws {
        try await REPLCommands.state.createDirectory(AFPPath(name))
        print("Created: \(name)")
    }
}
