import Foundation
import Testing
@testable import Utilities

@Suite("Path separators in names")
struct PathSeparatorsTests {
    /// "/" with an accent on it: one `Character`, but still a separator for a file system.
    private let name = "../\u{301}x"

    @Test("A separator is found, replaced and split at when an accent follows it")
    func accentAfterSeparator() {
        #expect(name.containsASCII(anyOf: ":/"))
        #expect(!name.containsASCII(anyOf: ":\\\0"))
        #expect(Array(name.replacingScalars { $0 == "/" ? "_" : $0 }.utf8) == Array(".._\u{301}x".utf8))
        #expect("a\0b".replacingScalars { $0 == "\0" ? nil : $0 } == "ab")
        #expect(name.splitScalars(separator: "/") == ["..", "\u{301}x"])
        #expect("/a//b/".splitScalars(separator: "/") == ["a", "b"])
        #expect("/a//b/".splitScalars(separator: "/", omittingEmptySubsequences: false) == ["", "a", "", "b", ""])
    }

    @Test("Paths are converted between Mac and Unix at the same separators")
    func convertedPaths() {
        #expect(!MacRomanCodec.convertPathToUnixFormat("Disk:a/\u{301}b").utf8.dropFirst("/Disk/".utf8.count).contains(UInt8(ascii: "/")))
        #expect(!MacRomanCodec.convertPathToMacFormat("a:\u{301}b").utf8.contains(UInt8(ascii: ":")))
    }

    #if os(macOS)
    @Test("A downloaded file has the mark that makes macOS check it")
    func quarantine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("x".utf8).write(to: url)
        #expect(!url.isMarkedAsDownloaded)
        url.markAsDownloaded()
        #expect(URL(fileURLWithPath: url.path).isMarkedAsDownloaded)
        let properties = try #require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
        #expect(properties["LSQuarantineAgentName"] as? String == "AfterTalk")
    }
    #endif
}
