import Foundation
import Testing
@testable import PAPProtocol

@Suite("Printer commands around a print job")
struct PrinterJobLanguageTests {
    private static let exit = "\u{1B}%-12345X"

    @Test("The document is found behind PJL commands and Ctrl-D", arguments: [
        ("\(exit)@PJL JOB NAME=\"a\"\r\n@PJL ENTER LANGUAGE=POSTSCRIPT\r\n%!PS-Adobe-3.0\nshowpage\n\u{04}\(exit)", "%!PS-Adobe-3.0\nshowpage\n"),
        ("\(exit)@PJL ENTER LANGUAGE=PDF\n%PDF-1.4\n%%EOF\n\(exit)@PJL EOJ\n\(exit)", "%PDF-1.4\n%%EOF\n"),
        ("\(exit)%!PS\n", "%!PS\n"),
        ("\u{04}%!PS\nshowpage\n\u{04}", "%!PS\nshowpage\n"),
    ])
    func testCommands(job: String, document: String) {
        #expect(PrinterJobLanguage.document(in: Data(job.utf8)) == Data(document.utf8))
    }

    @Test("A job without commands stays as it is", arguments: [
        "", "%!PS\nshowpage\n\u{04}", "%PDF-1.4\n", "@PJL is how this letter starts\nDear all\n", "\r\nA text with %!PS in it",
    ])
    func testPlain(job: String) {
        #expect(PrinterJobLanguage.document(in: Data(job.utf8)) == Data(job.utf8))
    }

    @Test("A command line that never ends is not skipped")
    func testEndlessLine() {
        let job = Data((Self.exit + "@PJL " + String(repeating: "x", count: 10_000)).utf8)
        #expect(PrinterJobLanguage.document(in: job).starts(with: Data("@PJL".utf8)))
    }
}
