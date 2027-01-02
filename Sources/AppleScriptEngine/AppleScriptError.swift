// AppleScriptError.swift
// AppleScriptEngine
//
// Source location tracking and structured error types for the pure-Swift
// AppleScript lexer, parser, 'aete' term resolver, and runtime evaluator.
//
// Authoritative references:
// - *AppleScript Language Guide: English Dialect* (Apple Computer, 1993/1999),
//   Ch. 7 ("Control Statements — try / error") and Appendix B ("Error Numbers").
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 4–6
//   (Apple Event Manager OSErr / OSStatus reply error codes `'errn'`/`'errs'`).

public import Foundation
import PPCToolbox

/// 1-based line and column coordinates and UTF-8 byte offset within an AppleScript source string.
public struct AppleScriptSourceLocation: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// 1-based line number in the source buffer.
    public let line: Int
    /// 1-based column number (UTF-8 scalar count from start of line).
    public let column: Int
    /// 0-based UTF-8 byte offset from the start of the source string.
    public let utf8Offset: Int

    /// Create a source location coordinate.
    public init(line: Int, column: Int, utf8Offset: Int = 0) {
        self.line = line
        self.column = column
        self.utf8Offset = utf8Offset
    }

    /// Compact `line:column` display format.
    public var description: String {
        "\(line):\(column)"
    }
}

/// Structured error produced during AppleScript lexing, parsing, dictionary term resolution,
/// runtime evaluation, or remote Classic Mac Apple Event dispatch.
///
/// Maps directly to Classic Mac OS AppleScript error numbers (*AppleScript Language Guide*,
/// Appendix B) so `try ... on error errMsg number errNum` handlers can inspect both
/// human-readable messages and numeric error codes.
public enum AppleScriptError: Error, Equatable, Sendable, LocalizedError {
    /// Lexical scanning error (e.g. unterminated string literal or block comment).
    case syntaxError(message: String, location: AppleScriptSourceLocation)
    /// Parser grammar error with exact source location.
    case parseError(message: String, location: AppleScriptSourceLocation)
    /// Runtime evaluation error (undefined variable, type mismatch, division by zero, etc.).
    case runtimeError(message: String, number: Int32 = -2700, location: AppleScriptSourceLocation? = nil)
    /// Explicit script-thrown `error "msg" number n` statement.
    case scriptError(message: String, number: Int32)
    /// Remote Classic Mac application returned a non-zero `'errn'` Apple Event error.
    case appleEventError(code: Int32, message: String?, target: String)
    /// Target host or application could not be resolved or reached over Program Linking.
    case transportError(message: String)
    /// Execution was cancelled cooperatively (e.g. via the Script Editor Stop button).
    case cancelled

    /// Gives an error from Program Linking or the network a number that a script can look at.
    init(other error: any Error) {
        if let error = error as? AEDescCodecError, error.isUnencodableText {
            // errAECoercionFail: the value can't be made into the text that classic programs understand.
            self = .runtimeError(message: error.localizedDescription + ".", number: -1700)
        } else {
            self = .transportError(message: error.localizedDescription)
        }
    }

    /// This error with `note` after its message, if it says that a word is unknown.
    ///
    /// The numbers are errOSASyntaxError, errAENoSuchObject and errAEEventNotHandled.
    func unknownWord(adding note: String) -> AppleScriptError {
        switch self {
        case .parseError(let message, let location):
            return .parseError(message: message + " " + note, location: location)
        case .runtimeError(let message, let number, let location) where number == -1728 || number == -1708:
            return .runtimeError(message: message + " " + note, number: number, location: location)
        default:
            return self
        }
    }

    /// Numeric Classic Mac OS / AppleScript error number exposed to `on error ... number n`.
    public var errorNumber: Int32 {
        switch self {
        case .syntaxError: return -2741 // errOSASyntaxError
        case .parseError: return -2741  // errOSASyntaxError
        case .runtimeError(_, let number, _): return number
        case .scriptError(_, let number): return number
        case .appleEventError(let code, _, _): return code
        case .transportError: return -906 // destPortErr / connection error
        case .cancelled: return -128 // userCanceledErr
        }
    }

    /// Optional source location associated with this error for editor line highlighting.
    public var location: AppleScriptSourceLocation? {
        switch self {
        case .syntaxError(_, let loc), .parseError(_, let loc):
            return loc
        case .runtimeError(_, _, let loc):
            return loc
        case .scriptError, .appleEventError, .transportError, .cancelled:
            return nil
        }
    }

    /// The message alone, as `on error errMsg` receives it (*AppleScript Language Guide*, Ch. 7, "Try").
    ///
    /// A script can compare it with the text it raised itself, and raise it again unchanged.
    public var message: String {
        switch self {
        case .syntaxError(let message, _), .parseError(let message, _), .runtimeError(let message, _, _),
             .scriptError(let message, _), .transportError(let message):
            return message
        case .appleEventError(_, let message?, _) where !message.isEmpty:
            return message
        case .appleEventError, .cancelled:
            return localizedDescription
        }
    }

    /// Message with number and position, for error panes and logs.
    public var errorDescription: String? {
        switch self {
        case .syntaxError(let message, let loc):
            return "Syntax error at line \(loc.line), column \(loc.column): \(message)"
        case .parseError(let message, let loc):
            return "Parse error at line \(loc.line), column \(loc.column): \(message)"
        case .runtimeError(let message, let number, let loc):
            if let loc {
                return "Runtime error (\(number)) at line \(loc.line), column \(loc.column): \(message)"
            }
            return "Runtime error (\(number)): \(message)"
        case .scriptError(let message, let number):
            return "Script error (\(number)): \(message)"
        case .appleEventError(let code, let message, let target):
            if let message, !message.isEmpty {
                return "\(target) returned Apple Event error \(code): \(message)"
            }
            return "\(target) returned Apple Event error \(code)"
        case .transportError(let message):
            return "Program Linking transport error: \(message)"
        case .cancelled:
            return "Execution stopped by user (-128)."
        }
    }
}
