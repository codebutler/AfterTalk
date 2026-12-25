// LPRProtocol.swift
// PAPProtocol
//
// RFC 1179 Line Printer Daemon (LPD / LPR) wire parser, control file parser,
// and deterministic session state machine.
//
// Supports Classic Mac OS 8.1-9 LaserWriter 8.5.1+ Desktop Printer Utility (LPR)
// and standard Unix/macOS `lpr` / `lpq` clients, including both fixed-length
// and 0-length (stream-until-EOF) data file transfers.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Constants

public enum LPRConstants {
    public static let defaultPort: UInt16 = 515
    public static let ackByte: UInt8 = 0x00
    public static let nakByte: UInt8 = 0x01
    public static let defaultMaxControlFileBytes: Int = 1 * 1024 * 1024
    public static let defaultMaxDataFileBytes: Int = 256 * 1024 * 1024
    public static let defaultMaxCommandLineBytes: Int = 4096
}

// MARK: - Daemon Commands (RFC 1179 Section 5)

public enum LPRDaemonCommand: Equatable, Sendable {
    /// `0x01 <queue>\n` — Print any waiting jobs.
    case printWaitingJobs(queue: String)
    /// `0x02 <queue>\n` — Receive a printer job (enters subcommand loop).
    case receiveJob(queue: String)
    /// `0x03 <queue>[ <list>]\n` — Send queue state (short).
    case sendQueueStateShort(queue: String, list: [String])
    /// `0x04 <queue>[ <list>]\n` — Send queue state (long).
    case sendQueueStateLong(queue: String, list: [String])
    /// `0x05 <queue> <agent>[ <list>]\n` — Remove jobs.
    case removeJobs(queue: String, agent: String, list: [String])

    /// Parse an LF-stripped daemon command line (tolerates trailing CR).
    public static func parse(_ line: Data) -> LPRDaemonCommand? {
        var bytes = line
        if bytes.last == 0x0D {
            bytes = bytes.dropLast()
        }
        guard let opcode = bytes.first else { return nil }
        let restData = bytes.dropFirst()
        let rest = decodeLPRText(Data(restData))

        switch opcode {
        case 0x01:
            let queue = rest.trimmingCharacters(in: .whitespaces)
            return .printWaitingJobs(queue: queue)

        case 0x02:
            let queue = rest.trimmingCharacters(in: .whitespaces)
            return .receiveJob(queue: queue)

        case 0x03:
            let tokens = splitWhitespaceTokens(rest)
            let queue = tokens.first ?? ""
            let list = tokens.count > 1 ? Array(tokens.dropFirst()) : []
            return .sendQueueStateShort(queue: queue, list: list)

        case 0x04:
            let tokens = splitWhitespaceTokens(rest)
            let queue = tokens.first ?? ""
            let list = tokens.count > 1 ? Array(tokens.dropFirst()) : []
            return .sendQueueStateLong(queue: queue, list: list)

        case 0x05:
            let tokens = splitWhitespaceTokens(rest)
            let queue = tokens.first ?? ""
            let agent = tokens.count > 1 ? tokens[1] : ""
            let list = tokens.count > 2 ? Array(tokens.dropFirst(2)) : []
            return .removeJobs(queue: queue, agent: agent, list: list)

        default:
            return nil
        }
    }
}

// MARK: - Receive Job Subcommands (RFC 1179 Section 6)

public enum LPRReceiveSubcommand: Equatable, Sendable {
    /// `0x01\n` — Abort current job reception and discard buffered files.
    case abortJob
    /// `0x02 <count> <name>\n` — Receive control file.
    case receiveControlFile(byteCount: Int, fileName: String)
    /// `0x03 <count> <name>\n` — Receive data file (`byteCount == 0` streams until EOF).
    case receiveDataFile(byteCount: Int, fileName: String)

    /// Parse an LF-stripped receive-job subcommand line (tolerates trailing CR).
    public static func parse(_ line: Data) -> LPRReceiveSubcommand? {
        var bytes = line
        if bytes.last == 0x0D {
            bytes = bytes.dropLast()
        }
        guard let opcode = bytes.first else { return nil }
        let restData = bytes.dropFirst()
        let rest = decodeLPRText(Data(restData))

        switch opcode {
        case 0x01:
            return .abortJob

        case 0x02:
            guard let (count, name) = parseCountAndName(rest) else { return nil }
            return .receiveControlFile(byteCount: count, fileName: name)

        case 0x03:
            guard let (count, name) = parseCountAndName(rest) else { return nil }
            return .receiveDataFile(byteCount: count, fileName: name)

        default:
            return nil
        }
    }

    private static func parseCountAndName(_ text: String) -> (Int, String)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard let splitIdx = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return nil
        }
        let countToken = String(trimmed[..<splitIdx])
        let nameToken = String(trimmed[splitIdx...]).trimmingCharacters(in: .whitespaces)
        guard let count = Int(countToken), count >= 0, !nameToken.isEmpty else {
            return nil
        }
        return (count, nameToken)
    }
}

// MARK: - Control File (RFC 1179 Section 7)

public struct LPRPrintDirective: Equatable, Sendable {
    /// RFC 1179 format specifier: `'f'` (formatted), `'l'` (raw/leave control chars), `'o'` (PostScript), etc.
    public let format: Character
    public let fileName: String

    public init(format: Character, fileName: String) {
        self.format = format
        self.fileName = fileName
    }
}

public struct LPRControlFile: Equatable, Sendable {
    /// `H` — Host name of the originating machine.
    public var host: String?
    /// `P` — User identification.
    public var user: String?
    /// `J` — Job name for banner page.
    public var jobName: String?
    /// `N` — Name of source file.
    public var sourceFileName: String?
    /// `C` — Class name for banner page.
    public var className: String?
    /// `L` — Banner page user name.
    public var bannerUser: String?
    /// `T` — Title for `pr` formatting.
    public var prTitle: String?
    /// Print file directives (`f`, `l`, `o`, and other RFC 1179 print format commands).
    public var printDirectives: [LPRPrintDirective]
    /// `U` — Unlink file directives.
    public var unlinks: [String]
    /// Raw non-empty lines preserved in order.
    public var rawLines: [String]

    public init(
        host: String? = nil,
        user: String? = nil,
        jobName: String? = nil,
        sourceFileName: String? = nil,
        className: String? = nil,
        bannerUser: String? = nil,
        prTitle: String? = nil,
        printDirectives: [LPRPrintDirective] = [],
        unlinks: [String] = [],
        rawLines: [String] = []
    ) {
        self.host = host
        self.user = user
        self.jobName = jobName
        self.sourceFileName = sourceFileName
        self.className = className
        self.bannerUser = bannerUser
        self.prTitle = prTitle
        self.printDirectives = printDirectives
        self.unlinks = unlinks
        self.rawLines = rawLines
    }

    private static let printFormatCodes: Set<Character> = [
        "f", "l", "o", "c", "d", "g", "n", "p", "r", "t", "v",
    ]

    /// Parse RFC 1179 control file bytes (handles LF and CRLF, UTF-8 with MacRoman fallback).
    public static func parse(_ data: Data) -> LPRControlFile {
        let text = decodeLPRText(data)
        var cf = LPRControlFile()

        for line in splitControlFileLines(text) {
            guard let code = line.first else { continue }
            cf.rawLines.append(line)
            let value = String(line.dropFirst())

            switch code {
            case "H":
                if !value.isEmpty { cf.host = value }
            case "P":
                if !value.isEmpty { cf.user = value }
            case "J":
                if !value.isEmpty { cf.jobName = value }
            case "N":
                if !value.isEmpty { cf.sourceFileName = value }
            case "C":
                if !value.isEmpty { cf.className = value }
            case "L":
                if !value.isEmpty { cf.bannerUser = value }
            case "T":
                if !value.isEmpty { cf.prTitle = value }
            case "U":
                if !value.isEmpty { cf.unlinks.append(value) }
            default:
                if printFormatCodes.contains(code), !value.isEmpty {
                    cf.printDirectives.append(LPRPrintDirective(format: code, fileName: value))
                }
            }
        }

        return cf
    }
}

// MARK: - Received Job Models

public struct LPRCompletedRawJob: Equatable, Sendable {
    public let queue: String
    public let dataFileName: String
    public let data: Data
    public let controlFile: LPRControlFile?

    public init(queue: String, dataFileName: String, data: Data, controlFile: LPRControlFile?) {
        self.queue = queue
        self.dataFileName = dataFileName
        self.data = data
        self.controlFile = controlFile
    }
}

public struct LPRReceivedJob: Equatable, Sendable {
    public let id: UUID
    public let queue: String
    public let dataFileName: String
    public let data: Data
    public let controlFile: LPRControlFile?
    public let metadata: PostScriptMetadata
    public let peerAddress: String
    public let receivedAt: Date

    public init(
        id: UUID = UUID(),
        queue: String,
        dataFileName: String,
        data: Data,
        controlFile: LPRControlFile? = nil,
        metadata: PostScriptMetadata? = nil,
        peerAddress: String = "",
        receivedAt: Date = Date()
    ) {
        self.id = id
        self.queue = queue
        self.dataFileName = dataFileName
        self.data = data
        self.controlFile = controlFile
        self.metadata = metadata ?? PostScriptMetadata.parse(data)
        self.peerAddress = peerAddress
        self.receivedAt = receivedAt
    }

    /// Best human-readable job title (control file `J` -> PostScript `%%Title:` -> control file `N` -> `"Untitled"`).
    public var title: String {
        if let j = nonEmptyTrimmed(controlFile?.jobName) { return j }
        if let psTitle = nonEmptyTrimmed(metadata.title) { return psTitle }
        if let n = nonEmptyTrimmed(controlFile?.sourceFileName) { return n }
        return "Untitled"
    }

    /// Best originating user name (control file `P` -> PostScript `%%For:`).
    public var user: String? {
        nonEmptyTrimmed(controlFile?.user) ?? nonEmptyTrimmed(metadata.forUser)
    }

    /// Best originating host name (control file `H` -> TCP peer address).
    public var host: String? {
        nonEmptyTrimmed(controlFile?.host) ?? nonEmptyTrimmed(peerAddress)
    }

    /// Effective queue name (falls back to `"lp"` if the client sent an empty queue name).
    public var effectiveQueue: String {
        let q = queue.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? "lp" : q
    }

    /// Compact `user@host` (or host/IP) summary suitable for logs and UI rows.
    public var userHostDisplay: String {
        switch (user, host) {
        case (let u?, let h?):
            return "\(u)@\(h)"
        case (let u?, nil):
            return u
        case (nil, let h?):
            return h
        case (nil, nil):
            return "LPR"
        }
    }
}

// MARK: - Deterministic Session State Machine

public enum LPRSessionAction: Equatable, Sendable {
    case sendAck
    case sendNak
    case sendQueueStatus(queue: String, long: Bool, list: [String])
    case emitJob(LPRCompletedRawJob)
    case closeConnection
}

/// Pure, deterministic RFC 1179 per-connection protocol state machine.
public struct LPRSessionStateMachine: Sendable {
    private enum Phase {
        case awaitingCommand
        case awaitingSubcommand(queue: String)
        case receivingControlFile(queue: String, fileName: String, expectedBytes: Int, received: Data)
        case receivingDataFileFixed(queue: String, fileName: String, expectedBytes: Int, received: Data)
        case receivingDataFileUntilEOF(queue: String, fileName: String, received: Data)
        case closed
    }

    private struct ReceivedDataFile {
        let name: String
        let data: Data
    }

    public let maxControlFileBytes: Int
    public let maxDataFileBytes: Int
    public let maxCommandLineBytes: Int

    private var phase: Phase = .awaitingCommand
    private var buffer = Data()
    private var activeQueue: String = ""
    private var controlFile: LPRControlFile?
    private var dataFiles: [ReceivedDataFile] = []
    private var finishedEOF = false

    public init(
        maxControlFileBytes: Int = LPRConstants.defaultMaxControlFileBytes,
        maxDataFileBytes: Int = LPRConstants.defaultMaxDataFileBytes,
        maxCommandLineBytes: Int = LPRConstants.defaultMaxCommandLineBytes
    ) {
        self.maxControlFileBytes = maxControlFileBytes
        self.maxDataFileBytes = maxDataFileBytes
        self.maxCommandLineBytes = maxCommandLineBytes
    }

    public var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }

    /// Feed incoming TCP bytes and return the ordered list of protocol actions to perform.
    public mutating func feed(_ chunk: Data) -> [LPRSessionAction] {
        guard !chunk.isEmpty, !isClosed else { return [] }
        buffer.append(chunk)

        var actions: [LPRSessionAction] = []

        loop: while !isClosed {
            switch phase {
            case .awaitingCommand:
                guard let line = extractLine() else {
                    if buffer.count > maxCommandLineBytes {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                    }
                    break loop
                }
                guard let command = LPRDaemonCommand.parse(line) else {
                    phase = .closed
                    actions.append(.sendNak)
                    actions.append(.closeConnection)
                    break loop
                }
                switch command {
                case .printWaitingJobs:
                    phase = .closed
                    actions.append(.sendAck)
                    actions.append(.closeConnection)
                    break loop

                case .receiveJob(let queue):
                    activeQueue = queue
                    phase = .awaitingSubcommand(queue: queue)
                    actions.append(.sendAck)

                case .sendQueueStateShort(let queue, let list):
                    phase = .closed
                    actions.append(.sendQueueStatus(queue: queue, long: false, list: list))
                    actions.append(.closeConnection)
                    break loop

                case .sendQueueStateLong(let queue, let list):
                    phase = .closed
                    actions.append(.sendQueueStatus(queue: queue, long: true, list: list))
                    actions.append(.closeConnection)
                    break loop

                case .removeJobs:
                    phase = .closed
                    actions.append(.sendAck)
                    actions.append(.closeConnection)
                    break loop
                }

            case .awaitingSubcommand(let queue):
                guard let line = extractLine() else {
                    if buffer.count > maxCommandLineBytes {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                    }
                    break loop
                }
                guard let sub = LPRReceiveSubcommand.parse(line) else {
                    phase = .closed
                    actions.append(.sendNak)
                    actions.append(.closeConnection)
                    break loop
                }
                switch sub {
                case .abortJob:
                    controlFile = nil
                    dataFiles.removeAll()
                    actions.append(.sendAck)

                case .receiveControlFile(let count, let name):
                    guard count <= maxControlFileBytes else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    var storage = Data()
                    storage.reserveCapacity(min(count, 65_536))
                    phase = .receivingControlFile(queue: queue, fileName: name, expectedBytes: count, received: storage)
                    actions.append(.sendAck)

                case .receiveDataFile(let count, let name):
                    guard count <= maxDataFileBytes else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    if count == 0 {
                        phase = .receivingDataFileUntilEOF(queue: queue, fileName: name, received: Data())
                    } else {
                        var storage = Data()
                        storage.reserveCapacity(min(count, 65_536))
                        phase = .receivingDataFileFixed(queue: queue, fileName: name, expectedBytes: count, received: storage)
                    }
                    actions.append(.sendAck)
                }

            case .receivingControlFile(let queue, let fileName, let expectedBytes, var received):
                if received.count < expectedBytes {
                    let needed = expectedBytes - received.count
                    let available = min(needed, buffer.count)
                    if available == 0 {
                        phase = .receivingControlFile(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    received.append(buffer.prefix(available))
                    buffer.removeFirst(available)
                }
                if received.count == expectedBytes {
                    guard let terminator = buffer.first else {
                        phase = .receivingControlFile(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    buffer.removeFirst(1)
                    guard terminator == LPRConstants.ackByte else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    controlFile = LPRControlFile.parse(received)
                    phase = .awaitingSubcommand(queue: queue)
                    actions.append(.sendAck)
                } else {
                    phase = .receivingControlFile(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                    break loop
                }

            case .receivingDataFileFixed(let queue, let fileName, let expectedBytes, var received):
                if received.count < expectedBytes {
                    let needed = expectedBytes - received.count
                    let available = min(needed, buffer.count)
                    if available == 0 {
                        phase = .receivingDataFileFixed(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    received.append(buffer.prefix(available))
                    buffer.removeFirst(available)
                }
                if received.count == expectedBytes {
                    guard let terminator = buffer.first else {
                        phase = .receivingDataFileFixed(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    buffer.removeFirst(1)
                    guard terminator == LPRConstants.ackByte else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    dataFiles.append(ReceivedDataFile(name: fileName, data: received))
                    phase = .awaitingSubcommand(queue: queue)
                    actions.append(.sendAck)
                } else {
                    phase = .receivingDataFileFixed(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                    break loop
                }

            case .receivingDataFileUntilEOF(let queue, let fileName, var received):
                guard !buffer.isEmpty else {
                    phase = .receivingDataFileUntilEOF(queue: queue, fileName: fileName, received: received)
                    break loop
                }
                if received.count + buffer.count > maxDataFileBytes {
                    buffer.removeAll()
                    phase = .closed
                    actions.append(.sendNak)
                    actions.append(.closeConnection)
                    break loop
                }
                received.append(buffer)
                buffer.removeAll(keepingCapacity: true)
                phase = .receivingDataFileUntilEOF(queue: queue, fileName: fileName, received: received)
                break loop

            case .closed:
                break loop
            }
        }

        return actions
    }

    /// Signal TCP EOF (remote half-close or disconnect) and emit any completed jobs.
    public mutating func finishEOF() -> [LPRSessionAction] {
        guard !finishedEOF else { return [] }
        finishedEOF = true

        var actions: [LPRSessionAction] = []

        switch phase {
        case .receivingDataFileUntilEOF(_, let fileName, let received):
            dataFiles.append(ReceivedDataFile(name: fileName, data: received))
            actions.append(.sendAck)

        case .receivingDataFileFixed(_, let fileName, let expectedBytes, let received):
            if received.count == expectedBytes {
                dataFiles.append(ReceivedDataFile(name: fileName, data: received))
            }

        case .receivingControlFile(_, _, let expectedBytes, let received):
            if received.count == expectedBytes {
                controlFile = LPRControlFile.parse(received)
            }

        case .awaitingCommand, .awaitingSubcommand, .closed:
            break
        }

        if !dataFiles.isEmpty {
            let jobs = assembleCompletedJobs()
            for job in jobs {
                actions.append(.emitJob(job))
            }
        }

        if !isClosed {
            phase = .closed
            actions.append(.closeConnection)
        }
        return actions
    }

    /// Format an RFC 1179 §5.3 / §5.4 queue status text response.
    public static func formatQueueStatus(
        printerName: String,
        queue: String,
        long: Bool,
        activeJobCount: Int = 0
    ) -> String {
        let displayPrinter = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrinter = displayPrinter.isEmpty ? "AfterTalk LaserWriter" : displayPrinter
        let trimmedQueue = queue.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveQueue = trimmedQueue.isEmpty ? "lp" : trimmedQueue

        if long {
            if activeJobCount > 0 {
                return "\(effectivePrinter) (\(effectiveQueue)) is ready and printing\n\(activeJobCount) active job(s)\n"
            }
            return "\(effectivePrinter) (\(effectiveQueue)) is ready\nno entries\n"
        } else {
            if activeJobCount > 0 {
                return "\(effectivePrinter) is ready and printing\n\(activeJobCount) active job(s)\n"
            }
            return "\(effectivePrinter) is ready\nno entries\n"
        }
    }

    // MARK: - Helpers

    private mutating func extractLine() -> Data? {
        guard let nlIndex = buffer.firstIndex(of: 0x0A) else { return nil }
        let line = Data(buffer[buffer.startIndex..<nlIndex])
        let removeCount = buffer.distance(from: buffer.startIndex, to: nlIndex) + 1
        buffer.removeFirst(removeCount)
        return line
    }

    private func assembleCompletedJobs() -> [LPRCompletedRawJob] {
        var emitted: [LPRCompletedRawJob] = []
        var consumedIndices = Set<Int>()

        if let cf = controlFile, !cf.printDirectives.isEmpty {
            for directive in cf.printDirectives {
                if let idx = dataFiles.firstIndex(where: { $0.name == directive.fileName }) {
                    let df = dataFiles[idx]
                    emitted.append(LPRCompletedRawJob(
                        queue: activeQueue,
                        dataFileName: df.name,
                        data: df.data,
                        controlFile: cf
                    ))
                    consumedIndices.insert(idx)
                }
            }
        }

        for (idx, df) in dataFiles.enumerated() where !consumedIndices.contains(idx) {
            emitted.append(LPRCompletedRawJob(
                queue: activeQueue,
                dataFileName: df.name,
                data: df.data,
                controlFile: controlFile
            ))
        }

        return emitted
    }
}

// MARK: - Private Text Helpers

private func decodeLPRText(_ data: Data) -> String {
    if let utf8 = String(data: data, encoding: .utf8) {
        return utf8
    }
    return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
}

private func splitControlFileLines(_ text: String) -> [String] {
    var lines: [String] = []
    var current = ""
    var previousWasCR = false
    for scalar in text.unicodeScalars {
        if scalar == "\r" {
            if !current.isEmpty {
                lines.append(current)
                current = ""
            }
            previousWasCR = true
        } else if scalar == "\n" {
            if !previousWasCR && !current.isEmpty {
                lines.append(current)
                current = ""
            }
            previousWasCR = false
        } else {
            previousWasCR = false
            current.unicodeScalars.append(scalar)
        }
    }
    if !current.isEmpty {
        lines.append(current)
    }
    return lines
}

private func splitWhitespaceTokens(_ text: String) -> [String] {
    text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
}

private func nonEmptyTrimmed(_ value: String?) -> String? {
    guard let raw = value else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}
