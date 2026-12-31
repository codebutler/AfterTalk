// PrinterDriver.swift
// PAPProtocol
//
// What AfterTalk can print to. Each protocol that printers take jobs over has a driver, registered in
// ``PrinterDrivers``. The Chooser, `aft print`, the MCP tools and the AirPrint Bridge ask there.
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 7: a printer's NBP type tells what it speaks (p. 7-4).
// - Inside AppleTalk, Second Edition (1990), Chapter 10: Printer Access Protocol, which ``PAPPrinterDriver`` uses.

public import Foundation
public import AppleTalkCore

/// The AppleTalk connection that a driver may use while it talks to a printer.
public struct PrinterLink: Sendable {
    /// Open already. The caller closes it.
    public let io: any AppleTalkDatagramIO
    /// This computer's address, with the socket at which replies arrive.
    public let localAddress: AppleTalkAddress

    public init(io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        self.io = io
        self.localAddress = localAddress
    }

    public init(_ client: AppleTalkClient) {
        self.init(io: client.io, localAddress: client.address)
    }
}

/// What a printer says about itself.
public struct PrinterStatus: Equatable, Sendable {
    /// In words, empty if the printer has nothing to say.
    public let text: String
    /// The two bytes of flags that ImageWriters send instead of words (``ImageWriterStatusBitmask``).
    public let flags: Data

    public init(text: String, flags: Data = Data()) {
        self.text = text
        self.flags = flags
    }
}

/// Prints to all printers of one kind. To add one, write the type and list it in ``PrinterDrivers/registered``.
public protocol PrinterDriver: Sendable {
    /// Whether this driver can print to printers that are registered with this NBP type
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4).
    func supports(nbpType: String) -> Bool

    /// Converts a file to what ``send(_:to:over:status:progress:)`` takes.
    ///
    /// - Parameter color: Whether to print in color, where the printer can.
    func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data

    /// Asks the printer how it is, without printing.
    func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus

    /// Prints a job, and returns when the printer has taken all of it.
    ///
    /// - Parameters:
    ///   - status: Called with what the printer says while it is busy.
    ///   - progress: Called with the number of bytes sent, and of all bytes.
    func send(
        _ job: Data,
        to printer: AppleTalkAddress,
        over link: PrinterLink,
        status: (@Sendable (String) -> Void)?,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws
}

/// The drivers that AfterTalk has.
public enum PrinterDrivers {
    /// The list to add a new driver to. Its printers then show in the Chooser and can be printed to everywhere.
    ///
    /// Tests can give a task a list of their own.
    @TaskLocal public static var registered: [any PrinterDriver] = [PAPPrinterDriver()]

    /// The driver for printers of this NBP type, or `nil` if AfterTalk can't print to them.
    public static func driver(forNBPType nbpType: String) -> (any PrinterDriver)? {
        registered.first { $0.supports(nbpType: nbpType) }
    }

    /// The driver for printers of this family.
    ///
    /// Throws ``PrintBackendError/printerNotSupported(_:)`` if there is none.
    public static func driver(for printer: ClassicPrinterType) throws -> any PrinterDriver {
        guard let driver = driver(forNBPType: printer.nbpType) else {
            throw PrintBackendError.printerNotSupported(printer)
        }
        return driver
    }

    /// The driver for a printer that was looked up, by its NBP type.
    ///
    /// A type that AfterTalk doesn't know was named by the user, for example a print spooler's. It is
    /// treated as a LaserWriter. Throws ``PrintBackendError/printerNotSupported(_:)`` for a known printer
    /// without a driver.
    public static func driver(forPrinter nbpType: String) throws -> any PrinterDriver {
        try driver(forNBPType: nbpType) ?? driver(for: ClassicPrinterType.from(nbpType: nbpType) ?? .laserWriter)
    }

    /// The printer families that AfterTalk can print to.
    public static var supportedTypes: [ClassicPrinterType] {
        ClassicPrinterType.allCases.filter { driver(forNBPType: $0.nbpType) != nil }
    }
}

/// Prints over PAP (*Inside AppleTalk, 2nd Ed.*, Ch. 10), as LaserWriters, ImageWriters and DeskWriters do.
///
/// Color StyleWriters that a Mac shares are not among them. They listen for ADSP connections and take a
/// QuickDraw spool file (`Printer Share` 1.1.3 `CODE 12` and `13`, `docs/reverse-engineering/05-printers.md`
/// §4). A PAP `OpenConn` gets no answer from them.
public struct PAPPrinterDriver: PrinterDriver {
    public init() {}

    public func supports(nbpType: String) -> Bool {
        ClassicPrinterType.from(nbpType: nbpType)?.transport == .pap
    }

    public func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data {
        try await PrintOutputBackend.prepareJobAsync(from: file, for: printer, colorMode: color)
    }

    /// Sends `SendStatus`, which needs no connection (Ch. 10 p. 10-12).
    public func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus {
        let reply = try await client(link).getStatusReply(at: printer)
        return PrinterStatus(text: reply.status, flags: reply.rawStatus)
    }

    public func send(
        _ job: Data,
        to printer: AppleTalkAddress,
        over link: PrinterLink,
        status: (@Sendable (String) -> Void)?,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {
        try await client(link).sendJob(job, to: printer, statusHandler: status, progress: progress)
    }

    private func client(_ link: PrinterLink) -> PAPClient {
        PAPClient(io: link.io, localSocket: link.localAddress.socket)
    }
}
