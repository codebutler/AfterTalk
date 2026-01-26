// SMBPathTests.swift
// Tests
//
// Unit tests for SMBPath (SMB file path parsing and manipulation)

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMBPathTests {

    // MARK: - Basic Initialization Tests

    @Test func initWithEmptyString() {
        let path = SMBPath("")
        #expect(path.isRoot)
        #expect(path.components.isEmpty)
        #expect(path.streamName == nil)
    }

    @Test func initWithBackslashOnly() {
        let path = SMBPath("\\")
        #expect(path.isRoot)
        #expect(path.components.isEmpty)
    }

    @Test func initWithForwardSlashOnly() {
        let path = SMBPath("/")
        #expect(path.isRoot)
        #expect(path.components.isEmpty)
    }

    @Test func initWithSimpleFilename() {
        let path = SMBPath("file.txt")
        #expect(path.components == ["file.txt"])
        #expect(!path.isRoot)
    }

    @Test func initWithBackslashPath() {
        let path = SMBPath("\\folder\\file.txt")
        #expect(path.components == ["folder", "file.txt"])
    }

    @Test func initWithBackslashPathNoLeading() {
        let path = SMBPath("folder\\file.txt")
        #expect(path.components == ["folder", "file.txt"])
    }

    @Test func initWithDeepPath() {
        let path = SMBPath("\\level1\\level2\\level3\\file.txt")
        #expect(path.components == ["level1", "level2", "level3", "file.txt"])
    }

    // MARK: - Forward Slash in Filenames (Classic Mac)

    @Test func forwardSlashInFilename() {
        // Classic Mac allows forward slashes in filenames
        // SMB uses backslash as separator, so forward slashes are part of the filename
        let path = SMBPath("\\folder\\file/with/slash.txt")
        #expect(path.components == ["folder", "file/with/slash.txt"])
        #expect(path.filename == "file/with/slash.txt")
    }

    @Test func multipleForwardSlashesInFilename() {
        let path = SMBPath("a/b/c/d")
        // Since there's no backslash, the entire string is one component
        #expect(path.components == ["a/b/c/d"])
    }

    @Test func mixedSlashes() {
        let path = SMBPath("\\dir1\\file/name\\dir2\\final/file")
        #expect(path.components == ["dir1", "file/name", "dir2", "final/file"])
    }

    // MARK: - Leading/Trailing Separator Trimming

    @Test func trailingBackslash() {
        let path = SMBPath("folder\\file.txt\\")
        #expect(path.components == ["folder", "file.txt"])
    }

    @Test func trailingForwardSlash() {
        let path = SMBPath("folder\\file.txt/")
        #expect(path.components == ["folder", "file.txt"])
    }

    @Test func leadingAndTrailingSlashes() {
        let path = SMBPath("/\\folder\\\\")
        #expect(path.components == ["folder"])
    }

    @Test func multipleBackslashes() {
        // Double backslashes should create empty components which are omitted
        let path = SMBPath("\\\\folder\\\\file")
        #expect(path.components == ["folder", "file"])
    }

    // MARK: - Stream Parsing Tests

    @Test func streamParsingAFPResource() {
        let path = SMBPath("file.txt:AFP_Resource:$DATA")
        #expect(path.components == ["file.txt"])
        #expect(path.streamName == "AFP_Resource")
    }

    @Test func streamParsingComAppleResourceFork() {
        let path = SMBPath("file.txt:com.apple.resourcefork:$DATA")
        #expect(path.components == ["file.txt"])
        #expect(path.streamName == "AFP_Resource")  // Normalized
    }

    @Test func streamParsingAFPAfpInfo() {
        let path = SMBPath("file.txt:AFP_AfpInfo:$DATA")
        #expect(path.components == ["file.txt"])
        #expect(path.streamName == "AFP_AfpInfo")
    }

    @Test func streamParsingComAppleFinderInfo() {
        let path = SMBPath("file.txt:com.apple.finderinfo:$DATA")
        #expect(path.components == ["file.txt"])
        #expect(path.streamName == "AFP_AfpInfo")  // Normalized
    }

    @Test func streamParsingWithoutDataSuffix() {
        let path = SMBPath("file.txt:AFP_Resource")
        #expect(path.components == ["file.txt"])
        #expect(path.streamName == "AFP_Resource")
    }

    @Test func streamParsingCustomStream() {
        let path = SMBPath("file.txt:CustomStream:$DATA")
        #expect(path.streamName == "CustomStream")
    }

    @Test func streamParsingEmptyStreamName() {
        // "file.txt:" with nothing after colon
        let path = SMBPath("file.txt:")
        #expect(path.components == ["file.txt"])
        #expect(path.streamName == nil)
    }

    @Test func streamParsingInPath() {
        let path = SMBPath("\\folder\\file.txt:AFP_Resource:$DATA")
        #expect(path.components == ["folder", "file.txt"])
        #expect(path.streamName == "AFP_Resource")
    }

    @Test func streamParsingCaseInsensitive() {
        let path1 = SMBPath("file:AFP_RESOURCE:$DATA")
        let path2 = SMBPath("file:afp_resource:$DATA")
        #expect(path1.streamName == "AFP_Resource")
        #expect(path2.streamName == "AFP_Resource")
    }

    // MARK: - Properties Tests

    @Test func isRoot() {
        #expect(SMBPath("").isRoot)
        #expect(SMBPath("\\").isRoot)
        #expect(!SMBPath("file").isRoot)
        #expect(!SMBPath("\\folder").isRoot)
    }

    @Test func filename() {
        #expect(SMBPath("").filename == "")
        #expect(SMBPath("file.txt").filename == "file.txt")
        #expect(SMBPath("\\folder\\file.txt").filename == "file.txt")
        #expect(SMBPath("\\a\\b\\c").filename == "c")
    }

    @Test func parent() {
        let path = SMBPath("\\folder\\subfolder\\file.txt")
        let parent = path.parent

        #expect(parent.components == ["folder", "subfolder"])
        #expect(parent.streamName == nil)  // Stream is not inherited
    }

    @Test func parentOfSingleComponent() {
        let path = SMBPath("file.txt")
        let parent = path.parent
        #expect(parent.isRoot)
    }

    @Test func parentOfRoot() {
        let path = SMBPath("")
        let parent = path.parent
        #expect(parent.isRoot)
    }

    @Test func parentWithStream() {
        let path = SMBPath("\\folder\\file.txt:AFP_Resource")
        let parent = path.parent

        #expect(parent.components == ["folder"])
        #expect(parent.streamName == nil)  // Stream not inherited
    }

    @Test func withoutStream() {
        let path = SMBPath("\\folder\\file.txt:AFP_Resource")
        let withoutStream = path.withoutStream

        #expect(withoutStream.components == ["folder", "file.txt"])
        #expect(withoutStream.streamName == nil)
    }

    @Test func withoutStreamWhenNoStream() {
        let path = SMBPath("\\folder\\file.txt")
        let withoutStream = path.withoutStream

        #expect(withoutStream.components == path.components)
        #expect(withoutStream.streamName == nil)
    }

    // MARK: - Description Tests

    @Test func descriptionSimple() {
        let path = SMBPath("\\folder\\file.txt")
        #expect(path.description == "folder/file.txt")
    }

    @Test func descriptionWithStream() {
        let path = SMBPath("\\folder\\file.txt:AFP_Resource")
        #expect(path.description == "folder/file.txt:AFP_Resource")
    }

    @Test func descriptionRoot() {
        let path = SMBPath("")
        #expect(path.description == "")
    }

    @Test func cacheKey() {
        let path = SMBPath("\\folder\\file.txt:AFP_Resource")
        #expect(path.cacheKey == "folder/file.txt")  // No stream in cache key
    }

    @Test func cacheKeyRoot() {
        let path = SMBPath("")
        #expect(path.cacheKey == "")
    }

    // MARK: - Appending Tests

    @Test func appendingToRoot() {
        let path = SMBPath("")
        let appended = path.appending("file.txt")

        #expect(appended.components == ["file.txt"])
    }

    @Test func appendingToPath() {
        let path = SMBPath("\\folder")
        let appended = path.appending("file.txt")

        #expect(appended.components == ["folder", "file.txt"])
    }

    @Test func appendingPreservesStream() {
        let path = SMBPath("\\folder:AFP_Resource")
        let appended = path.appending("file.txt")

        #expect(appended.components == ["folder", "file.txt"])
        #expect(appended.streamName == "AFP_Resource")
    }

    @Test func appendingWithSlashInFilename() {
        let path = SMBPath("\\folder")
        let appended = path.appending("file/with/slash.txt")

        #expect(appended.components == ["folder", "file/with/slash.txt"])
    }

    // MARK: - Component Initialization Tests

    @Test func initWithComponents() {
        let path = SMBPath(components: ["a", "b", "c"])
        #expect(path.components == ["a", "b", "c"])
        #expect(path.streamName == nil)
    }

    @Test func initWithComponentsAndStream() {
        let path = SMBPath(components: ["folder", "file"], streamName: "AFP_Resource")
        #expect(path.components == ["folder", "file"])
        #expect(path.streamName == "AFP_Resource")
    }

    @Test func initWithEmptyComponents() {
        let path = SMBPath(components: [])
        #expect(path.isRoot)
    }

    // MARK: - String Literal Initialization

    @Test func stringLiteralInit() {
        let path: SMBPath = "\\folder\\file.txt"
        #expect(path.components == ["folder", "file.txt"])
    }

    // MARK: - Hashable Tests

    @Test func hashableEquality() {
        let path1 = SMBPath("\\folder\\file.txt")
        let path2 = SMBPath("\\folder\\file.txt")
        #expect(path1 == path2)
    }

    @Test func hashableInequality() {
        let path1 = SMBPath("\\folder\\file1.txt")
        let path2 = SMBPath("\\folder\\file2.txt")
        #expect(path1 != path2)
    }

    @Test func hashableWithStream() {
        let path1 = SMBPath("\\file:AFP_Resource")
        let path2 = SMBPath("\\file:AFP_Resource")
        let path3 = SMBPath("\\file")
        #expect(path1 == path2)
        #expect(path1 != path3)
    }

    @Test func hashableInSet() {
        var set = Set<SMBPath>()
        set.insert(SMBPath("\\a\\b"))
        set.insert(SMBPath("\\a\\b"))  // Duplicate
        set.insert(SMBPath("\\a\\c"))
        #expect(set.count == 2)
    }

    // MARK: - Edge Cases

    @Test func unicodeInPath() {
        let path = SMBPath("\\folder\\\u{6587}\u{4EF6}.txt")
        #expect(path.components == ["folder", "\u{6587}\u{4EF6}.txt"])
        #expect(path.filename == "\u{6587}\u{4EF6}.txt")
    }

    @Test func emojiInPath() {
        let path = SMBPath("\\\u{1F4C1}\\\u{1F4C4}.txt")
        #expect(path.components == ["\u{1F4C1}", "\u{1F4C4}.txt"])
    }

    @Test func spacesInPath() {
        let path = SMBPath("\\My Documents\\My File.txt")
        #expect(path.components == ["My Documents", "My File.txt"])
    }

    @Test func dotsInFilename() {
        let path = SMBPath("\\folder\\file.name.ext.txt")
        #expect(path.filename == "file.name.ext.txt")
    }

    @Test func singleDot() {
        // "." as a component
        let path = SMBPath("\\folder\\.\\file")
        #expect(path.components == ["folder", ".", "file"])
    }

    @Test func doubleDot() {
        // ".." as a component (not resolved, just stored)
        let path = SMBPath("\\folder\\..\\file")
        #expect(path.components == ["folder", "..", "file"])
    }

    @Test func colonOnlyStream() {
        // Just ":$DATA" with no actual stream name before $DATA
        let path = SMBPath("file:$DATA")
        // After removing ":$DATA" suffix, stream part is empty, so stream is nil
        // Wait, looking at the code: streamPart = "$DATA", then dropLast(6) removes ":$DATA"
        // But ":$DATA" is 6 chars, and "$DATA" is 5 chars, so it removes the whole thing
        // Actually streamPart starts AFTER the first colon, so it's "$DATA"
        // Then hasSuffix(":$DATA") is false (streamPart is "$DATA", not ":$DATA")
        // So streamPart remains "$DATA" which is not empty, so it returns as stream name
        #expect(path.streamName == "$DATA")
    }

    @Test func veryLongPath() {
        let components = (0..<50).map { "dir\($0)" }
        let pathString = "\\" + components.joined(separator: "\\")
        let path = SMBPath(pathString)
        #expect(path.components.count == 50)
    }

    @Test func veryLongFilename() {
        let longName = String(repeating: "a", count: 255)
        let path = SMBPath("\\folder\\\(longName)")
        #expect(path.filename.count == 255)
    }
}
