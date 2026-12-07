// WebDAVTests.swift
// Tests
//
// Unit tests for WebDAV server components

import Testing
import Foundation
@testable import Utilities
@testable import WebDAVServer

// MARK: - WebDAVPath Tests

@Suite(.serialized) struct WebDAVPathTests {

    // MARK: - Basic Path Parsing

    @Test func rootPath() {
        let path = WebDAVPath("/")

        #expect(path.raw == "/")
        #expect(path.isRoot)
        #expect(path.components.count == 0)
        #expect(path.fileName == "")
        #expect(!path.isAppleDouble)
    }

    @Test func emptyPath() {
        let path = WebDAVPath("")

        #expect(path.isRoot)
        #expect(path.components.count == 0)
    }

    @Test func singleComponent() {
        let path = WebDAVPath("/Documents")

        #expect(!path.isRoot)
        #expect(path.components == ["Documents"])
        #expect(path.fileName == "Documents")
        #expect(path.parentComponents == [])
    }

    @Test func multipleComponents() {
        let path = WebDAVPath("/Documents/Work/report.txt")

        #expect(path.components == ["Documents", "Work", "report.txt"])
        #expect(path.fileName == "report.txt")
        #expect(path.parentComponents == ["Documents", "Work"])
    }

    @Test func trailingSlash() {
        let path = WebDAVPath("/Documents/")

        #expect(path.components == ["Documents"])
        #expect(path.fileName == "Documents")
    }

    @Test func noLeadingSlash() {
        let path = WebDAVPath("Documents/file.txt")

        #expect(path.components == ["Documents", "file.txt"])
        #expect(path.fileName == "file.txt")
    }

    @Test func multipleSlashes() {
        // Multiple slashes should be handled
        let path = WebDAVPath("//Documents//Work//")

        #expect(path.components == ["Documents", "Work"])
    }

    // MARK: - AppleDouble Detection

    @Test func appleDoubleFile() {
        let path = WebDAVPath("/Documents/._myfile.txt")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "myfile.txt")
        #expect(path.fileName == "myfile.txt")
    }

    @Test func appleDoubleInSubfolder() {
        let path = WebDAVPath("/Documents/Work/._report.pdf")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "report.pdf")
        #expect(path.parentComponents == ["Documents", "Work"])
    }

    @Test func notAppleDouble() {
        let path = WebDAVPath("/Documents/myfile.txt")

        #expect(!path.isAppleDouble)
        #expect(path.appleDoubleTarget == nil)
        #expect(path.fileName == "myfile.txt")
    }

    @Test func appleDoubleJustDotUnderscore() {
        // "._" alone is too short to be a valid AppleDouble
        let path = WebDAVPath("/._")

        #expect(!path.isAppleDouble)
        #expect(path.fileName == "._")
    }

    @Test func appleDoubleMinimum() {
        // "._a" is the minimum valid AppleDouble name
        let path = WebDAVPath("/._a")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "a")
    }

    @Test func fileStartingWithDot() {
        // Regular dotfile (not AppleDouble)
        let path = WebDAVPath("/.gitignore")

        #expect(!path.isAppleDouble)
        #expect(path.fileName == ".gitignore")
    }

    @Test func appleDoubleOfDotfile() {
        // AppleDouble of a dotfile
        let path = WebDAVPath("/._gitignore")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "gitignore")
    }

    // MARK: - AFP Path Generation

    @Test func afpPathSimple() {
        let path = WebDAVPath("/Documents/file.txt")

        #expect(path.afpPath == "Documents/file.txt")
    }

    @Test func afpPathRoot() {
        let path = WebDAVPath("/")

        #expect(path.afpPath == "")
    }

    @Test func realFileComponentsRegular() {
        let path = WebDAVPath("/Documents/file.txt")

        #expect(path.realFileComponents == ["Documents", "file.txt"])
        #expect(path.realFileAFPPath == "Documents/file.txt")
    }

    @Test func realFileComponentsAppleDouble() {
        let path = WebDAVPath("/Documents/._file.txt")

        #expect(path.realFileComponents == ["Documents", "file.txt"])
        #expect(path.realFileAFPPath == "Documents/file.txt")
    }

    @Test func realFileComponentsAppleDoubleAtRoot() {
        let path = WebDAVPath("/._file.txt")

        #expect(path.realFileComponents == ["file.txt"])
        #expect(path.realFileAFPPath == "file.txt")
    }

    // MARK: - Special Characters in Paths

    @Test func pathWithSpaces() {
        let path = WebDAVPath("/My Documents/My File.txt")

        #expect(path.components == ["My Documents", "My File.txt"])
        #expect(path.fileName == "My File.txt")
    }

    @Test func appleDoubleWithSpaces() {
        let path = WebDAVPath("/My Documents/._My File.txt")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "My File.txt")
    }

    @Test func pathWithUnicode() {
        let path = WebDAVPath("/Documents/日本語.txt")

        #expect(path.fileName == "日本語.txt")
        #expect(!path.isAppleDouble)
    }

    @Test func appleDoubleWithUnicode() {
        let path = WebDAVPath("/._日本語.txt")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "日本語.txt")
    }

    // MARK: - Edge Cases

    @Test func deepPath() {
        let path = WebDAVPath("/a/b/c/d/e/f/g/file.txt")

        #expect(path.components.count == 8)
        #expect(path.parentComponents.count == 7)
        #expect(path.fileName == "file.txt")
    }

    @Test func pathWithExtension() {
        let path = WebDAVPath("/file.tar.gz")

        #expect(path.fileName == "file.tar.gz")
        #expect(!path.isAppleDouble)
    }

    @Test func appleDoubleWithMultipleExtensions() {
        let path = WebDAVPath("/._file.tar.gz")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "file.tar.gz")
    }

    @Test func dsStore() {
        // .DS_Store is not an AppleDouble
        let path = WebDAVPath("/.DS_Store")

        #expect(!path.isAppleDouble)
        #expect(path.fileName == ".DS_Store")
    }

    @Test func appleDoubleOfDSStore() {
        let path = WebDAVPath("/._DS_Store")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget == "DS_Store")
    }
}

// MARK: - AppleDouble Integration Tests

@Suite(.serialized) struct WebDAVAppleDoubleIntegrationTests {

    @Test func appleDoubleParseAndRebuild() {
        // Test that we can build and parse AppleDouble files
        let finderInfo = Data(repeating: 0xAA, count: 32)
        let resourceFork = Data([0x01, 0x02, 0x03, 0x04])

        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        #expect(parsed != nil)
        #expect(parsed?.finderInfo?.prefix(32) == finderInfo)
        #expect(parsed?.resourceFork == resourceFork)
    }

    @Test func appleDoubleCalculatedSizeMatchesBuild() {
        let finderInfo = Data(count: 32)
        let resourceForkSize: Int64 = 1000

        let calculated = AppleDouble.calculatedSize(
            finderInfoLength: 32,
            resourceForkLength: resourceForkSize
        )

        let built = AppleDouble.build(
            finderInfo: finderInfo,
            resourceFork: Data(repeating: 0, count: Int(resourceForkSize))
        )

        #expect(built.count == calculated)
    }
}

// MARK: - WebDAV Path Edge Cases

@Suite(.serialized) struct WebDAVPathEdgeCaseTests {

    @Test func veryLongPath() {
        let longComponent = String(repeating: "a", count: 255)
        let path = WebDAVPath("/\(longComponent)")

        #expect(path.fileName.count == 255)
    }

    @Test func veryLongAppleDoublePath() {
        let longName = String(repeating: "a", count: 250)
        let path = WebDAVPath("/._\(longName)")

        #expect(path.isAppleDouble)
        #expect(path.appleDoubleTarget?.count == 250)
    }

    @Test func pathWithOnlyDots() {
        // This is a weird but valid filename
        let path = WebDAVPath("/...")

        #expect(path.fileName == "...")
        #expect(!path.isAppleDouble)
    }

    @Test func dotUnderscoreDot() {
        // "._." and "._.." must NOT be treated as AppleDouble sidecars (traversal safety)
        let path = WebDAVPath("/._.")

        #expect(!path.isAppleDouble)
        #expect(path.appleDoubleTarget == nil)

        let parentPath = WebDAVPath("/._..")
        #expect(!parentPath.isAppleDouble)
        #expect(parentPath.appleDoubleTarget == nil)
    }

    @Test func rawPathPreserved() {
        let original = "/path/to/file.txt"
        let path = WebDAVPath(original)

        #expect(path.raw == original)
    }

    @Test func componentsAreIndependent() {
        let path = WebDAVPath("/a/b/c")

        // Modifying components shouldn't be possible (they're let)
        // This test just verifies the structure
        #expect(path.components[0] == "a")
        #expect(path.components[1] == "b")
        #expect(path.components[2] == "c")
    }
}

// MARK: - WebDAV Path Comparison Tests

@Suite(.serialized) struct WebDAVPathComparisonTests {

    @Test func samePathDifferentFormat() {
        let path1 = WebDAVPath("/Documents/file.txt")
        let path2 = WebDAVPath("Documents/file.txt")
        let path3 = WebDAVPath("/Documents/file.txt/")

        // All should resolve to same components
        #expect(path1.components == path2.components)
        #expect(path1.components == path3.components)
    }

    @Test func appleDoubleMapping() {
        let regularPath = WebDAVPath("/Documents/file.txt")
        let appleDoublePath = WebDAVPath("/Documents/._file.txt")

        // The real file path of AppleDouble should match regular file path
        #expect(appleDoublePath.realFileAFPPath == regularPath.afpPath)
    }

    @Test func parentPathConsistency() {
        let filePath = WebDAVPath("/Documents/Work/file.txt")
        let parentPath = WebDAVPath("/Documents/Work")

        #expect(filePath.parentComponents == parentPath.components)
    }

    @Test func realFilePathRegular() {
        let path = WebDAVPath("/Documents/file.txt")
        #expect(path.realFilePath == "/Documents/file.txt")
    }

    @Test func realFilePathAppleDouble() {
        let path = WebDAVPath("/Documents/._file.txt")
        #expect(path.realFilePath == "/Documents/file.txt")
    }

    @Test func realFilePathRoot() {
        let path = WebDAVPath("/")
        #expect(path.realFilePath == "/")
    }

    @Test func realFilePathAppleDoubleAtRoot() {
        let path = WebDAVPath("/._file.txt")
        #expect(path.realFilePath == "/file.txt")
    }
}
