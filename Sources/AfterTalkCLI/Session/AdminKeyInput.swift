// AdminKeyInput.swift
// AfterTalkCLI
//
// Where a command gets a single-use admin key from.

import ArgumentParser
import Foundation

/// Finds the single-use `aftadmin1...` key for a command that pairs with a daemon.
///
/// Other users of this computer see the arguments of a running command, and the first one to use the key
/// gets its role. So a key can also come from the environment or standard input, as passwords do.
enum AdminKeyInput {
    static let environmentVariable = "AFTERTALK_ADMIN_KEY"

    /// - Parameters:
    ///   - argument: What the command line says. nil and `-` stand for "not here".
    ///   - readsInput: Whether standard input is free for the key.
    static func resolve(
        _ argument: String?, readsInput: Bool = true,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> String {
        if let argument, !argument.isEmpty, argument != "-" { return argument }
        if let key = environment[environmentVariable], !key.isEmpty { return key }
        guard readsInput else {
            throw ValidationError("Set \(environmentVariable) to the single-use admin key.")
        }
        if isatty(STDIN_FILENO) != 0 {
            FileHandle.standardError.write(Data("Admin key: ".utf8))
        }
        let line = await TerminalHelpers.readPasswordAsync()?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line, !line.isEmpty else { throw ValidationError("No admin key was given.") }
        return line
    }
}
