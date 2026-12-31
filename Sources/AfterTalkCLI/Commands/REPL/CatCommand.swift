// CatCommand.swift
// AfterTalkCLI
//
// Display file contents command

import ArgumentParser
import Foundation
import Shared
import Utilities

struct Cat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cat", abstract: "Display file contents")
    @Argument(help: "File to display") var path: String

    func run() async throws {
        let result = try await REPLCommands.state.downloadFile(AFPPath(path))

        // Detect binary content (NUL bytes or excessive non-whitespace control characters)
        if isLikelyBinary(result.data) {
            print("(binary file, \(result.data.count) bytes)")
            return
        }

        // Decode as UTF-8 or Classic Mac MacRoman
        let rawText: String
        if let text = String(data: result.data, encoding: .utf8) {
            rawText = text
        } else if let text = MacRomanCodec.decode(result.data) {
            rawText = text
        } else {
            print("(binary file, \(result.data.count) bytes)")
            return
        }

        // Normalize Classic Mac CR line endings and neutralize terminal escape/control sequences
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let safeText = sanitizeTextPreservingNewlinesAndTabs(normalized)
        print(safeText, terminator: safeText.hasSuffix("\n") ? "" : "\n")
    }

    private func isLikelyBinary(_ data: Data) -> Bool {
        let sample = data.prefix(8192)
        guard !sample.isEmpty else { return false }
        var controlCount = 0
        for byte in sample {
            if byte == 0x00 { return true }
            if byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0C {
                controlCount += 1
            }
        }
        return (controlCount * 10) > sample.count
    }

    private func sanitizeTextPreservingNewlinesAndTabs(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A {
                result.append(Character(scalar))
            } else if v < 0x20 {
                result.append("^")
                result.append(Character(UnicodeScalar(v + 0x40)!))
            } else if v == 0x7F {
                result.append("^?")
            } else if (0x80...0x9F).contains(v) {
                result.append(String(format: "\\x%02X", v))
            } else if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) ||
                      v == 0x200E || v == 0x200F || v == 0x061C {
                result.append(String(format: "\\u{%04X}", v))
            } else {
                result.append(Character(scalar))
            }
        }
        return result
    }
}
