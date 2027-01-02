// PrinterDriver.swift
// PAPProtocol
//
// What AfterTalk can print to. Each protocol that printers take jobs over has a driver, listed in
// ``PrinterDrivers`` with its printers. The Chooser, `aft print`, the MCP tools and the AirPrint Bridge ask there.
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

    /// Resolved NBP object for protocols that address the queue by name (§4.7).
    public let object: String?

    public init(io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress, object: String? = nil) {
        self.object = object
        self.io = io
        self.localAddress = localAddress
    }

    public init(_ client: AppleTalkClient, object: String? = nil) {
        self.init(io: client.io, localAddress: client.address, object: object)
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

/// Prints to printers that take jobs over the same protocol. To add one, write the type and list it in
/// ``PrinterDrivers/all``.
public protocol PrinterDriver: Sendable {
    /// The printers that it can print to.
    var printers: [ClassicPrinterType] { get }

    /// Whether it can print to printers that are registered with this NBP type (*Inside AppleTalk, 2nd Ed.*, Ch. 7
    /// p. 7-4). Says yes for `printers`, unless a driver has its own answer.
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

extension PrinterDriver {
    public func supports(nbpType: String) -> Bool {
        ClassicPrinterType.from(nbpType: nbpType).map(printers.contains) ?? false
    }
}

/// The drivers that AfterTalk has.
public enum PrinterDrivers {
    /// The one list of printers. A printer that is added here shows in the Chooser and can be printed to everywhere.
    ///
    /// Menus and help texts list the printers in this order.
    public static let all: [any PrinterDriver] = [
        PAPPrinterDriver(),
        RasterPAPPrinterDriver(.imageWriterII, .imageWriterLQ, .deskWriter),
        StyleWriterPrinterDriver(.styleWriter),
        RasterPAPPrinterDriver(.epsonStylus),
        EpsonSharedPrinterDriver(),
        CanonSharedPrinterDriver.bjc4550,
        CanonSharedPrinterDriver.bjc2100,
        RasterPAPPrinterDriver(.colorStyleWriter4500, .colorStyleWriter6500),
        StyleWriterPrinterDriver(.laserWriter300),
    ]

    /// The drivers in use: ``all``, unless a test gives its task a list of its own.
    @TaskLocal public static var registered = all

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

/// Prints over PAP (*Inside AppleTalk, 2nd Ed.*, Ch. 10) to LaserWriters, and to printers that AfterTalk doesn't
/// know.
public struct PAPPrinterDriver: PrinterDriver {
    public let printers = [ClassicPrinterType.laserWriter]

    public init() {}

    public func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data {
        try await PrintOutputBackend.prepareJobAsync(from: file, for: printer, colorMode: color)
    }

    /// Sends `SendStatus`, which needs no connection (Ch. 10 p. 10-12).
    public func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus {
        let reply = try await PAPClient(link).getStatusReply(at: printer)
        return PrinterStatus(text: reply.status, flags: reply.rawStatus)
    }

    public func send(
        _ job: Data,
        to printer: AppleTalkAddress,
        over link: PrinterLink,
        status: (@Sendable (String) -> Void)?,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {
        try await PAPClient(link).sendJob(job, to: printer, statusHandler: status, progress: progress)
    }
}

/// Prints over PAP to printers that don't know PostScript (``RasterPrinterFormat``).
///
/// A PAP printer should answer the end of a job with an end of its own (Ch. 10), but some never do. An EPSON
/// Stylus Color 800 with a LocalTalk card left netatalk's `pap` waiting for ever, and then stayed busy until its
/// plug was pulled (netatalk-admins, September 1997, messages 801 and 809). The Mac drivers of ImageWriters never
/// ask for it: they close the connection once the printer has taken everything. So this driver does too, after
/// ``endOfJobWait``.
///
/// StyleWriters that a Mac shares are not among its printers, see ``StyleWriterPrinterDriver``.
public struct RasterPAPPrinterDriver: PrinterDriver {
    /// How long a printer that has the whole job may take to say that the job has ended.
    public static let endOfJobWait = Duration.seconds(10)

    public let printers: [ClassicPrinterType]
    private let base = PAPPrinterDriver()

    public init(_ printers: ClassicPrinterType...) {
        self.printers = printers
    }

    public func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data {
        try await base.makeJob(from: file, for: printer, color: color)
    }

    public func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus {
        try await base.status(of: printer, over: link)
    }

    public func send(
        _ job: Data,
        to printer: AppleTalkAddress,
        over link: PrinterLink,
        status: (@Sendable (String) -> Void)?,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {
        try await PAPClient(link).sendJob(
            job, to: printer, endOfJobWait: Self.endOfJobWait, statusHandler: status, progress: progress
        )
    }
}

extension PAPClient {
    fileprivate init(_ link: PrinterLink) {
        self.init(io: link.io, localSocket: link.localAddress.socket)
    }
}
