// PrinterMessages.swift
// PAPProtocol
//
// What a PostScript printer says while it prints a job.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Finds the messages for the user in what a PostScript printer sends back during a job.
///
/// The interpreter writes them between `%%[` and `]%%`, among anything that the job itself prints
/// (`docs/reverse-engineering/05-printers.md`, LaserWriter 8 reads the same words):
///
/// - `%%[ Error: undefined; OffendingCommand: foo ]%%`: the job has failed, and the printer skips the rest of it.
/// - `%%[ PrinterError: out of paper ]%%`: the printer waits, and goes on once somebody has helped it.
struct PrinterMessages {
    /// The first error in the job, such as "undefined; OffendingCommand: foo".
    private(set) var error: String?
    /// The bytes since the last line break. A message can arrive in parts.
    private var line = Data()
    /// Messages are much shorter. Longer lines are output of the job.
    private static let maxLineLength = 4_096

    /// Takes the next bytes, and returns the conditions that they report, such as "out of paper".
    mutating func append(_ data: Data, isLast: Bool) -> [String] {
        var conditions: [String] = []
        for byte in data {
            if byte == 0x0A || byte == 0x0D {
                finishLine(&conditions)
            } else if line.count < Self.maxLineLength {
                line.append(byte)
            }
        }
        if isLast { finishLine(&conditions) }
        return conditions
    }

    private mutating func finishLine(_ conditions: inout [String]) {
        defer { line.removeAll(keepingCapacity: true) }
        guard line.contains(UInt8(ascii: "%")) else { return }
        var rest = (MacRomanCodec.decode(line) ?? "")[...]
        // The job can have printed something in front of it without a line break.
        while let start = rest.firstRange(of: "%%["), let end = rest[start.upperBound...].firstRange(of: "]%%") {
            let message = rest[start.upperBound..<end.lowerBound]
            rest = rest[end.upperBound...]
            guard let colon = message.firstIndex(of: ":") else { continue }
            let text = Self.trimmed(message[message.index(after: colon)...])
            switch Self.trimmed(message[..<colon]).lowercased() {
            case "error": error = error ?? text
            case "printererror": conditions.append(text)
            default: break
            }
        }
    }

    private static func trimmed(_ text: Substring) -> String {
        String(text.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed())
    }
}
