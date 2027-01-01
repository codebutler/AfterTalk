// StyleWriterPrinterDriver.swift
// PAPProtocol
//
// Prints to a StyleWriter or LaserWriter 300 that a Mac shares.
//
// References:
// - `Printer Share` 1.1.3 `CODE 12` and `13`: the requests, over ADSP
//   (`docs/reverse-engineering/05-printers.md` §4).
// - Inside AppleTalk, Second Edition (1990), Chapter 12: ADSP.
// - The order of requests was recorded from Apple's `StyleWriter II` 1.2 on System 7.5.5.

public import Foundation
public import AppleTalkCore
import Utilities

/// Prints to StyleWriters and LaserWriters 300 that a Mac shares with Apple's Printer Share.
///
/// These printers have no network port. The Mac takes a ``StyleWriterPrintFile`` over ADSP and prints it with its
/// own driver, so this one never makes the printer's own data. A PAP `OpenConn` gets no answer from them.
public struct StyleWriterPrinterDriver: PrinterDriver {
    public init() {}

    public func supports(nbpType: String) -> Bool {
        ClassicPrinterType.from(nbpType: nbpType).flatMap { StyleWriterPrintFile.Model($0) } != nil
    }

    /// Makes both forks of a print file, as ``StyleWriterPrintFile/job(title:)`` puts them together.
    ///
    /// Takes text, images, and jobs that AfterTalk received for a StyleWriter.
    /// Without `color`, and for a LaserWriter 300 always, images become black dots.
    public func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data {
        guard let model = StyleWriterPrintFile.Model(printer) else { throw PrintBackendError.printerNotSupported(printer) }
        #if os(WASI)
        return try Self.job(from: file, for: model, color: color)
        #else
        return try await PrintToolRunner.runBlocking { try Self.job(from: file, for: model, color: color) }
        #endif
    }

    private static func job(from file: URL, for model: StyleWriterPrintFile.Model, color: Bool) throws -> Data {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            throw PrintBackendError.inputReadFailed(error.localizedDescription)
        }
        if StyleWriterPrintFile.pageCount(ofDataFork: data) != nil { return data }

        let fileExtension = file.pathExtension.lowercased()
        try PrintOutputBackend.rejectPageDescription(data, fileExtension: fileExtension)
        var pages = StyleWriterPrintFile(for: model)
        #if os(WASI)
        let image = (try? MacPNGDecoder.decode(data)).map { RasterPage(onPaper: $0, dpi: 72) }
        #else
        // One pixel per point, or as many as the page has for a larger image.
        let image = PrintOutputBackend.loadRasterImage(
            from: data, maxWidth: StyleWriterPrintFile.pageWidth * model.imageDPI(color: color) / 72
        )
        #endif
        if let image {
            try pages.appendImage(image, isSheet: false, color: color)
            return pages.job(title: file.lastPathComponent)
        }
        try PrintOutputBackend.requirePlainText(data, fileExtension: fileExtension)
        // A text file from a Mac is in MacRoman, which has a character for every byte.
        try pages.appendText(String(data: data, encoding: .utf8) ?? MacRomanCodec.decode(data) ?? "")
        return pages.job(title: file.lastPathComponent)
    }

    /// Opens a session and closes it. A Mac that shares its printer answers, but says nothing about the printer.
    public func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus {
        try await withSession(at: printer, over: link) { _, session in
            PrinterStatus(text: session.passwordRequired ? "Shared by a Mac, needs a password" : "Shared by a Mac")
        }
    }

    /// Sends the file as Apple's driver does: open, look at the Mac's driver, create the spool file, data fork, resource fork, commit, close.
    ///
    /// The Mac prints it after this returns, and shows its user any problem with the printer.
    public func send(
        _ job: Data,
        to printer: AppleTalkAddress,
        over link: PrinterLink,
        status: (@Sendable (String) -> Void)?,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {
        guard let forks = StyleWriterPrintFile.forks(of: job) else { throw GrayShareClientError.notAPrintFile }
        try await withSession(at: printer, over: link) { client, session in
            guard !session.passwordRequired else { throw GrayShareClientError.passwordRequired }
            let forks = try await Self.driver(of: client, jobToken: session.jobToken)
                .map { StyleWriterPrintFile.forks(forks, for: $0) } ?? forks
            let spool = try await client.createSpoolFile(jobToken: session.jobToken)
            do {
                try await client.writeFork(.data, spoolToken: spool, data: forks.data) { progress?($0, job.count) }
                try await client.writeFork(.resource, spoolToken: spool, data: forks.resources) {
                    progress?(forks.data.count + $0, job.count)
                }
            } catch let error as GrayShareClientError {
                // The Mac still listens. Tell it to forget the file.
                try? await client.commitJob(jobToken: spool, cancel: true)
                throw error
            }
            try await client.commitJob(jobToken: spool)
        }
    }

    /// Asks the Mac which of Apple's drivers prints the file. `nil` if it doesn't say, as AfterTalk's own server.
    private static func driver(of client: GrayShareClient, jobToken: UInt32) async throws -> StyleWriterPrintFile.Driver? {
        do {
            return StyleWriterPrintFile.Driver(
                name: try await client.driverResource(jobToken: jobToken, type: "PREC", id: 124),
                nbpType: try await client.driverResource(jobToken: jobToken, type: "STR ", id: -4096),
                record: try await client.driverResource(jobToken: jobToken, type: "PREC", id: 0)
            )
        } catch GrayShareClientError.serverError {
            return nil
        }
    }

    private func withSession<Result: Sendable>(
        at printer: AppleTalkAddress,
        over link: PrinterLink,
        _ body: (GrayShareClient, GrayShareOpenReply) async throws -> Result
    ) async throws -> Result {
        let connection = try await ADSPConnection.connect(
            to: printer, over: link.io, localSocket: link.localAddress.socket
        )
        let client = GrayShareClient(connection: connection)
        do {
            let session = try await client.open()
            let result = try await body(client, session)
            // The work is done. A Mac that is slow to say goodbye doesn't change that, and isn't waited for.
            let deadline = Task {
                try await Task.sleep(for: .seconds(5))
                await client.close()
            }
            try? await client.closeSession(jobToken: session.jobToken)
            deadline.cancel()
            await client.close()
            return result
        } catch {
            await client.close()
            throw error
        }
    }
}
