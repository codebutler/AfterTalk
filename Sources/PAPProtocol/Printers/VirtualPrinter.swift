// VirtualPrinter.swift
// PAPProtocol
//
// What AfterTalk needs to pretend to be a printer on the network, apart from what it needs to print to one.

public import Foundation

/// How AfterTalk pretends to be a ``ClassicPrinterType``: what it answers, and how it reads the jobs of Macs.
public struct VirtualPrinter: Sendable {
    /// What a Mac's driver asks over the connection of a job, and doesn't print without an answer.
    public enum Queries: Sendable {
        case none
        /// PostScript comments (*Inside AppleTalk, 2nd Ed.*, Ch. 14 p. 14-12).
        case postScript
        /// `ESC ?`, answered with `"LQ[C][E/Fn][P]\r"`. Without an answer `LQ AppleTalk ImageWriter` v7.0.1 stops with
        /// alert -8136 (`PDEF 5` `FUN_00001820`, `FUN_00001dac` and `FUN_00001ce6`).
        case imageWriterLQ
        /// `ESC * r 0 K`, `ESC * r + 2 K` and `ESC * r + 3 K` for the model, the cartridge and the nozzles, each
        /// answered with `ESC \ <id> k <len> K <payload>\r`. Until then `DW 3.1 (AppleTalk)` shows "Waiting for
        /// DeskWriter" (`PDEF 100` `FUN_00001140`, `CODE 8157` `FUN_00000590`, `FUN_000008a2` and `FUN_00000c10`).
        case deskWriter
    }

    /// Turns a job into pages. Returns whether it ended too early, and a remark about it.
    public typealias Decoder = @Sendable (
        _ job: Data, _ options: PrintProcessingOptions, _ onPage: (RasterPage) throws -> Void
    ) throws -> (isTruncated: Bool, note: String?)

    /// The NBP name when nobody has given one, at most 32 characters (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4).
    public let name: String
    /// NBP types that it registers in addition to ``ClassicPrinterType/nbpType``.
    public let otherNBPTypes: [String]
    /// The socket that it listens at, different for each, so that one computer can have them all.
    public let socket: UInt8
    /// Ends the names of files with jobs as they came.
    public let fileExtension: String
    /// The PAP status in words (*Inside AppleTalk, 2nd Ed.*, Ch. 10 p. 10-12).
    public let idleStatus: String, busyStatus: String
    /// The PAP status as it is sent. Only ImageWriters send something else than the words.
    public let idleStatusBytes: Data, busyStatusBytes: Data
    public let queries: Queries
    /// Whether it is a Mac that shares a printer (``GrayShareServer``). The others speak PAP (``PAPServer``).
    public let isSharedByMac: Bool
    /// `nil` for PostScript, which other programs turn into pages.
    public let decode: Decoder?

    init(
        name: String,
        otherNBPTypes: [String] = [],
        socket: UInt8,
        fileExtension: String,
        idleStatus: String = "status: idle",
        busyStatus: String = "status: busy",
        idleStatusBytes: Data? = nil,
        busyStatusBytes: Data? = nil,
        queries: Queries = .none,
        isSharedByMac: Bool = false,
        decode: Decoder? = nil
    ) {
        self.name = name
        self.otherNBPTypes = otherNBPTypes
        self.socket = socket
        self.fileExtension = fileExtension
        self.idleStatus = idleStatus
        self.busyStatus = busyStatus
        self.idleStatusBytes = idleStatusBytes ?? Data(idleStatus.utf8)
        self.busyStatusBytes = busyStatusBytes ?? Data(busyStatus.utf8)
        self.queries = queries
        self.isSharedByMac = isSharedByMac
        self.decode = decode
    }

    /// For a printer that AfterTalk can't read jobs of. It only takes them.
    static let unknown = VirtualPrinter(name: "AfterTalk Printer", socket: PAPConstants.defaultSLSSocket, fileExtension: "raw")
}
