import Testing
@testable import Utilities

@Suite("Names of files copied to a Mac")
struct MacFileNameTests {
    @Test("Names that fit stay as they are, with colons replaced")
    func shortNames() {
        #expect(MacFileName.names(for: ["Read Me", "a:b", "Résumé"]) == ["Read Me", "a/b", "Résumé"])
        let longest = String(repeating: "é", count: 31)
        #expect(MacFileName.name(for: longest) == longest)
    }

    @Test("Long names keep the start and the extension, and are the same every time")
    func longNames() {
        let name = "Quarterly report for the board of directors 2024.txt"
        let short = MacFileName.name(for: name)
        #expect(short.count == 31)
        #expect(short.hasPrefix("Quarterly report for t"))
        #expect(short.hasSuffix(".txt"))
        #expect(MacFileName.name(for: name) == short)
        // The end of a sentence is no extension.
        #expect(!MacFileName.name(for: "Notes from May 3. Second meeting of the year").contains("Second meeting of the year"))
    }

    @Test("Files of one folder get different names")
    func collisions() {
        let stem = String(repeating: "x", count: 40)
        let names = MacFileName.names(for: ["A", "a", "a", "\(stem)1", "\(stem)2"])
        #expect(names[0] == "A")
        #expect(Set(names.map { $0.lowercased() }).count == 5)
        #expect(names.allSatisfy { $0.count <= 31 })
        // A long name can't take the one of a file that comes later and fits.
        let taken = MacFileName.name(for: "\(stem)1")
        #expect(MacFileName.names(for: ["\(stem)1", taken])[1] == taken)
    }
}
