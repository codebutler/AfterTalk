// CLIError.swift
// AfterTalkCLI
//
// CLI-specific errors (local file system issues, etc.)

import AFPProtocol
import Foundation

enum CLIError: Error, LocalizedError {
    case fileNotFound(String)
    case commandFailed(String)
    /// An export was written, but without `count` of the items, some of which are `names`.
    case incompleteArchive(count: Int, names: String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .commandFailed(let message):
            return message
        case .incompleteArchive(let count, let names):
            return "\(count) item\(count == 1 ? " is" : "s are") missing from the archive: \(names)"
        }
    }
}

/// Runs an AFP login. When the server accepts only unencrypted passwords, the error also says which
/// `option` sends one anyway. Nothing is retried: sending the password is the person's decision.
func explainingCleartextRefusal<T>(repeatWith option: String, _ login: () async throws -> T) async throws -> T {
    do {
        return try await login()
    } catch AFPError.cleartextPasswordRequired {
        throw CLIError.commandFailed(
            "\(AFPError.cleartextPasswordRequired.localizedDescription) To send it anyway, repeat the command with \(option)."
        )
    }
}
