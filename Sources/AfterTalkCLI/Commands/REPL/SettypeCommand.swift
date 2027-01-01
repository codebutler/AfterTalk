// SettypeCommand.swift
// AfterTalkCLI
//
// Set file type/creator codes command

import ArgumentParser
import Shared

struct Settype: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "settype", abstract: "Set file type/creator codes")
    @Argument(help: "File path") var path: String
    @Argument(help: "Type code (4 chars)") var type: String
    @Argument(help: "Creator code (4 chars)") var creator: String

    func run() async throws {
        try await REPLCommands.state.setFileType(AFPPath(path), type: type, creator: creator)
        printLine("Set type/creator: \(path) -> \(type)/\(creator)")
    }
}
