// SMBPatternMatcherTests.swift
// Tests
//
// Unit tests for SMBPatternMatcher (SMB wildcard pattern matching)

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMBPatternMatcherTests {

    // MARK: - Exact Match Tests

    @Test func exactMatchSameCase() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "file.txt"))
    }

    @Test func exactMatchDifferentCase() {
        #expect(SMBPatternMatcher.matches("FILE.TXT", pattern: "file.txt"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "FILE.TXT"))
        #expect(SMBPatternMatcher.matches("File.Txt", pattern: "FILE.txt"))
    }

    @Test func exactMatchNoMatch() {
        #expect(!SMBPatternMatcher.matches("file.txt", pattern: "other.txt"))
        #expect(!SMBPatternMatcher.matches("file.txt", pattern: "file.doc"))
        #expect(!SMBPatternMatcher.matches("file.txt", pattern: "file"))
    }

    // MARK: - Star Wildcard (*) Tests

    @Test func starMatchesEverything() {
        #expect(SMBPatternMatcher.matches("anything", pattern: "*"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "*"))
        #expect(SMBPatternMatcher.matches("", pattern: "*"))
        #expect(SMBPatternMatcher.matches("a very long filename with spaces.doc", pattern: "*"))
    }

    @Test func starDotStarMatchesFilesWithExtension() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "*.*"))
        #expect(SMBPatternMatcher.matches("document.doc", pattern: "*.*"))
        #expect(SMBPatternMatcher.matches(".hidden", pattern: "*.*"))
        #expect(SMBPatternMatcher.matches("file.name.ext", pattern: "*.*"))
        #expect(!SMBPatternMatcher.matches("noextension", pattern: "*.*"))
    }

    @Test func starAtStart() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "*.txt"))
        #expect(SMBPatternMatcher.matches("document.txt", pattern: "*.txt"))
        #expect(SMBPatternMatcher.matches(".txt", pattern: "*.txt"))
        #expect(!SMBPatternMatcher.matches("file.doc", pattern: "*.txt"))
    }

    @Test func starAtEnd() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "file*"))
        #expect(SMBPatternMatcher.matches("file", pattern: "file*"))
        #expect(SMBPatternMatcher.matches("file.anything", pattern: "file*"))
        #expect(!SMBPatternMatcher.matches("document.txt", pattern: "file*"))
    }

    @Test func starInMiddle() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "f*.txt"))
        #expect(SMBPatternMatcher.matches("fantastic.txt", pattern: "f*.txt"))
        #expect(SMBPatternMatcher.matches("f.txt", pattern: "f*.txt"))
        #expect(!SMBPatternMatcher.matches("File.txt", pattern: "g*.txt"))
    }

    @Test func multipleStars() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "*.*"))
        #expect(SMBPatternMatcher.matches("abc.def.ghi", pattern: "*.*.*"))
        #expect(SMBPatternMatcher.matches("a.b.c", pattern: "*.*.*"))
        #expect(!SMBPatternMatcher.matches("file.txt", pattern: "*.*.*"))
    }

    @Test func consecutiveStars() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "**"))
        #expect(SMBPatternMatcher.matches("anything", pattern: "***"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "file**.txt"))
    }

    // MARK: - Question Mark Wildcard (?) Tests

    @Test func questionMarkMatchesSingleCharacter() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "fil?.txt"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "?ile.txt"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "file.tx?"))
    }

    @Test func questionMarkDoesNotMatchEmpty() {
        #expect(!SMBPatternMatcher.matches("fil.txt", pattern: "fil?.txt"))
        #expect(!SMBPatternMatcher.matches("file.txt", pattern: "file?.txt"))
    }

    @Test func questionMarkDoesNotMatchMultiple() {
        #expect(!SMBPatternMatcher.matches("files.txt", pattern: "fil?.txt"))
    }

    @Test func multipleQuestionMarks() {
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "????.txt"))
        #expect(!SMBPatternMatcher.matches("fil.txt", pattern: "????.txt"))
        #expect(!SMBPatternMatcher.matches("files.txt", pattern: "????.txt"))
    }

    @Test func consecutiveQuestionMarks() {
        #expect(SMBPatternMatcher.matches("abc", pattern: "???"))
        #expect(!SMBPatternMatcher.matches("ab", pattern: "???"))
        #expect(!SMBPatternMatcher.matches("abcd", pattern: "???"))
    }

    // MARK: - Combined Wildcards Tests

    @Test func starAndQuestionMarkCombined() {
        #expect(SMBPatternMatcher.matches("file1.txt", pattern: "file?.t*"))
        #expect(SMBPatternMatcher.matches("file2.tar", pattern: "file?.t*"))
        #expect(SMBPatternMatcher.matches("fileA.txt", pattern: "file?.t*"))
        #expect(!SMBPatternMatcher.matches("file12.txt", pattern: "file?.t*"))
    }

    @Test func questionMarkThenStar() {
        #expect(SMBPatternMatcher.matches("abc", pattern: "?*"))
        #expect(SMBPatternMatcher.matches("a", pattern: "?*"))
        #expect(SMBPatternMatcher.matches("abcdef", pattern: "?*"))
        #expect(!SMBPatternMatcher.matches("", pattern: "?*"))
    }

    @Test func starThenQuestionMark() {
        #expect(SMBPatternMatcher.matches("abc", pattern: "*?"))
        #expect(SMBPatternMatcher.matches("a", pattern: "*?"))
        #expect(SMBPatternMatcher.matches("abcdef", pattern: "*?"))
        #expect(!SMBPatternMatcher.matches("", pattern: "*?"))
    }

    @Test func complexCombination() {
        #expect(SMBPatternMatcher.matches("document1.txt", pattern: "doc*?.txt"))
        #expect(SMBPatternMatcher.matches("doc1.txt", pattern: "doc*?.txt"))
        #expect(!SMBPatternMatcher.matches("doc.txt", pattern: "doc*?.txt"))
    }

    // MARK: - Edge Cases

    @Test func emptyStringWithEmptyPattern() {
        #expect(SMBPatternMatcher.matches("", pattern: ""))
    }

    @Test func emptyStringWithStarPattern() {
        #expect(SMBPatternMatcher.matches("", pattern: "*"))
    }

    @Test func emptyStringWithQuestionPattern() {
        #expect(!SMBPatternMatcher.matches("", pattern: "?"))
    }

    @Test func emptyStringWithNonEmptyPattern() {
        #expect(!SMBPatternMatcher.matches("", pattern: "file"))
    }

    @Test func nonEmptyStringWithEmptyPattern() {
        #expect(!SMBPatternMatcher.matches("file", pattern: ""))
    }

    @Test func onlyStars() {
        #expect(SMBPatternMatcher.matches("", pattern: "***"))
        #expect(SMBPatternMatcher.matches("anything", pattern: "***"))
    }

    @Test func onlyQuestionMarks() {
        #expect(SMBPatternMatcher.matches("abc", pattern: "???"))
        #expect(!SMBPatternMatcher.matches("ab", pattern: "???"))
    }

    // MARK: - Case Sensitivity Tests

    @Test func caseInsensitiveExactMatch() {
        #expect(SMBPatternMatcher.matches("FILE.TXT", pattern: "file.txt"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "FILE.TXT"))
        #expect(SMBPatternMatcher.matches("FiLe.TxT", pattern: "fIlE.tXt"))
    }

    @Test func caseInsensitiveWildcardMatch() {
        #expect(SMBPatternMatcher.matches("FILE.TXT", pattern: "*.txt"))
        #expect(SMBPatternMatcher.matches("file.TXT", pattern: "*.TXT"))
        #expect(SMBPatternMatcher.matches("FILE.txt", pattern: "file*"))
        #expect(SMBPatternMatcher.matches("Document.Txt", pattern: "doc*.txt"))
    }

    // MARK: - Special Characters Tests

    @Test func dotInFilename() {
        #expect(SMBPatternMatcher.matches(".", pattern: "."))
        #expect(SMBPatternMatcher.matches("..", pattern: ".."))
        #expect(SMBPatternMatcher.matches(".hidden", pattern: ".hidden"))
        #expect(SMBPatternMatcher.matches(".hidden", pattern: ".*"))
    }

    @Test func spacesInFilename() {
        #expect(SMBPatternMatcher.matches("my file.txt", pattern: "my file.txt"))
        #expect(SMBPatternMatcher.matches("my file.txt", pattern: "my *.txt"))
        #expect(SMBPatternMatcher.matches("my file.txt", pattern: "my file.*"))
        #expect(SMBPatternMatcher.matches("my file.txt", pattern: "* file.txt"))
    }

    @Test func specialCharactersInFilename() {
        #expect(SMBPatternMatcher.matches("file-name.txt", pattern: "file-name.txt"))
        #expect(SMBPatternMatcher.matches("file_name.txt", pattern: "file_name.txt"))
        #expect(SMBPatternMatcher.matches("file(1).txt", pattern: "file(1).txt"))
        #expect(SMBPatternMatcher.matches("file[1].txt", pattern: "file[1].txt"))
    }

    // MARK: - Real-World SMB Patterns

    @Test func smbTypicalPatterns() {
        // Common SMB directory query patterns
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "*"))
        #expect(SMBPatternMatcher.matches("file.txt", pattern: "*.*"))
        #expect(SMBPatternMatcher.matches("readme.txt", pattern: "*.txt"))
        #expect(SMBPatternMatcher.matches("photo.jpg", pattern: "*.jpg"))
        #expect(SMBPatternMatcher.matches("PHOTO.JPG", pattern: "*.jpg"))
    }

    @Test func dotAndDotDotDirectories() {
        // Windows clients often query for . and ..
        #expect(SMBPatternMatcher.matches(".", pattern: "*"))
        #expect(SMBPatternMatcher.matches("..", pattern: "*"))
        #expect(SMBPatternMatcher.matches(".", pattern: "?"))
        #expect(SMBPatternMatcher.matches("..", pattern: "??"))
    }

    // MARK: - wildcardMatch Direct Tests

    @Test func wildcardMatchDirectCall() {
        // Test the lower-level wildcardMatch function directly
        #expect(SMBPatternMatcher.wildcardMatch("file", "file"))
        #expect(SMBPatternMatcher.wildcardMatch("file", "f*"))
        #expect(SMBPatternMatcher.wildcardMatch("file", "???e"))
        #expect(!SMBPatternMatcher.wildcardMatch("file", "other"))
    }

    @Test func wildcardMatchEmptyInputs() {
        #expect(SMBPatternMatcher.wildcardMatch("", ""))
        #expect(SMBPatternMatcher.wildcardMatch("", "*"))
        #expect(!SMBPatternMatcher.wildcardMatch("", "?"))
        #expect(!SMBPatternMatcher.wildcardMatch("a", ""))
    }

    // MARK: - Backtracking Tests

    @Test func backtrackingRequired() {
        // Patterns that require the algorithm to backtrack
        #expect(SMBPatternMatcher.matches("abcabc", pattern: "*abc"))
        #expect(SMBPatternMatcher.matches("aaaaab", pattern: "*ab"))
        #expect(SMBPatternMatcher.matches("xyzxyzxyz", pattern: "*xyz"))
    }

    @Test func complexBacktracking() {
        #expect(SMBPatternMatcher.matches("abcdefg", pattern: "a*c*g"))
        #expect(SMBPatternMatcher.matches("aXbYcZd", pattern: "a*b*c*d"))
        #expect(!SMBPatternMatcher.matches("abcdef", pattern: "a*c*g"))
    }
}
