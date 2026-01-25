// REPLRoot.swift
// ClassicShareCLI
//
// Root command and shared types for REPL commands

import ArgumentParser

// MARK: - REPL Root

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
}
