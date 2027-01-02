// STARTTLSStateMachine.swift
// RetroProxy
//
// Pure-Swift, I/O-independent client-side STARTTLS upgrade state machines for:
// - SMTP (RFC 3207 / RFC 5321 §4.2): 220 banner -> EHLO -> 250 STARTTLS -> STARTTLS -> 220
// - IMAP (RFC 2595 §3 / RFC 3501 §6.2.1): * OK banner -> CAPABILITY -> STARTTLS -> OK
// - POP3 (RFC 2595 §4 / RFC 1939 §3): +OK banner -> STLS -> +OK
//
// Captures the server's initial plaintext greeting so that once the upstream TCP
// socket is upgraded to TLS 1.2/1.3 (RFC 8446), RetroTLSBridgeServer can replay that
// greeting to the plaintext Classic Mac mail client (Eudora, Claris Emailer, Outlook
// Express) — matching `stunnel` client-mode STARTTLS behavior.

public import Foundation

/// Protocol negotiation errors thrown by ``STARTTLSStateMachine`` during plaintext
/// pre-TLS handshakes.
public enum STARTTLSError: Error, LocalizedError, Equatable, Sendable {
    /// Upstream server returned an unexpected status code or negative reply (`-ERR`, `NO`, `4xx`/`5xx`).
    case unexpectedResponse(protocol: STARTTLSProtocol, line: String)
    /// Upstream server's capability list omitted `STARTTLS` (RFC 3207 §4 / RFC 2595 §3).
    case startTLSNotAdvertised(protocol: STARTTLSProtocol)
    /// Upstream sent an excessively long unterminated response line before newline framing.
    case lineTooLong

    public var errorDescription: String? {
        switch self {
        case .unexpectedResponse(let proto, let line):
            return "\(proto.displayLabel) negotiation failed: \(line)"
        case .startTLSNotAdvertised(let proto):
            return "Upstream server does not advertise \(proto.displayLabel)"
        case .lineTooLong:
            return "STARTTLS response line exceeded maximum length"
        }
    }
}

/// Output directive emitted by ``STARTTLSStateMachine/receiveUpstreamBytes(_:)`` telling
/// the network transport layer what to do next.
public enum STARTTLSAction: Sendable, Equatable {
    /// More upstream bytes are required to finish the current CRLF-delimited response line.
    case waitForMoreData
    /// Transmit the given plaintext protocol command bytes to the upstream server.
    case sendToUpstream(Data)
    /// Plaintext STARTTLS negotiation succeeded: attach `NIOSSLClientHandler` to the
    /// upstream TCP socket immediately, then forward `initialServerGreeting` to the local
    /// plaintext Classic Mac client before starting bidirectional byte piping.
    case upgradeToTLS(initialServerGreeting: Data)
}

/// Deterministic, value-type state machine driving plaintext STARTTLS upgrades before
/// TLS record-layer framing begins on the upstream socket.
///
/// Protocol state transitions:
/// - **SMTP (RFC 3207 §4.2):**
///   `waitingGreeting` (save `220` banner, send `EHLO`) →
///   `smtpWaitingEHLO` (require `250-STARTTLS` / `250 STARTTLS`, send `STARTTLS`) →
///   `smtpWaitingSTARTTLS` (expect `220`, emit `.upgradeToTLS`) → `upgraded`.
///   Per RFC 3207 §4.2, the server resets SMTP session state after TLS completes and
///   does NOT send a second `220` banner; replaying `savedGreeting` lets legacy clients
///   proceed normally with their own `HELO`/`EHLO` inside the TLS tunnel.
/// - **IMAP (RFC 2595 §3 / RFC 3501 §6.2.1):**
///   `waitingGreeting` (save `* OK` banner, send `A000 CAPABILITY`) →
///   `imapWaitingCapability` (require `STARTTLS` in `* CAPABILITY`, send `A001 STARTTLS`) →
///   `imapWaitingSTARTTLS` (expect `A001 OK`, emit `.upgradeToTLS`) → `upgraded`.
/// - **POP3 (RFC 2595 §4 / RFC 1939 §3):**
///   `waitingGreeting` (save `+OK` banner, send `STLS`) →
///   `pop3WaitingSTLS` (expect `+OK`, emit `.upgradeToTLS`) → `upgraded`.
public struct STARTTLSStateMachine: Sendable {
    /// Application protocol whose STARTTLS upgrade sequence this machine drives.
    public let `protocol`: STARTTLSProtocol
    /// Domain literal sent in SMTP `EHLO <clientHostname>` (RFC 5321 §4.1.1.1).
    public let clientHostname: String

    private enum Phase: Sendable {
        case waitingGreeting
        case smtpWaitingEHLO
        case smtpWaitingSTARTTLS
        case imapWaitingCapability
        case imapWaitingSTARTTLS
        case pop3WaitingSTLS
        case upgraded
    }

    private var phase: Phase = .waitingGreeting
    private var lineBuffer = Data()
    private var savedGreeting = Data()
    private var sawStartTLSCapability = false
    private let maxLineBytes = 16 * 1024

    /// Creates a new state machine for `proto`, optionally customizing the SMTP `EHLO` hostname.
    public init(protocol proto: STARTTLSProtocol, clientHostname: String = "aftertalk.local") {
        self.protocol = proto
        self.clientHostname = clientHostname
    }

    /// `true` once `.upgradeToTLS` has been emitted and plaintext framing is complete.
    public var isUpgraded: Bool {
        phase == .upgraded
    }

    /// Feeds raw plaintext bytes received from the upstream server and returns ordered
    /// ``STARTTLSAction`` instructions for the channel handler.
    public mutating func receiveUpstreamBytes(_ data: Data) throws -> [STARTTLSAction] {
        guard phase != .upgraded else { return [] }
        lineBuffer.append(data)
        if lineBuffer.count > maxLineBytes * 4 {
            throw STARTTLSError.lineTooLong
        }

        var actions: [STARTTLSAction] = []
        while let lineData = popNextLine() {
            let line = String(decoding: lineData, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))

            switch self.protocol {
            case .none:
                phase = .upgraded
                actions.append(.upgradeToTLS(initialServerGreeting: Data()))
                return actions

            case .smtp:
                if let action = try handleSMTPLine(line, rawLine: lineData) {
                    actions.append(action)
                    if case .upgradeToTLS = action { return actions }
                }

            case .imap:
                if let action = try handleIMAPLine(line, rawLine: lineData) {
                    actions.append(action)
                    if case .upgradeToTLS = action { return actions }
                }

            case .pop3:
                if let action = try handlePOP3Line(line, rawLine: lineData) {
                    actions.append(action)
                    if case .upgradeToTLS = action { return actions }
                }
            }
        }

        if actions.isEmpty {
            return [.waitForMoreData]
        }
        return actions
    }

    // MARK: - SMTP (RFC 3207 / RFC 5321 §4.2)

    /// Processes a single SMTP reply line (`XYZ-text` continuation or `XYZ text` final line,
    /// RFC 5321 §4.2.1).
    private mutating func handleSMTPLine(_ line: String, rawLine: Data) throws -> STARTTLSAction? {
        guard line.count >= 3, let code = Int(line.prefix(3)) else {
            throw STARTTLSError.unexpectedResponse(protocol: .smtp, line: line)
        }
        // RFC 5321 §4.2.1: hyphen in column 4 marks a multi-line reply continuation.
        let isContinuation = line.count >= 4 && line[line.index(line.startIndex, offsetBy: 3)] == "-"

        switch phase {
        case .waitingGreeting:
            // RFC 5321 §4.2: initial server greeting must be 220 Service ready.
            guard code == 220 else {
                throw STARTTLSError.unexpectedResponse(protocol: .smtp, line: line)
            }
            savedGreeting.append(rawLine)
            if !isContinuation {
                phase = .smtpWaitingEHLO
                return .sendToUpstream(Data("EHLO \(clientHostname)\r\n".utf8))
            }
            return nil

        case .smtpWaitingEHLO:
            // RFC 5321 §4.1.1.1: EHLO capability lines carry reply code 250.
            guard code == 250 else {
                throw STARTTLSError.unexpectedResponse(protocol: .smtp, line: line)
            }
            let payload = line.count > 4 ? String(line.dropFirst(4)).uppercased() : ""
            if payload == "STARTTLS" || payload.hasPrefix("STARTTLS ") {
                sawStartTLSCapability = true
            }
            if !isContinuation {
                guard sawStartTLSCapability else {
                    throw STARTTLSError.startTLSNotAdvertised(protocol: .smtp)
                }
                phase = .smtpWaitingSTARTTLS
                return .sendToUpstream(Data("STARTTLS\r\n".utf8))
            }
            return nil

        case .smtpWaitingSTARTTLS:
            // RFC 3207 §4.2: 220 Ready to start TLS signals immediate switch to TLS ClientHello.
            guard code == 220 else {
                throw STARTTLSError.unexpectedResponse(protocol: .smtp, line: line)
            }
            if !isContinuation {
                phase = .upgraded
                return .upgradeToTLS(initialServerGreeting: savedGreeting)
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: - IMAP (RFC 2595 §3 / RFC 3501 §6.2.1)

    /// Processes a single IMAP tagged or untagged response line (RFC 3501 §2.2.2).
    private mutating func handleIMAPLine(_ line: String, rawLine: Data) throws -> STARTTLSAction? {
        let upper = line.uppercased()

        switch phase {
        case .waitingGreeting:
            // RFC 3501 §7.1: greeting is untagged `* OK` (or `* PREAUTH`).
            guard upper.hasPrefix("* OK") || upper.hasPrefix("* PREAUTH") else {
                throw STARTTLSError.unexpectedResponse(protocol: .imap, line: line)
            }
            savedGreeting.append(rawLine)
            phase = .imapWaitingCapability
            return .sendToUpstream(Data("A000 CAPABILITY\r\n".utf8))

        case .imapWaitingCapability:
            if upper.hasPrefix("* CAPABILITY") {
                // RFC 2595 §3.1: server advertises `STARTTLS` token in CAPABILITY response.
                if upper.contains("STARTTLS") {
                    sawStartTLSCapability = true
                }
                return nil
            }
            if upper.hasPrefix("A000 OK") {
                guard sawStartTLSCapability else {
                    throw STARTTLSError.startTLSNotAdvertised(protocol: .imap)
                }
                phase = .imapWaitingSTARTTLS
                return .sendToUpstream(Data("A001 STARTTLS\r\n".utf8))
            }
            if upper.hasPrefix("A000 ") {
                throw STARTTLSError.unexpectedResponse(protocol: .imap, line: line)
            }
            // Ignore unrelated untagged status notices during CAPABILITY.
            return nil

        case .imapWaitingSTARTTLS:
            // RFC 3501 §6.2.1: tagged `OK` response confirms immediate TLS negotiation.
            if upper.hasPrefix("A001 OK") {
                phase = .upgraded
                return .upgradeToTLS(initialServerGreeting: Self.withoutCapabilities(savedGreeting))
            }
            if upper.hasPrefix("A001 ") {
                throw STARTTLSError.unexpectedResponse(protocol: .imap, line: line)
            }
            return nil

        default:
            return nil
        }
    }

    /// Removes the `[CAPABILITY ...]` part of a greeting. What a server can do before TLS, such as `LOGINDISABLED`, no
    /// longer holds after it, and must be forgotten (RFC 3501 §6.2.1).
    private static func withoutCapabilities(_ greeting: Data) -> Data {
        let bytes = [UInt8](greeting)
        // The response code comes right after the status (RFC 3501 §7.1).
        guard let start = bytes.firstIndex(of: UInt8(ascii: "[")),
              let end = bytes[start...].firstIndex(of: UInt8(ascii: "]")),
              ["* OK ", "* PREAUTH "].contains(String(decoding: bytes[..<start], as: UTF8.self).uppercased()),
              String(decoding: bytes[start..<end], as: UTF8.self).uppercased().hasPrefix("[CAPABILITY") else {
            return greeting
        }
        var rest = bytes[(end + 1)...]
        if rest.first == UInt8(ascii: " ") { rest = rest.dropFirst() }
        return Data(bytes[..<start] + rest)
    }

    // MARK: - POP3 (RFC 2595 §4 / RFC 1939 §3)

    /// Processes a single POP3 status line (`+OK ...` or `-ERR ...`, RFC 1939 §3).
    private mutating func handlePOP3Line(_ line: String, rawLine: Data) throws -> STARTTLSAction? {
        let upper = line.uppercased()

        switch phase {
        case .waitingGreeting:
            guard upper.hasPrefix("+OK") else {
                throw STARTTLSError.unexpectedResponse(protocol: .pop3, line: line)
            }
            savedGreeting.append(rawLine)
            phase = .pop3WaitingSTLS
            // RFC 2595 §4: issue STLS command to upgrade the POP3 session to TLS.
            return .sendToUpstream(Data("STLS\r\n".utf8))

        case .pop3WaitingSTLS:
            guard upper.hasPrefix("+OK") else {
                throw STARTTLSError.unexpectedResponse(protocol: .pop3, line: line)
            }
            phase = .upgraded
            return .upgradeToTLS(initialServerGreeting: savedGreeting)

        default:
            return nil
        }
    }

    // MARK: - Line Framing

    /// Extracts the next `LF`-terminated line from `lineBuffer`, preserving raw bytes so
    /// replayed greetings retain original `CRLF` endings.
    private mutating func popNextLine() -> Data? {
        guard let lfIndex = lineBuffer.firstIndex(of: 0x0A) else {
            return nil
        }
        let end = lineBuffer.index(after: lfIndex)
        let line = Data(lineBuffer[..<end])
        lineBuffer.removeSubrange(lineBuffer.startIndex..<end)
        return line
    }
}
