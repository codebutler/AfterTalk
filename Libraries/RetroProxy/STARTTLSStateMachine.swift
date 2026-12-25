// STARTTLSStateMachine.swift
// RetroProxy
//
// Pure-Swift client-side STARTTLS protocol negotiation state machine for:
// - SMTP (RFC 3207): 220 greeting -> EHLO -> 250 STARTTLS -> STARTTLS -> 220 Ready
// - IMAP (RFC 2595/3501): * OK greeting -> CAPABILITY -> STARTTLS -> OK
// - POP3 (RFC 2595): +OK greeting -> STLS -> +OK
//
// Captures the server's initial greeting so that once the upstream connection is
// upgraded to TLS, the bridge can replay that greeting to the plaintext Classic Mac
// mail client (Eudora, Claris Emailer, Outlook Express), matching stunnel client mode.

import Foundation

public enum STARTTLSError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedResponse(protocol: STARTTLSProtocol, line: String)
    case startTLSNotAdvertised(protocol: STARTTLSProtocol)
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

public enum STARTTLSAction: Sendable, Equatable {
    /// Wait for more bytes from the upstream server.
    case waitForMoreData
    /// Send plaintext command bytes to the upstream server.
    case sendToUpstream(Data)
    /// Negotiation succeeded: upgrade the upstream socket to TLS, then deliver
    /// `initialServerGreeting` to the local plaintext client before piping.
    case upgradeToTLS(initialServerGreeting: Data)
}

public struct STARTTLSStateMachine: Sendable {
    public let `protocol`: STARTTLSProtocol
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

    public init(protocol proto: STARTTLSProtocol, clientHostname: String = "aftertalk.local") {
        self.protocol = proto
        self.clientHostname = clientHostname
    }

    public var isUpgraded: Bool {
        phase == .upgraded
    }

    /// Feeds bytes received from the upstream server before TLS upgrade and returns
    /// ordered actions to take (e.g., send command, upgrade to TLS).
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

    // MARK: - SMTP (RFC 3207)

    private mutating func handleSMTPLine(_ line: String, rawLine: Data) throws -> STARTTLSAction? {
        guard line.count >= 3, let code = Int(line.prefix(3)) else {
            throw STARTTLSError.unexpectedResponse(protocol: .smtp, line: line)
        }
        let isContinuation = line.count >= 4 && line[line.index(line.startIndex, offsetBy: 3)] == "-"

        switch phase {
        case .waitingGreeting:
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

    // MARK: - IMAP (RFC 2595 / RFC 3501)

    private mutating func handleIMAPLine(_ line: String, rawLine: Data) throws -> STARTTLSAction? {
        let upper = line.uppercased()

        switch phase {
        case .waitingGreeting:
            guard upper.hasPrefix("* OK") || upper.hasPrefix("* PREAUTH") else {
                throw STARTTLSError.unexpectedResponse(protocol: .imap, line: line)
            }
            savedGreeting.append(rawLine)
            phase = .imapWaitingCapability
            return .sendToUpstream(Data("A000 CAPABILITY\r\n".utf8))

        case .imapWaitingCapability:
            if upper.hasPrefix("* CAPABILITY") {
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
            // Ignore other untagged status lines during CAPABILITY
            return nil

        case .imapWaitingSTARTTLS:
            if upper.hasPrefix("A001 OK") {
                phase = .upgraded
                return .upgradeToTLS(initialServerGreeting: savedGreeting)
            }
            if upper.hasPrefix("A001 ") {
                throw STARTTLSError.unexpectedResponse(protocol: .imap, line: line)
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: - POP3 (RFC 2595)

    private mutating func handlePOP3Line(_ line: String, rawLine: Data) throws -> STARTTLSAction? {
        let upper = line.uppercased()

        switch phase {
        case .waitingGreeting:
            guard upper.hasPrefix("+OK") else {
                throw STARTTLSError.unexpectedResponse(protocol: .pop3, line: line)
            }
            savedGreeting.append(rawLine)
            phase = .pop3WaitingSTLS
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
