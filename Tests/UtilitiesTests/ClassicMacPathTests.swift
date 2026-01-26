// ClassicMacPathTests.swift
// Tests
//
// Unit tests for ClassicMacPath utilities

import Foundation
import Testing
@testable import Utilities

@Suite(.serialized) struct ClassicMacPathTests {

    // MARK: - isAppleDouble Tests

    @Test func isAppleDoubleTrue() {
        #expect(ClassicMacPath.isAppleDouble("._file.txt"))
        #expect(ClassicMacPath.isAppleDouble("._Document"))
        #expect(ClassicMacPath.isAppleDouble("._abc"))
        #expect(ClassicMacPath.isAppleDouble("folder/._file.txt"))
        #expect(ClassicMacPath.isAppleDouble("/path/to/._document"))
    }

    @Test func isAppleDoubleFalse() {
        #expect(!ClassicMacPath.isAppleDouble("file.txt"))
        #expect(!ClassicMacPath.isAppleDouble("._"))  // Just prefix, no content (2 chars, count > 2 = false)
        #expect(!ClassicMacPath.isAppleDouble(".file"))
        #expect(!ClassicMacPath.isAppleDouble("_file"))
        #expect(!ClassicMacPath.isAppleDouble(""))
        #expect(!ClassicMacPath.isAppleDouble("Document._file"))
    }

    @Test func isAppleDoubleEdgeCases() {
        // "._a" has 3 chars, count > 2 = true, so it IS AppleDouble
        #expect(ClassicMacPath.isAppleDouble("._a"))
        // "._" has 2 chars, count > 2 = false, so NOT AppleDouble
        #expect(!ClassicMacPath.isAppleDouble("._"))
    }

    // MARK: - basePathFromAppleDouble Tests

    @Test func basePathFromAppleDoubleSimple() {
        #expect(ClassicMacPath.basePathFromAppleDouble("._file.txt") == "file.txt")
        #expect(ClassicMacPath.basePathFromAppleDouble("._Document") == "Document")
    }

    @Test func basePathFromAppleDoubleWithPath() {
        #expect(ClassicMacPath.basePathFromAppleDouble("folder/._file.txt") == "folder/file.txt")
        #expect(ClassicMacPath.basePathFromAppleDouble("/Users/test/._document") == "/Users/test/document")
        #expect(ClassicMacPath.basePathFromAppleDouble("a/b/c/._test") == "a/b/c/test")
    }

    @Test func basePathFromAppleDoubleNonAppleDouble() {
        // Should return the original path if not AppleDouble
        #expect(ClassicMacPath.basePathFromAppleDouble("file.txt") == "file.txt")
        #expect(ClassicMacPath.basePathFromAppleDouble("folder/file.txt") == "folder/file.txt")
    }

    // MARK: - appleDoubleFilename Tests

    @Test func appleDoubleFilename() {
        #expect(ClassicMacPath.appleDoubleFilename(for: "file.txt") == "._file.txt")
        #expect(ClassicMacPath.appleDoubleFilename(for: "Document") == "._Document")
        #expect(ClassicMacPath.appleDoubleFilename(for: "") == "._")
        #expect(ClassicMacPath.appleDoubleFilename(for: "test.doc") == "._test.doc")
    }

    // MARK: - extractFilename Tests

    @Test func extractFilenameSimple() {
        #expect(ClassicMacPath.extractFilename(from: "file.txt") == "file.txt")
        #expect(ClassicMacPath.extractFilename(from: "Document") == "Document")
    }

    @Test func extractFilenameFromPath() {
        #expect(ClassicMacPath.extractFilename(from: "/Users/test/file.txt") == "file.txt")
        #expect(ClassicMacPath.extractFilename(from: "folder/subfolder/document") == "document")
        #expect(ClassicMacPath.extractFilename(from: "a/b/c/d") == "d")
    }

    @Test func extractFilenameEmptyPath() {
        #expect(ClassicMacPath.extractFilename(from: "") == "")
    }

    @Test func extractFilenameTrailingSlash() {
        // split() omits empty subsequences, so "folder/" returns ["folder"], last = "folder"
        #expect(ClassicMacPath.extractFilename(from: "folder/") == "folder")
    }

    // MARK: - hasMetadata Tests

    @Test func hasMetadataWithFinderInfo() {
        let finderInfo = Data([0x54, 0x45, 0x58, 0x54, 0x00, 0x00, 0x00, 0x00,
                               0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                               0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                               0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        #expect(ClassicMacPath.hasMetadata(finderInfo: finderInfo, resourceForkLength: 0))
    }

    @Test func hasMetadataWithResourceFork() {
        #expect(ClassicMacPath.hasMetadata(finderInfo: nil, resourceForkLength: 100))
        #expect(ClassicMacPath.hasMetadata(finderInfo: nil, resourceForkLength: 1))
    }

    @Test func hasMetadataWithBoth() {
        let finderInfo = Data([0x54, 0x45, 0x58, 0x54, 0x00, 0x00, 0x00, 0x00,
                               0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                               0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                               0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        #expect(ClassicMacPath.hasMetadata(finderInfo: finderInfo, resourceForkLength: 100))
    }

    @Test func hasMetadataNoMetadata() {
        #expect(!ClassicMacPath.hasMetadata(finderInfo: nil, resourceForkLength: 0))
    }

    @Test func hasMetadataEmptyFinderInfo() {
        let emptyFinderInfo = Data(count: 32)  // All zeros
        #expect(!ClassicMacPath.hasMetadata(finderInfo: emptyFinderInfo, resourceForkLength: 0))
    }

    @Test func hasMetadataNilFinderInfoZeroResourceFork() {
        #expect(!ClassicMacPath.hasMetadata(finderInfo: nil, resourceForkLength: 0))
    }

    // MARK: - sanitizeFilename Tests

    @Test func sanitizeFilenameNoChanges() {
        #expect(ClassicMacPath.sanitizeFilename("Normal File.txt") == "Normal File.txt")
        #expect(ClassicMacPath.sanitizeFilename("Document") == "Document")
        #expect(ClassicMacPath.sanitizeFilename("file_with_underscore") == "file_with_underscore")
    }

    @Test func sanitizeFilenameControlCharacters() {
        #expect(ClassicMacPath.sanitizeFilename("Test\u{0001}File") == "TestFile")
        #expect(ClassicMacPath.sanitizeFilename("File\u{001F}Name") == "FileName")
        #expect(ClassicMacPath.sanitizeFilename("\u{0000}Hidden") == "Hidden")
    }

    @Test func sanitizeFilenameDEL() {
        #expect(ClassicMacPath.sanitizeFilename("Test\u{007F}File") == "TestFile")
    }

    @Test func sanitizeFilenameMultipleControlChars() {
        #expect(ClassicMacPath.sanitizeFilename("\u{0001}\u{0002}File\u{001F}\u{007F}") == "File")
    }

    @Test func sanitizeFilenameEmpty() {
        #expect(ClassicMacPath.sanitizeFilename("") == "")
    }

    @Test func sanitizeFilenameAllControlChars() {
        #expect(ClassicMacPath.sanitizeFilename("\u{0001}\u{0002}\u{001F}") == "")
    }

    // MARK: - ParsedClassicPath Tests

    @Test func parsedClassicPathSimpleFile() {
        let path = ParsedClassicPath("file.txt")

        #expect(path.rawPath == "file.txt")
        #expect(path.components == ["file.txt"])
        #expect(!path.isAppleDouble)
        #expect(path.appleDoubleTarget == nil)
        #expect(path.fileName == "file.txt")
        #expect(path.parentComponents == [])
        #expect(!path.isRoot)
        #expect(path.normalizedPath == "file.txt")
        #expect(path.realFileComponents == ["file.txt"])
        #expect(path.realFilePath == "file.txt")
    }

    @Test func parsedClassicPathWithFolder() {
        let path = ParsedClassicPath("folder/subfolder/file.txt")

        #expect(path.components == ["folder", "subfolder", "file.txt"])
        #expect(!path.isAppleDouble)
        #expect(path.fileName == "file.txt")
        #expect(path.parentComponents == ["folder", "subfolder"])
        #expect(path.normalizedPath == "folder/subfolder/file.txt")
        #expect(path.realFilePath == "folder/subfolder/file.txt")
    }

    @Test func parsedClassicPathAppleDouble() {
        let path = ParsedClassicPath("folder/._file.txt")

        #expect(path.components == ["folder", "._file.txt"])
        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "file.txt")
        #expect(path.fileName == "file.txt")
        #expect(path.parentComponents == ["folder"])
        #expect(path.realFileComponents == ["folder", "file.txt"])
        #expect(path.realFilePath == "folder/file.txt")
    }

    @Test func parsedClassicPathRoot() {
        let path = ParsedClassicPath("")

        #expect(path.components == [])
        #expect(path.isRoot)
        #expect(path.fileName == "")
        #expect(!path.isAppleDouble)
    }

    @Test func parsedClassicPathRootSlash() {
        let path = ParsedClassicPath("/")

        #expect(path.components == [])
        #expect(path.isRoot)
    }

    @Test func parsedClassicPathLeadingSlash() {
        let path = ParsedClassicPath("/Users/test/file.txt")

        #expect(path.components == ["Users", "test", "file.txt"])
        #expect(path.fileName == "file.txt")
    }

    @Test func parsedClassicPathTrailingSlash() {
        let path = ParsedClassicPath("folder/")

        #expect(path.components == ["folder"])
        #expect(path.fileName == "folder")
    }

    @Test func parsedClassicPathAppleDoubleRoot() {
        let path = ParsedClassicPath("._rootfile")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "rootfile")
        #expect(path.fileName == "rootfile")
        #expect(path.realFileComponents == ["rootfile"])
        #expect(path.realFilePath == "rootfile")
    }

    @Test func parsedClassicPathShortAppleDouble() {
        // "._ab" has only 4 characters (2 prefix + 2 name), which should be AppleDouble
        let path = ParsedClassicPath("._ab")
        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "ab")
    }

    @Test func parsedClassicPathMinimalAppleDouble() {
        // "._a" has only 3 characters, which is at the boundary
        let path = ParsedClassicPath("._a")
        // Based on the implementation, count > 2, so "._a" (count=3) should be false
        // because the filename "._a" has 3 chars but after dropping prefix there's only 1 char
        // Actually looking at code: lastComponent.hasPrefix("._") && lastComponent.count > 2
        // "._a".count = 3, so 3 > 2 is true, but we also need > 2 chars after prefix
        // Wait, the condition is lastComponent.count > 2, so "._a".count = 3 > 2 = true
        // But the isAppleDouble function checks filename.count > 2, which would make "._a" true
        // Let me check both implementations...

        // From ClassicMacPath.isAppleDouble:
        // return filename.hasPrefix("._") && filename.count > 2
        // "._a".count = 3, 3 > 2 = true, so it IS AppleDouble

        // Actually, let me look at the implementation again:
        // public static func isAppleDouble(_ path: String) -> Bool {
        //     let filename = extractFilename(from: path)
        //     return filename.hasPrefix("._") && filename.count > 2
        // }
        // "._a" -> hasPrefix("._") = true, count = 3, 3 > 2 = true
        // So "._a" should be AppleDouble = true

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "a")
    }

    @Test func parsedClassicPathNotAppleDouble() {
        // "._" alone or with less than 3 chars total
        let path1 = ParsedClassicPath("._")
        #expect(!path1.isAppleDouble)

        // Non-AppleDouble file starting with underscore
        let path2 = ParsedClassicPath("_file.txt")
        #expect(!path2.isAppleDouble)

        // Non-AppleDouble file starting with dot
        let path3 = ParsedClassicPath(".file.txt")
        #expect(!path3.isAppleDouble)
    }

    @Test func parsedClassicPathMultipleSlashes() {
        // Multiple consecutive slashes should be handled
        let path = ParsedClassicPath("folder//file.txt")
        // This depends on implementation - split with omittingEmptySubsequences: false
        // The implementation uses: normalized.split(separator: "/").map(String.init)
        // which omits empty subsequences by default
        #expect(path.components == ["folder", "file.txt"])
    }

    // MARK: - Additional Coverage Tests

    @Test func basePathFromAppleDoubleEmptyPrefix() {
        // Test path that starts with "._" but after split doesn't have the prefix
        #expect(ClassicMacPath.basePathFromAppleDouble("normal_file.txt") == "normal_file.txt")
    }

    @Test func hasMetadataWithEmptyFinderInfoData() {
        // Test with empty Data (not nil)
        let emptyData = Data()
        #expect(!ClassicMacPath.hasMetadata(finderInfo: emptyData, resourceForkLength: 0))
    }

    @Test func hasMetadataWithResourceForkOnly() {
        // Test with nil finderInfo but positive resource fork length
        #expect(ClassicMacPath.hasMetadata(finderInfo: nil, resourceForkLength: 100))
    }

    @Test func sanitizeFilenamePreservesValidChars() {
        // Test that valid characters are preserved
        let name = "Test File (1).txt"
        #expect(ClassicMacPath.sanitizeFilename(name) == name)
    }

    @Test func sanitizeFilenameWithNullByte() {
        // Null byte (0x00) is a control character and should be removed
        #expect(ClassicMacPath.sanitizeFilename("Test\u{0000}File") == "TestFile")
    }

    @Test func parsedClassicPathNormalizedPathWithLeadingSlash() {
        // Test that normalizedPath doesn't include leading slash
        let path = ParsedClassicPath("/Users/test")
        #expect(path.normalizedPath == "Users/test")
    }

    @Test func parsedClassicPathRealFilePathNonAppleDouble() {
        // Test realFilePath for non-AppleDouble file
        let path = ParsedClassicPath("folder/regular_file.txt")
        #expect(path.realFilePath == "folder/regular_file.txt")
        #expect(path.realFileComponents == ["folder", "regular_file.txt"])
    }

    @Test func parsedClassicPathDeepNesting() {
        // Test deeply nested path
        let path = ParsedClassicPath("a/b/c/d/e/f/._file")
        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "file")
        #expect(path.parentComponents == ["a", "b", "c", "d", "e", "f"])
        #expect(path.realFileComponents == ["a", "b", "c", "d", "e", "f", "file"])
    }
}
