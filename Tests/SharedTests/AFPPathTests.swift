// AFPPathTests.swift
// Tests
//
// Unit tests for AFP path normalization and resolution

import Foundation
import Testing
@testable import Shared

@Suite(.serialized) struct AFPPathTests {

    // MARK: - Basic Initialization

    @Test func emptyPath() {
        let path = AFPPath("")
        #expect(path.components == [])
        #expect(path.isEmpty)
        #expect(path.string == "")
        #expect(!path.isAbsolute)
    }

    @Test func simplePath() {
        let path = AFPPath("foo")
        #expect(path.components == ["foo"])
        #expect(!path.isEmpty)
        #expect(path.string == "foo")
        #expect(!path.isAbsolute)
    }

    @Test func multiComponentPath() {
        let path = AFPPath("foo/bar/baz")
        #expect(path.components == ["foo", "bar", "baz"])
        #expect(path.string == "foo/bar/baz")
        #expect(!path.isAbsolute)
    }

    // MARK: - Absolute vs Relative Paths

    @Test func absoluteRootPath() {
        let path = AFPPath("/")
        #expect(path.components == [])
        #expect(path.isEmpty)
        #expect(path.isAbsolute)
    }

    @Test func absolutePathWithComponents() {
        let path = AFPPath("/foo/bar")
        #expect(path.components == ["foo", "bar"])
        #expect(path.string == "/foo/bar")
        #expect(path.isAbsolute)
    }

    @Test func relativePathIsNotAbsolute() {
        let path = AFPPath("foo/bar")
        #expect(!path.isAbsolute)
    }

    // MARK: - Dot Normalization (Current Directory)

    @Test func dotNormalizesToEmpty() {
        let path = AFPPath(".")
        #expect(path.components == [])
        #expect(path.isEmpty)
        #expect(!path.isAbsolute)
    }

    @Test func dotInMiddleOfPath() {
        let path = AFPPath("foo/./bar")
        #expect(path.components == ["foo", "bar"])
        #expect(path.string == "foo/bar")
    }

    @Test func multipleDots() {
        let path = AFPPath("./foo/./bar/.")
        #expect(path.components == ["foo", "bar"])
    }

    // MARK: - Double Dot Normalization (Parent Directory)

    @Test func doubleDotAtStart() {
        let path = AFPPath("..")
        #expect(path.components == [".."])
        #expect(path.needsBaseToResolve)
    }

    @Test func doubleDotInMiddleCollapsed() {
        let path = AFPPath("foo/bar/../baz")
        #expect(path.components == ["foo", "baz"])
    }

    @Test func doubleDotAtEnd() {
        let path = AFPPath("foo/bar/..")
        #expect(path.components == ["foo"])
    }

    @Test func multipleDoubleDots() {
        let path = AFPPath("foo/bar/baz/../..")
        #expect(path.components == ["foo"])
    }

    @Test func doubleDotBeyondRoot() {
        let path = AFPPath("foo/../..")
        #expect(path.components == [".."])
        #expect(path.leadingParentCount == 1)
    }

    // MARK: - Trailing Slash Handling

    @Test func trailingSlashRemoved() {
        let path = AFPPath("foo/")
        #expect(path.components == ["foo"])
        #expect(path.string == "foo")
    }

    @Test func multipleTrailingSlashes() {
        let path = AFPPath("foo///")
        #expect(path.components == ["foo"])
    }

    // MARK: - Path Resolution

    @Test func resolveEmptyAgainstBase() {
        // This is the key test for "cd ." behavior
        // When "." normalizes to empty and is resolved against current path,
        // the result should be the current path (no change)
        let dot = AFPPath(".")
        let currentDir = AFPPath(components: ["folder", "subfolder"])
        let resolved = dot.resolved(against: currentDir)
        #expect(resolved.components == ["folder", "subfolder"])
    }

    @Test func resolveRelativeAgainstBase() {
        let relative = AFPPath("child")
        let base = AFPPath(components: ["parent"])
        let resolved = relative.resolved(against: base)
        #expect(resolved.components == ["parent", "child"])
    }

    @Test func resolveDoubleDotAgainstBase() {
        let upOne = AFPPath("..")
        let base = AFPPath(components: ["folder", "subfolder"])
        let resolved = upOne.resolved(against: base)
        #expect(resolved.components == ["folder"])
    }

    @Test func resolveMultipleDoubleDots() {
        let upTwo = AFPPath("../..")
        let base = AFPPath(components: ["a", "b", "c"])
        let resolved = upTwo.resolved(against: base)
        #expect(resolved.components == ["a"])
    }

    @Test func resolveDoubleDotBeyondRoot() {
        // Going up beyond root should stop at root
        let upThree = AFPPath("../../..")
        let base = AFPPath(components: ["a", "b"])
        let resolved = upThree.resolved(against: base)
        #expect(resolved.components == [])
    }

    @Test func resolveComplexPath() {
        let path = AFPPath("../sibling/child")
        let base = AFPPath(components: ["parent", "current"])
        let resolved = path.resolved(against: base)
        #expect(resolved.components == ["parent", "sibling", "child"])
    }

    // MARK: - Properties

    @Test func filename() {
        let path = AFPPath("foo/bar/file.txt")
        #expect(path.filename == "file.txt")
    }

    @Test func filenameOfEmptyPath() {
        let path = AFPPath("")
        #expect(path.filename == "")
    }

    @Test func parent() {
        let path = AFPPath("foo/bar/baz")
        #expect(path.parent.components == ["foo", "bar"])
    }

    @Test func parentPreservesAbsolute() {
        let path = AFPPath("/foo/bar")
        #expect(path.parent.isAbsolute)
        #expect(path.parent.components == ["foo"])
    }

    @Test func isSingleComponent() {
        #expect(AFPPath("foo").isSingleComponent)
        #expect(!AFPPath("foo/bar").isSingleComponent)
        #expect(!AFPPath("").isSingleComponent)
    }

    // MARK: - Appending

    @Test func appendComponent() {
        let base = AFPPath("foo")
        let extended = base.appending("bar")
        #expect(extended.components == ["foo", "bar"])
    }

    @Test func appendDot() {
        let base = AFPPath("foo")
        let extended = base.appending(".")
        #expect(extended.components == ["foo"])
    }

    @Test func appendDoubleDot() {
        let base = AFPPath("foo/bar")
        let extended = base.appending("..")
        #expect(extended.components == ["foo"])
    }

    // MARK: - Init from Components

    @Test func initFromComponents() {
        let path = AFPPath(components: ["foo", "bar"])
        #expect(path.components == ["foo", "bar"])
        #expect(!path.isAbsolute)  // components init is always relative
    }

    @Test func initFromComponentsNormalizes() {
        let path = AFPPath(components: ["foo", ".", "bar", "..", "baz"])
        #expect(path.components == ["foo", "baz"])
    }

    // MARK: - String Literal

    @Test func stringLiteral() {
        let path: AFPPath = "foo/bar"
        #expect(path.components == ["foo", "bar"])
    }

    // MARK: - "/" in Names

    @Test func colonStandsForSlashInName() {
        let path = AFPPath("Reports/May 1:2")
        #expect(path.components == ["Reports", "May 1/2"])
        #expect(path.string == "Reports/May 1:2")
        #expect(path.localName == "May 1:2")
    }

    @Test func exactNamesSurviveTyping() {
        let names = ["In/Out", "a", "1/2/3"]
        let path = AFPPath(components: names, isAbsolute: true)
        #expect(path.string == "/In:Out/a/1:2:3")
        #expect(AFPPath(path.string) == path)
    }

    // MARK: - Edge Cases

    @Test func onlyDots() {
        let path = AFPPath("./././.")
        #expect(path.components == [])
        #expect(path.isEmpty)
    }

    @Test func dotDotDot() {
        // "..." is a valid filename, not a special case
        let path = AFPPath("...")
        #expect(path.components == ["..."])
    }

    @Test func leadingSlashWithDot() {
        let path = AFPPath("/.")
        #expect(path.components == [])
        #expect(path.isAbsolute)
    }

    @Test func leadingSlashWithDoubleDot() {
        // Clamped at root so absolute paths cannot traverse above '/'
        let path = AFPPath("/..")
        #expect(path.components == [])
        #expect(path.isAbsolute)
    }

    @Test("A separator with an accent after it is still a separator")
    func accentAfterSeparator() {
        #expect(AFPPath("a/\u{301}b").components == ["a", "\u{301}b"])
        #expect(AFPPath("/\u{301}b").isAbsolute)
        #expect(AFPPath("/\u{301}b/").components == ["\u{301}b"])
        #expect(Array(AFPPath(components: ["a/\u{301}b"]).localName.utf8) == Array("a:\u{301}b".utf8))
        #expect(AFPPath.names(inSlashOrColonPath: "a:\u{301}b") == ["a", "\u{301}b"])
    }
}
