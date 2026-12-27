// CLIError.swift
// AfterTalkCLI
//
// CLI-specific errors (local file system issues, etc.)

import Foundation

enum CLIError: Error, LocalizedError {
    case fileNotFound(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .commandFailed(let message):
            return message
        }
    }
}
