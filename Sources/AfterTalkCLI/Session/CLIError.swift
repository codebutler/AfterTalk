// CLIError.swift
// AfterTalkCLI
//
// CLI-specific errors (local file system issues, etc.)

import AFPProtocol
import ArgumentParser
import Foundation
import ClassicMacFormats

/// Why a command failed, for the user.
enum CLIError: Error, LocalizedError {
    case fileNotFound(String)
    case commandFailed(String)
    /// An export was written, but without `count` of the items, some of which are `names`.
    case incompleteArchive(count: Int, names: String)
    /// `--out` was given, but the clipboard has neither text nor a picture that can be read.
    case nothingToSave(clipboard: MacClipboardContent)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .commandFailed(let message):
            return message
        case .nothingToSave(let clipboard):
            return "Nothing was saved: the clipboard has no text or readable picture, only \(clipboard.summaryDescription)."
        case .incompleteArchive(let count, let names):
            return "\(count) item\(count == 1 ? " is" : "s are") missing from the archive: \(names)"
        }
    }
}

/// The folder given with `option`. A folder that does not exist would be shared, but nobody could open it.
func existingFolder(_ path: String, option: String) throws -> URL {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw ValidationError("The \(option) folder does not exist or is not a folder: \(path)")
    }
    return url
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
