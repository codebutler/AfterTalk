// RasterPrinterFormat.swift
// PAPProtocol
//
// The pages of printers that take dots in their own commands: how many fit on the paper, and who encodes them.

public import Foundation

/// How a dot matrix or inkjet printer takes text and pages.
public struct RasterPrinterFormat: Sendable {
    /// The largest picture that one Letter or A4 page holds, in dots.
    public let width: Int, height: Int
    /// Dots per inch.
    public let dpi: Int
    /// Rows that are printed at once, for a printer that takes paper of any length. `nil` for one that has to be told
    /// a ``PCLPaper``.
    let bandHeight: Int?
    /// The rows at the top and bottom of a sheet that the printer can't reach, together, for a job with or without
    /// color.
    let sheetEdges: @Sendable (_ color: Bool) -> Int
    /// Encodes plain text.
    public let text: @Sendable (_ text: String) -> Data
    /// Encodes one page of dots (``RasterPage/dithered(color:)``). Without a paper, the one in the printer is used.
    public let page: @Sendable (_ page: RasterPage, _ color: Bool, _ paper: PCLPaper?) -> Data

    init(
        width: Int, height: Int, dpi: Int, bandHeight: Int? = nil,
        sheetEdges: @escaping @Sendable (Bool) -> Int,
        text: @escaping @Sendable (String) -> Data,
        page: @escaping @Sendable (RasterPage, Bool, PCLPaper?) -> Data
    ) {
        self.width = width
        self.height = height
        self.dpi = dpi
        self.bandHeight = bandHeight
        self.sheetEdges = sheetEdges
        self.text = text
        self.page = page
    }

    /// The rows that fit on the sheet of a scanned or rendered page. Rows beyond them would move on to the next sheet.
    ///
    /// A page shorter than Letter paper, such as a label, goes on a Letter sheet and keeps its size.
    public func rows(onSheetOf page: RasterPage, color: Bool) -> Int {
        guard let bandHeight else {
            return Int(PCLPaper(holding: page).height * Double(dpi)) - sheetEdges(color)
        }
        let sheet = max(11 * dpi, page.height * dpi / page.dpiY)
        // Whole bands, so that the last one doesn't reach past the edge either.
        return (sheet - sheetEdges(color)) / bandHeight * bandHeight
    }
}

extension PCLPaper {
    /// The paper for a page. A landscape page is on its side: its long edge names the paper.
    public init(holding page: RasterPage) {
        self.init(holding: max(Double(page.height) / Double(page.dpiY), Double(page.width) / Double(page.dpiX)))
    }
}
