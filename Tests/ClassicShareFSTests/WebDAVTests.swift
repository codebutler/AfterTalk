// WebDAVTests.swift
// Tests
//
// Unit tests for WebDAV server components

import XCTest
@testable import Utilities
@testable import WebDAVServer

// MARK: - WebDAVPath Tests

final class WebDAVPathTests: XCTestCase {

    // MARK: - Basic Path Parsing

    func testRootPath() {
        let path = WebDAVPath("/")

        XCTAssertEqual(path.raw, "/")
        XCTAssertTrue(path.isRoot)
        XCTAssertEqual(path.components.count, 0)
        XCTAssertEqual(path.fileName, "")
        XCTAssertFalse(path.isAppleDouble)
    }

    func testEmptyPath() {
        let path = WebDAVPath("")

        XCTAssertTrue(path.isRoot)
        XCTAssertEqual(path.components.count, 0)
    }

    func testSingleComponent() {
        let path = WebDAVPath("/Documents")

        XCTAssertFalse(path.isRoot)
        XCTAssertEqual(path.components, ["Documents"])
        XCTAssertEqual(path.fileName, "Documents")
        XCTAssertEqual(path.parentComponents, [])
    }

    func testMultipleComponents() {
        let path = WebDAVPath("/Documents/Work/report.txt")

        XCTAssertEqual(path.components, ["Documents", "Work", "report.txt"])
        XCTAssertEqual(path.fileName, "report.txt")
        XCTAssertEqual(path.parentComponents, ["Documents", "Work"])
    }

    func testTrailingSlash() {
        let path = WebDAVPath("/Documents/")

        XCTAssertEqual(path.components, ["Documents"])
        XCTAssertEqual(path.fileName, "Documents")
    }

    func testNoLeadingSlash() {
        let path = WebDAVPath("Documents/file.txt")

        XCTAssertEqual(path.components, ["Documents", "file.txt"])
        XCTAssertEqual(path.fileName, "file.txt")
    }

    func testMultipleSlashes() {
        // Multiple slashes should be handled
        let path = WebDAVPath("//Documents//Work//")

        XCTAssertEqual(path.components, ["Documents", "Work"])
    }

    // MARK: - AppleDouble Detection

    func testAppleDoubleFile() {
        let path = WebDAVPath("/Documents/._myfile.txt")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "myfile.txt")
        XCTAssertEqual(path.fileName, "myfile.txt")
    }

    func testAppleDoubleInSubfolder() {
        let path = WebDAVPath("/Documents/Work/._report.pdf")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "report.pdf")
        XCTAssertEqual(path.parentComponents, ["Documents", "Work"])
    }

    func testNotAppleDouble() {
        let path = WebDAVPath("/Documents/myfile.txt")

        XCTAssertFalse(path.isAppleDouble)
        XCTAssertNil(path.appleDoubleTarget)
        XCTAssertEqual(path.fileName, "myfile.txt")
    }

    func testAppleDoubleJustDotUnderscore() {
        // "._" alone is too short to be a valid AppleDouble
        let path = WebDAVPath("/._")

        XCTAssertFalse(path.isAppleDouble)
        XCTAssertEqual(path.fileName, "._")
    }

    func testAppleDoubleMinimum() {
        // "._a" is the minimum valid AppleDouble name
        let path = WebDAVPath("/._a")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "a")
    }

    func testFileStartingWithDot() {
        // Regular dotfile (not AppleDouble)
        let path = WebDAVPath("/.gitignore")

        XCTAssertFalse(path.isAppleDouble)
        XCTAssertEqual(path.fileName, ".gitignore")
    }

    func testAppleDoubleOfDotfile() {
        // AppleDouble of a dotfile
        let path = WebDAVPath("/._gitignore")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "gitignore")
    }

    // MARK: - AFP Path Generation

    func testAFPPathSimple() {
        let path = WebDAVPath("/Documents/file.txt")

        XCTAssertEqual(path.afpPath, "Documents/file.txt")
    }

    func testAFPPathRoot() {
        let path = WebDAVPath("/")

        XCTAssertEqual(path.afpPath, "")
    }

    func testRealFileComponentsRegular() {
        let path = WebDAVPath("/Documents/file.txt")

        XCTAssertEqual(path.realFileComponents, ["Documents", "file.txt"])
        XCTAssertEqual(path.realFileAFPPath, "Documents/file.txt")
    }

    func testRealFileComponentsAppleDouble() {
        let path = WebDAVPath("/Documents/._file.txt")

        XCTAssertEqual(path.realFileComponents, ["Documents", "file.txt"])
        XCTAssertEqual(path.realFileAFPPath, "Documents/file.txt")
    }

    func testRealFileComponentsAppleDoubleAtRoot() {
        let path = WebDAVPath("/._file.txt")

        XCTAssertEqual(path.realFileComponents, ["file.txt"])
        XCTAssertEqual(path.realFileAFPPath, "file.txt")
    }

    // MARK: - Special Characters in Paths

    func testPathWithSpaces() {
        let path = WebDAVPath("/My Documents/My File.txt")

        XCTAssertEqual(path.components, ["My Documents", "My File.txt"])
        XCTAssertEqual(path.fileName, "My File.txt")
    }

    func testAppleDoubleWithSpaces() {
        let path = WebDAVPath("/My Documents/._My File.txt")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "My File.txt")
    }

    func testPathWithUnicode() {
        let path = WebDAVPath("/Documents/日本語.txt")

        XCTAssertEqual(path.fileName, "日本語.txt")
        XCTAssertFalse(path.isAppleDouble)
    }

    func testAppleDoubleWithUnicode() {
        let path = WebDAVPath("/._日本語.txt")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "日本語.txt")
    }

    // MARK: - Edge Cases

    func testDeepPath() {
        let path = WebDAVPath("/a/b/c/d/e/f/g/file.txt")

        XCTAssertEqual(path.components.count, 8)
        XCTAssertEqual(path.parentComponents.count, 7)
        XCTAssertEqual(path.fileName, "file.txt")
    }

    func testPathWithExtension() {
        let path = WebDAVPath("/file.tar.gz")

        XCTAssertEqual(path.fileName, "file.tar.gz")
        XCTAssertFalse(path.isAppleDouble)
    }

    func testAppleDoubleWithMultipleExtensions() {
        let path = WebDAVPath("/._file.tar.gz")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "file.tar.gz")
    }

    func testDSStore() {
        // .DS_Store is not an AppleDouble
        let path = WebDAVPath("/.DS_Store")

        XCTAssertFalse(path.isAppleDouble)
        XCTAssertEqual(path.fileName, ".DS_Store")
    }

    func testAppleDoubleOfDSStore() {
        let path = WebDAVPath("/._DS_Store")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, "DS_Store")
    }
}

// MARK: - AppleDouble Integration Tests

final class WebDAVAppleDoubleIntegrationTests: XCTestCase {

    func testAppleDoubleParseAndRebuild() {
        // Test that we can build and parse AppleDouble files
        let finderInfo = Data(repeating: 0xAA, count: 32)
        let resourceFork = Data([0x01, 0x02, 0x03, 0x04])

        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.finderInfo?.prefix(32), finderInfo)
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    func testAppleDoubleCalculatedSizeMatchesBuild() {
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

        XCTAssertEqual(built.count, calculated)
    }
}

// MARK: - WebDAV Path Edge Cases

final class WebDAVPathEdgeCaseTests: XCTestCase {

    func testVeryLongPath() {
        let longComponent = String(repeating: "a", count: 255)
        let path = WebDAVPath("/\(longComponent)")

        XCTAssertEqual(path.fileName.count, 255)
    }

    func testVeryLongAppleDoublePath() {
        let longName = String(repeating: "a", count: 250)
        let path = WebDAVPath("/._\(longName)")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget?.count, 250)
    }

    func testPathWithOnlyDots() {
        // This is a weird but valid filename
        let path = WebDAVPath("/...")

        XCTAssertEqual(path.fileName, "...")
        XCTAssertFalse(path.isAppleDouble)
    }

    func testDotUnderscoreDot() {
        // "._." is technically valid AppleDouble for file "."
        let path = WebDAVPath("/._.")

        XCTAssertTrue(path.isAppleDouble)
        XCTAssertEqual(path.appleDoubleTarget, ".")
    }

    func testRawPathPreserved() {
        let original = "/path/to/file.txt"
        let path = WebDAVPath(original)

        XCTAssertEqual(path.raw, original)
    }

    func testComponentsAreIndependent() {
        let path = WebDAVPath("/a/b/c")

        // Modifying components shouldn't be possible (they're let)
        // This test just verifies the structure
        XCTAssertEqual(path.components[0], "a")
        XCTAssertEqual(path.components[1], "b")
        XCTAssertEqual(path.components[2], "c")
    }
}

// MARK: - WebDAV Path Comparison Tests

final class WebDAVPathComparisonTests: XCTestCase {

    func testSamePathDifferentFormat() {
        let path1 = WebDAVPath("/Documents/file.txt")
        let path2 = WebDAVPath("Documents/file.txt")
        let path3 = WebDAVPath("/Documents/file.txt/")

        // All should resolve to same components
        XCTAssertEqual(path1.components, path2.components)
        XCTAssertEqual(path1.components, path3.components)
    }

    func testAppleDoubleMapping() {
        let regularPath = WebDAVPath("/Documents/file.txt")
        let appleDoublePath = WebDAVPath("/Documents/._file.txt")

        // The real file path of AppleDouble should match regular file path
        XCTAssertEqual(appleDoublePath.realFileAFPPath, regularPath.afpPath)
    }

    func testParentPathConsistency() {
        let filePath = WebDAVPath("/Documents/Work/file.txt")
        let parentPath = WebDAVPath("/Documents/Work")

        XCTAssertEqual(filePath.parentComponents, parentPath.components)
    }
}
