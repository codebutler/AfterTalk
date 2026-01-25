// REPLCommands.swift
// ClassicShareCLI
//
// ArgumentParser definitions for internal REPL commands

import ArgumentParser

// MARK: - REPL Root Command

// MARK: - Command Definitions

enum REPLCommands {
    /// Current CLI state - set before parsing/running commands
    nonisolated(unsafe) static var currentState: CLIState!

    /// Helper to get state in subcommands
    static var state: CLIState { currentState }

    /// Root command for the REPL - handles subcommand dispatch via ArgumentParser
    struct Root: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "",
            abstract: "AFP client commands",
            subcommands: [
                Ls.self, Cd.self, Cat.self, Get.self, Put.self,
                Rm.self, Mkdir.self, Mv.self, Size.self, Stat.self,
                Settype.self, Detecttype.self, Ldetecttype.self,
                Resdump.self, Dtdb.self,
            ]
        )
    }

    /// Icon display size
    enum IconSize: String, ExpressibleByArgument, CaseIterable {
        case small   // 2x1 cells (default)
        case large   // 2x2 cells with row spacing
    }

    struct Ls: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ls", abstract: "List directory contents")
        @Argument(help: "Path to list") var path: String?
        @Flag(name: .shortAndLong, help: "Show invisible files") var all: Bool = false
        @Flag(name: .shortAndLong, help: "Long format (type, creator, size, dates)") var long: Bool = false

        /// Icon size - small icons shown by default
        var iconSize: IconSize { .small }

        func run() async throws {
            try await REPLImplementations.ls(state: REPLCommands.state, path: path, iconSize: iconSize, showAll: all, longFormat: long)
        }
    }

    struct Cd: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "cd", abstract: "Change directory")
        @Argument(help: "Directory path") var path: String

        func run() async throws {
            try await REPLImplementations.cd(state: REPLCommands.state, path: path)
        }
    }

    struct Cat: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "cat", abstract: "Display file contents")
        @Argument(help: "File to display") var path: String

        func run() async throws {
            try await REPLImplementations.cat(state: REPLCommands.state, path: path)
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Download file or directory")
        @Argument(help: "Remote path") var remotePath: String
        @Argument(help: "Local destination") var localPath: String?

        func run() async throws {
            try await REPLImplementations.get(state: REPLCommands.state, remotePath: remotePath, localPath: localPath)
        }
    }

    struct Put: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "put", abstract: "Upload file")
        @Argument(help: "Local file path") var localPath: String
        @Argument(help: "Remote name") var remotePath: String?

        func run() async throws {
            try await REPLImplementations.put(state: REPLCommands.state, localPath: localPath, remotePath: remotePath)
        }
    }

    struct Rm: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm", abstract: "Delete file")
        @Argument(help: "File to delete") var path: String

        func run() async throws {
            try await REPLImplementations.rm(state: REPLCommands.state, path: path)
        }
    }

    struct Mkdir: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "mkdir", abstract: "Create directory")
        @Argument(help: "Directory name") var name: String

        func run() async throws {
            try await REPLImplementations.mkdir(state: REPLCommands.state, name: name)
        }
    }

    struct Mv: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "mv", abstract: "Rename file or directory")
        @Argument(help: "Current name") var oldName: String
        @Argument(help: "New name") var newName: String

        func run() async throws {
            try await REPLImplementations.mv(state: REPLCommands.state, oldName: oldName, newName: newName)
        }
    }

    struct Size: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "size", abstract: "Show file/directory size")
        @Argument(help: "Path (default: current directory)") var path: String = "."

        func run() async throws {
            try await REPLImplementations.size(state: REPLCommands.state, path: path)
        }
    }

    struct Stat: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "stat", abstract: "Show volume statistics")

        func run() async throws {
            try await REPLImplementations.stat(state: REPLCommands.state)
        }
    }

    struct Settype: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "settype", abstract: "Set file type/creator codes")
        @Argument(help: "File path") var path: String
        @Argument(help: "Type code (4 chars)") var type: String
        @Argument(help: "Creator code (4 chars)") var creator: String

        func run() async throws {
            try await REPLImplementations.settype(state: REPLCommands.state, path: path, type: type, creator: creator)
        }
    }

    struct Detecttype: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "detecttype", abstract: "Detect file type from content")
        @Argument(help: "Remote file path") var path: String
        @Flag(name: [.short, .long], help: "Apply detected type to file") var apply = false

        func run() async throws {
            try await REPLImplementations.detecttype(state: REPLCommands.state, path: path, apply: apply)
        }
    }

    struct Ldetecttype: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ldetecttype", abstract: "Detect type of local file")
        @Argument(help: "Local file path") var path: String
        @Flag(name: [.short, .long], help: "Apply detected type as xattr") var apply = false

        func run() async throws {
            try REPLImplementations.ldetecttype(path: path, apply: apply)
        }
    }

    struct Resdump: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "resdump", abstract: "Dump resource fork contents")
        @Argument(help: "File path") var path: String
        @Argument(help: "Resource type filter (e.g., icl8)") var filterType: String?
        @Argument(help: "Resource ID filter") var filterID: Int16?

        func run() async throws {
            try await REPLImplementations.resdump(state: REPLCommands.state, path: path, filterType: filterType, filterID: filterID)
        }
    }

    struct Dtdb: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "dtdb", abstract: "Query Desktop DB for icon info")
        @Argument(help: "Creator code to look up (optional)") var creator: String?
        @Argument(help: "Type code to look up (optional)") var type: String?

        func run() async throws {
            try await REPLImplementations.dtdb(state: REPLCommands.state, creator: creator, type: type)
        }
    }
}
