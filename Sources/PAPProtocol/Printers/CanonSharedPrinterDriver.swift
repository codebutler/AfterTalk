// CanonSharedPrinterDriver.swift
// PAPProtocol
//
// Prints to a Canon BJC printer that a Mac shares.
//
// References:
// - `BJ Backgrounder` 1.00B `CODE 3` and `6`, which answers, and `BJC-4550(Server)` 1.00B `PRNT -8173`, which asks.
//   `BJC-2100(Server)` 3.42 sends the same messages
//   (`docs/reverse-engineering/05-printers.md` §4.6).
// - Inside AppleTalk, Second Edition (1990), Chapter 12: ADSP.

import AppleTalkCore
import Foundation

extension ClassicPrinterType {
    /// Canon BJC-4550 that a Mac shares with Canon's own driver.
    public static let canonBJC4550 = ClassicPrinterType(
        token: "bjc4550",
        displayName: "Shared Canon BJC-4550",
        nbpType: "BJC-4550.Backgrounder",
        kind: .inkjet, transport: "canonADSP",
        jobFormat: .printFile(.canonBJC4550)
    )

    /// Canon BJC-2100 that a Mac shares with Canon's own driver.
    public static let canonBJC2100 = ClassicPrinterType(
        token: "bjc2100",
        displayName: "Shared Canon BJC-2100",
        nbpType: "BJC-2100.Backgrounder",
        kind: .inkjet, transport: "canonADSP",
        jobFormat: .printFile(.canonBJC2100)
    )
}

extension StyleWriterPrintFile.Model {
    /// The pages of `BJC-4550(Server)` 1.00B. The pictures are as Apple's, in another file (``CanonSpool``).
    public static let canonBJC4550 = Self(
        canon: .bjc4550, paper: [-8, -9, 784, 603], paperDots: [-40, -45, 3920, 3015], mark: [0xB3, 0x02]
    )

    /// The pages of `BJC-2100(Server)` 3.42.
    public static let canonBJC2100 = Self(
        canon: .bjc2100, paper: [-8, -17, 784, 595], paperDots: [-40, -85, 3920, 2975], mark: [0xB4, 0x02]
    )

    /// - Parameter mark: `wDev`, which each driver has a number of its own for.
    private init(canon format: CanonSpool.Format, paper: [Int], paperDots: [Int], mark: [UInt8]) {
        self.init(
            name: "Canon \(format.driverName)", pageWidth: format.dots.width / 5, pageHeight: format.dots.height / 5,
            paper: paper, paperDots: paperDots, mark: .init(offset: 24, bytes: mark),
            printRecord: { _ in format.printRecord }
        )
    }
}

/// Prints to Canon BJC printers that a Mac shares from Canon's own driver.
///
/// The printer has no network port. `BJ Backgrounder` on the Mac takes a ``CanonSpool`` over ADSP, and the Mac prints
/// it with Canon's driver, so this one never makes the printer's own data.
struct CanonSharedPrinterDriver: PrinterDriver {
    let printers: [ClassicPrinterType]
    /// The jobs of Canon's driver for this printer, whatever printer a saved job was made for.
    private let format: CanonSpool.Format

    /// How long the Mac may take to answer, or to report progress with the jobs before this one. Tests shorten it.
    private let answerWait: Duration

    static let bjc4550 = Self(.canonBJC4550, format: .bjc4550)
    static let bjc2100 = Self(.canonBJC2100, format: .bjc2100)

    init(_ printer: ClassicPrinterType, format: CanonSpool.Format, answerWait: Duration = .seconds(300)) {
        printers = [printer]
        self.format = format
        self.answerWait = answerWait
    }

    /// Makes the same kind of job as for a StyleWriter. ``send(_:to:over:status:progress:)`` turns it into Canon's.
    func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data {
        try await StyleWriterPrinterDriver.makePrintFile(from: file, for: printer, color: color)
    }

    /// Opens a connection and closes it. The Mac says nothing about the printer, only how long its queue is once a
    /// job is announced.
    func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus {
        try await withSession(at: printer, over: link) { _ in }
        return PrinterStatus(text: "Shared by a Mac")
    }

    /// Announces the job, waits until the Mac has no other job to take, and sends the pages and their description.
    ///
    /// The Mac prints it after this returns, and shows its user any problem with the printer.
    func send(
        _ job: Data,
        to printer: AppleTalkAddress,
        over link: PrinterLink,
        status: (@Sendable (String) -> Void)?,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {
        let spool = try CanonSpool(job: job, format: format)
        try await withSession(at: printer, over: link) { session in
            try await session.send(.hello, user: spool.user, document: spool.title)
            while case let ahead = try await session.jobsAhead(), ahead > 0 {
                status?(ahead == 1 ? "Waiting for another job" : "Waiting for \(ahead) other jobs")
            }
            for start in stride(from: 0, to: spool.data.count, by: Session.blockSize) {
                let block = spool.data[start..<min(start + Session.blockSize, spool.data.count)]
                try await session.send(.data, argument: 1, body: Data(block))
                progress?(start + block.count, spool.data.count)
            }
            try await session.send(.endOfData)
            for resources in spool.resources {
                let body = CanonSpool.message(resources)
                try await session.send(.resources, argument: UInt32(resources.count), body: body)
            }
            // The Mac compares this length with what arrived, and only answers if they are the same.
            try await session.send(.check, argument: UInt32(spool.data.count))
            _ = try await session.jobsAhead()
            try await session.send(.print)
            // Nothing answers this. Only the acknowledgement tells that the Mac got it.
            try await session.connection.flush()
        }
    }

    /// Why a job could not be handed to the Mac.
    enum Failure: Error, Equatable, CustomStringConvertible {
        case invalidJob
        /// The Mac ended the connection or sent something else than `BJ Backgrounder` does.
        case unexpectedReply
        /// The Mac is connected, but the jobs before this one don't move on.
        case queueStuck
        /// The Mac could not store the job. The number is a Mac OS error, such as -34 for a full disk.
        case macError(Int)

        var description: String {
            switch self {
            case .invalidJob: "This file is not a print job for a shared Canon printer."
            case .unexpectedReply: "The Mac that shares this printer ended the connection or sent a wrong reply."
            case .queueStuck: "The Mac that shares this printer is busy with another job. Look at its screen and try again."
            case .macError(let code): "The Mac that shares this printer could not store the job (error \(code))."
            }
        }
    }

    private func withSession(
        at printer: AppleTalkAddress, over link: PrinterLink, _ body: (Session) async throws -> Void
    ) async throws {
        let connection = try await ADSPConnection.connect(
            to: printer, over: link.io, localSocket: link.localAddress.socket
        )
        // `BJ Backgrounder` reports a file error with an attention message (Ch. 12 p. 12-19), and then listens no more.
        let problem = Task {
            let message = await connection.receiveAttention()
            if message != nil { await connection.close(abort: true) }
            return message
        }
        do {
            try await body(Session(connection: connection, answerWait: answerWait))
            await connection.close()
            problem.cancel()
        } catch {
            await connection.close(abort: true)
            if let message = await problem.value { throw Failure(message) }
            throw error
        }
    }

    /// The messages of `BJ Backgrounder`, each with a header of 302 bytes, big-endian:
    /// ```
    /// 0   u8   0
    /// 1   u8   0 before the job is accepted, 1 for the job itself
    /// 2   u8   what it is, see ``Command``
    /// 3   u8   0
    /// 4   u32  a number that depends on the command
    /// 8   u32  length of what follows the header
    /// 12  34   user, a Pascal string, only in the hello
    /// 46  256  document, a Pascal string, only in the hello
    /// ```
    /// The end of each message is marked with ADSP's end-of-message bit (Ch. 12 p. 12-9).
    private struct Session {
        static let headerSize = 302
        /// The most data that Canon's driver puts in one message.
        static let blockSize = 3072

        enum Command {
            case hello, data, endOfData, print, resources, check

            /// Bytes 1 and 2 of the header.
            var bytes: [UInt8] {
                switch self {
                case .hello: [0, 1]
                case .data: [1, 0]
                case .endOfData: [1, 1]
                case .print: [1, 2]
                case .resources: [1, 4]
                case .check: [1, 0xFF]
                }
            }
        }

        let connection: ADSPConnection
        let answerWait: Duration

        func send(
            _ command: Command, argument: UInt32 = 0, user: String = "", document: String = "", body: Data = Data()
        ) async throws {
            var message = Data(capacity: Self.headerSize + body.count)
            message.append(0)
            message.append(contentsOf: command.bytes)
            message.append(0)
            for value in [argument, UInt32(body.count)] {
                for shift in [24, 16, 8, 0] { message.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
            }
            message.append(user.pascalField(34))
            message.append(document.pascalField(256))
            message.append(body)
            try await connection.send(message, eom: true)
        }

        /// Reads the Mac's answer, command 4, and returns how many jobs it takes before this one.
        ///
        /// While it is not 0, the Mac sends another answer each time the number changes.
        ///
        /// Throws ``Failure/queueStuck`` if none comes within ``answerWait``.
        func jobsAhead() async throws -> Int {
            try await withThrowingTaskGroup(of: Int?.self) { group in
                group.addTask { try await self.nextAnswer() }
                group.addTask {
                    try await Task.sleep(for: self.answerWait)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let count = first else { throw Failure.queueStuck }
                return count
            }
        }

        private func nextAnswer() async throws -> Int {
            var reply = Data()
            while true {
                guard let part = try await connection.receive() else { throw Failure.unexpectedReply }
                reply.append(part.data)
                if part.eom { break }
                guard reply.count <= Self.headerSize else { throw Failure.unexpectedReply }
            }
            guard reply.count >= 12, Array(reply.prefix(3)) == [0, 0, 4] else { throw Failure.unexpectedReply }
            return reply.dropFirst(8).prefix(4).reduce(0) { $0 << 8 | Int($1) }
        }
    }
}

extension CanonSharedPrinterDriver.Failure {
    /// The error number is in the data of the attention message.
    fileprivate init(_ message: ADSPAttentionMessage) {
        let bytes = message.data.prefix(2)
        self = bytes.count == 2
            ? .macError(Int(Int16(bitPattern: bytes.reduce(0) { $0 << 8 | UInt16($1) }))) : .unexpectedReply
    }
}

#if !os(WASI)
extension CanonSharedPrinterDriver.Failure: LocalizedError {
    var errorDescription: String? { description }
}
#endif
