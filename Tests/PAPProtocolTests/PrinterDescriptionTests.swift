// PrinterDescriptionTests.swift
// PAPProtocolTests

import AppleTalkCore
import Foundation
import Testing
@testable import PAPProtocol

@Suite("Each printer is described in one place")
struct PrinterDescriptionTests {
    @Test("No two printers have a name in common")
    func uniqueNames() {
        let names = ClassicPrinterType.allCases.flatMap { [$0.rawValue] + $0.otherTokens }
        let types = ClassicPrinterType.allKnownNBPTypes.map { $0.lowercased() }
        #expect(Set(names).count == names.count)
        #expect(Set(types).count == types.count)
        #expect(names.allSatisfy { ClassicPrinterType.from(cliToken: $0) != nil }, "a name that can't be typed")
    }

    @Test("Every printer has a driver, and counts as a printer in the list of services", arguments: ClassicPrinterType.allCases)
    func listed(_ printer: ClassicPrinterType) {
        for type in printer.allNBPTypes {
            #expect(PrinterDrivers.driver(forNBPType: type)?.printers.contains(printer) == true)
            let entity = NBPZoneEntity(object: "P", type: type, zone: "*", network: 1, node: 2, socket: 3)
            #expect(entity.category == .printer)
        }
    }

    @Test("The Chooser names the printer, or the model if the family has several")
    func chooserNames() {
        func name(_ type: String) -> String? { ClassicPrinterType.from(nbpType: type)?.chooserName(forNBPType: type) }
        #expect(name("LQ") == "ImageWriter LQ")
        #expect(name("DeskWriter") == "HP DeskWriter")
        #expect(name("StyleWriter1200") == "StyleWriter1200")
    }

    /// To add a printer, one should only have to write its description and list it in `PrinterDrivers.all`. So other code
    /// must not name one: it asks the description, such as `printer.kind`, or `ClassicPrinterType.from(nbpType:)`.
    ///
    /// Printers that AfterTalk pretends to be are left out, because each has settings of its own.
    @Test("Other code doesn't name a printer", arguments: ClassicPrinterType.allCases.filter { $0.virtual == nil })
    func namedOnce(_ printer: ClassicPrinterType) throws {
        // A short name without a digit, "epson", is also the name of a company.
        let shortNames = [printer.rawValue].filter { $0.contains(where: \.isNumber) }
        let names = Set((printer.allNBPTypes + printer.recognizedNBPTypes + shortNames).map { "\"\($0.lowercased())\"" })
        let files = Self.sources.filter { file in names.contains { file.code.contains($0) } }.map(\.name)
        #expect(files.count == 1, "\(printer.displayName) is named in \(files.joined(separator: ", "))")
    }

    private static let sources: [(name: String, code: String)] = {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.filter { $0.pathExtension == "swift" }.compactMap { file in
            (try? String(contentsOf: file, encoding: .utf8)).map { (file.lastPathComponent, $0.lowercased()) }
        }
    }()
}
