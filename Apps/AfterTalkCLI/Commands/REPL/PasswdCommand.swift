// PasswdCommand.swift
// AfterTalkCLI
//
// Interactive REPL `passwd` command invoking AFP `FPChangePassword` (0x24)

import ArgumentParser
import Foundation
import AFPProtocol

/// Change the current AFP user's password via `FPChangePassword` (`0x24`).
///
/// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-58–13-59; *AFP Version 2.1* pp. 4–5, 9–10.
struct Passwd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "passwd",
        abstract: "Change the current user's AFP password (FPChangePassword)"
    )

    @Option(name: .shortAndLong, help: "Username (defaults to currently logged-in user)")
    var user: String?

    @Option(name: .long, help: "Current password (prompted without echo if omitted)")
    var oldPassword: String?

    @Option(name: .long, help: "New password (prompted without echo if omitted)")
    var newPassword: String?

    @Option(name: .long, help: "Specific UAM to use (DHCAST128, Randnum Exchange, Cleartxt Passwrd)")
    var uam: String?

    func run() async throws {
        let state = REPLCommands.state
        let resolvedUser: String
        if let explicitUser = user, !explicitUser.isEmpty {
            resolvedUser = explicitUser
        } else if let loggedIn = await state.loggedInUsername, !loggedIn.isEmpty {
            resolvedUser = loggedIn
        } else {
            throw CLIError.commandFailed("Not logged in as a registered user. Reconnect with --user <name> or specify --user.")
        }

        let currentPwd: String
        if let provided = oldPassword {
            currentPwd = provided
        } else {
            print("Current password: ", terminator: "")
            fflush(stdout)
            guard let prompted = TerminalHelpers.readPassword() else {
                print("Cancelled.")
                return
            }
            currentPwd = prompted
        }

        let updatedPwd: String
        if let provided = newPassword {
            updatedPwd = provided
        } else {
            print("New password: ", terminator: "")
            fflush(stdout)
            guard let first = TerminalHelpers.readPassword() else {
                print("Cancelled.")
                return
            }
            print("Verify new password: ", terminator: "")
            fflush(stdout)
            guard let second = TerminalHelpers.readPassword() else {
                print("Cancelled.")
                return
            }
            guard first == second else {
                throw CLIError.commandFailed("New passwords do not match.")
            }
            updatedPwd = first
        }

        try await state.changePassword(
            username: resolvedUser,
            oldPassword: currentPwd,
            newPassword: updatedPwd,
            uam: uam
        )
        print("Password changed for \(resolvedUser.sanitizedForDisplay()).")
    }
}
