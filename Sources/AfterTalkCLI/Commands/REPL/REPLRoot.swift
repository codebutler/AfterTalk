// REPLRoot.swift
// AfterTalkCLI
//
// Root command and shared types for REPL commands

import ArgumentParser
import Utilities

// MARK: - REPL Signal

/// Signal to exit the REPL loop
struct REPLExit: Error {}

// MARK: - REPL Root

/// The commands that `aft afp connect` takes, such as `ls` and `get`.
enum REPLCommands {
    /// The session that the next command works on. Set before each command runs, because ArgumentParser makes
    /// the commands and can't pass it to them.
    static let currentState = Locked<CLIState?>(nil)

    /// The session, for the commands.
    static var state: CLIState { currentState.withLock { $0 }! }

    /// Root command for the REPL - handles subcommand dispatch via ArgumentParser
    struct Root: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "",
            abstract: "AFP client commands",
            subcommands: [
                Ls.self, Cd.self, Cat.self, Get.self, Put.self,
                Rm.self, Mkdir.self, Mv.self, Size.self, Stat.self, Df.self,
                Settype.self, Detecttype.self, Ldetecttype.self,
                Resdump.self, Dtdb.self, Passwd.self,
                Help.self, Quit.self, Exit.self,
            ]
        )
    }

    // MARK: - Built-in Commands

    struct Help: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "help",
            abstract: "Show help for commands",
            aliases: ["?"]
        )

        @Argument(help: "Command to get help for")
        var command: String?

        func run() throws {
            if let command = command {
                guard let found = Root.configuration.subcommands.first(where: {
                    $0.configuration.commandName == command || $0.configuration.aliases.contains(command)
                }) else {
                    throw ValidationError("There is no command '\(command)'. Type 'help' for a list.")
                }
                print(Root.helpMessage(for: found))
            } else {
                print(Root.helpMessage())
            }
        }
    }

    struct Quit: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "quit",
            abstract: "Exit the REPL"
        )

        func run() throws {
            throw REPLExit()
        }
    }

    struct Exit: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "exit",
            abstract: "Exit the REPL"
        )

        func run() throws {
            throw REPLExit()
        }
    }

    /// Icon display size
    enum IconSize: String, ExpressibleByArgument, CaseIterable {
        case small   // 2x1 cells (default)
        case large   // 2x2 cells with row spacing
    }
}
