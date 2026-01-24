// InternalCommands.swift
// ClassicShareCLI
//
// ArgumentParser definitions for internal REPL commands
// These structs are used for parsing only - implementation is in CLICommands.swift

import ArgumentParser

/// Parsing definitions for internal REPL commands
enum InternalCommands {

    /// Root command for generating help message
    struct Root: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "",
            abstract: "AFP client commands",
            subcommands: [
                Ls.self, Cd.self, Cat.self, Get.self, Put.self,
                Rm.self, Mkdir.self, Mv.self, Size.self, Stat.self,
                Settype.self, Detecttype.self, Ldetecttype.self,
                Help.self, Quit.self
            ]
        )
    }

    struct Help: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "help", abstract: "Show this help")
    }

    struct Quit: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "quit", abstract: "Disconnect and exit")
    }

    /// Icon display size
    enum IconSize: String, ExpressibleByArgument, CaseIterable {
        case small   // 2x1 cells (default when --icon is specified)
        case large   // 2x2 cells with row spacing
    }

    struct Ls: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ls", abstract: "List directory contents")
        @Argument(help: "Path to list") var path: String?
        @Flag(name: .long, help: "Display file icons (small size)") var icon = false
        @Option(name: .long, help: "Icon size: small (2x1) or large (2x2)") var iconSize: IconSize?

        /// Resolved icon size (--icon-size takes precedence over --icon flag)
        var resolvedIconSize: IconSize? {
            if let size = iconSize {
                return size
            }
            return icon ? .small : nil
        }
    }

    struct Cd: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "cd", abstract: "Change directory")
        @Argument(help: "Directory path") var path: String
    }

    struct Cat: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "cat", abstract: "Display file contents")
        @Argument(help: "File to display") var path: String
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Download file or directory")
        @Argument(help: "Remote path") var remotePath: String
        @Argument(help: "Local destination") var localPath: String?
    }

    struct Put: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "put", abstract: "Upload file")
        @Argument(help: "Local file path") var localPath: String
        @Argument(help: "Remote name") var remotePath: String?
    }

    struct Rm: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm", abstract: "Delete file")
        @Argument(help: "File to delete") var path: String
    }

    struct Mkdir: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "mkdir", abstract: "Create directory")
        @Argument(help: "Directory name") var name: String
    }

    struct Mv: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "mv", abstract: "Rename file or directory")
        @Argument(help: "Current name") var oldName: String
        @Argument(help: "New name") var newName: String
    }

    struct Size: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "size", abstract: "Show file/directory size")
        @Argument(help: "Path (default: current directory)") var path: String = "."
    }

    struct Stat: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "stat", abstract: "Show volume statistics")
    }

    struct Settype: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "settype", abstract: "Set file type/creator codes")
        @Argument(help: "File path") var path: String
        @Argument(help: "Type code (4 chars)") var type: String
        @Argument(help: "Creator code (4 chars)") var creator: String
    }

    struct Detecttype: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "detecttype", abstract: "Detect file type from content")
        @Argument(help: "Remote file path") var path: String
        @Flag(name: [.short, .long], help: "Apply detected type to file") var apply = false
    }

    struct Ldetecttype: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ldetecttype", abstract: "Detect type of local file")
        @Argument(help: "Local file path") var path: String
        @Flag(name: [.short, .long], help: "Apply detected type as xattr") var apply = false
    }
}
