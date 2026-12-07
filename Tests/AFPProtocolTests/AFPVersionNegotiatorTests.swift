// AFPVersionNegotiatorTests.swift
// AfterTalk Tests
//
// Tests for AFP version negotiation

import Testing
import Foundation
@testable import AFPProtocol

@Suite("AFP Version Negotiator Tests")
struct AFPVersionNegotiatorTests {

    // MARK: - Version Selection Tests

    @Test("Select AFP 2.2 from classic server")
    func selectAFP22Classic() {
        let serverVersions = ["AFPVersion 2.0", "AFPVersion 2.1", "AFPVersion 2.2"]
        let version = AFPVersionNegotiator.selectVersion(serverVersions: serverVersions)

        #expect(version == .afp22)
    }

    @Test("Select AFP 2.2 from modern format")
    func selectAFP22Modern() {
        let serverVersions = ["AFP2.0", "AFP2.1", "AFP2.2"]
        let version = AFPVersionNegotiator.selectVersion(serverVersions: serverVersions)

        #expect(version == .afp22)
    }

    @Test("Select highest supported AFP 2.x version (never negotiates unimplemented AFP 3.x)")
    func selectHighestVersion() {
        let serverVersions = ["AFP2.2", "AFP3.0", "AFP3.1", "AFP3.2"]
        let version = AFPVersionNegotiator.selectVersion(serverVersions: serverVersions)

        #expect(version == .afp22)

        let afp3Only = ["AFP3.0", "AFP3.1", "AFP3.2"]
        #expect(AFPVersionNegotiator.selectVersion(serverVersions: afp3Only) == nil)
    }

    @Test("Select AFP 2.1 when 2.2 not available")
    func selectAFP21Fallback() {
        let serverVersions = ["AFPVersion 2.0", "AFPVersion 2.1"]
        let version = AFPVersionNegotiator.selectVersion(serverVersions: serverVersions)

        #expect(version == .afp21)
    }

    @Test("Return nil for unsupported versions")
    func returnNilForUnsupported() {
        let serverVersions = ["AFP1.0", "SomeOtherProtocol"]
        let version = AFPVersionNegotiator.selectVersion(serverVersions: serverVersions)

        #expect(version == nil)
    }

    @Test("Return nil for empty version list")
    func returnNilForEmpty() {
        let version = AFPVersionNegotiator.selectVersion(serverVersions: [])

        #expect(version == nil)
    }

    // MARK: - Version String Tests

    @Test("Get exact version string from server")
    func getExactVersionString() {
        let serverVersions = ["AFPVersion 2.2", "AFP3.0"]
        let versionString = AFPVersionNegotiator.versionString(for: .afp22, from: serverVersions)

        #expect(versionString == "AFPVersion 2.2")
    }

    @Test("Get version string fallback to rawValue")
    func getVersionStringFallback() {
        let serverVersions: [String] = []
        let versionString = AFPVersionNegotiator.versionString(for: .afp22, from: serverVersions)

        #expect(versionString == AFPVersion.afp22.rawValue)
    }

    // MARK: - UAM Tests

    @Test("Find matching UAM case-insensitive")
    func findUAMCaseInsensitive() {
        let serverUAMs = ["Cleartxt Passwrd", "Randnum Exchange"]
        let match = AFPVersionNegotiator.findUAM("cleartxt passwrd", in: serverUAMs)

        #expect(match == "Cleartxt Passwrd")
    }

    @Test("Find matching UAM with whitespace")
    func findUAMWhitespace() {
        let serverUAMs = ["  Cleartxt Passwrd  "]
        let match = AFPVersionNegotiator.findUAM("Cleartxt Passwrd", in: serverUAMs)

        #expect(match == "  Cleartxt Passwrd  ")
    }

    @Test("Return nil for missing UAM")
    func returnNilForMissingUAM() {
        let serverUAMs = ["Cleartxt Passwrd"]
        let match = AFPVersionNegotiator.findUAM("DHX2", in: serverUAMs)

        #expect(match == nil)
    }

    @Test("Supports UAM returns true when present")
    func supportsUAMTrue() {
        let serverUAMs = ["No User Authent", "Cleartxt Passwrd"]

        #expect(AFPVersionNegotiator.supportsUAM("No User Authent", serverUAMs: serverUAMs))
    }

    @Test("Supports UAM returns false when missing")
    func supportsUAMFalse() {
        let serverUAMs = ["Cleartxt Passwrd"]

        #expect(!AFPVersionNegotiator.supportsUAM("No User Authent", serverUAMs: serverUAMs))
    }

    // MARK: - Preferred UAM Tests

    @Test("AppleTalk prefers 2-Way Randnum")
    func appleTalkPrefers2Way() {
        let preferred = AFPVersionNegotiator.preferredUAMs(for: .appleTalk)

        #expect(preferred.first == "2-Way Randnum exchange")
    }

    @Test("TCP prefers 2-Way Randnum over Cleartext")
    func tcpPrefersChallengeResponse() {
        let preferred = AFPVersionNegotiator.preferredUAMs(for: .tcp)

        #expect(preferred.first == "2-Way Randnum exchange")
    }

    @Test("Select UAM for AppleTalk")
    func selectUAMAppleTalk() {
        let serverUAMs = ["Cleartxt Passwrd", "2-Way Randnum exchange"]
        let selected = AFPVersionNegotiator.selectUAM(from: serverUAMs, for: .appleTalk)

        // Should prefer 2-Way Randnum over Cleartext for AppleTalk
        #expect(selected == "2-Way Randnum exchange")
    }

    @Test("Select UAM for TCP prefers challenge-response over Cleartext")
    func selectUAMTCP() {
        let serverUAMs = ["Cleartxt Passwrd", "2-Way Randnum exchange"]
        let selected = AFPVersionNegotiator.selectUAM(from: serverUAMs, for: .tcp)

        // Should prefer 2-Way Randnum over Cleartext on TCP too
        #expect(selected == "2-Way Randnum exchange")

        // Falls back to Cleartext when server only offers Cleartext
        let cleartextOnly = AFPVersionNegotiator.selectUAM(from: ["Cleartxt Passwrd"], for: .tcp)
        #expect(cleartextOnly == "Cleartxt Passwrd")
    }

    @Test("Select UAM fallback")
    func selectUAMFallback() {
        let serverUAMs = ["Randnum Exchange"]  // Not the most preferred
        let selected = AFPVersionNegotiator.selectUAM(from: serverUAMs, for: .appleTalk)

        // Should fall back to Randnum Exchange
        #expect(selected == "Randnum Exchange")
    }

    @Test("Select UAM returns nil when no match")
    func selectUAMNoMatch() {
        let serverUAMs = ["DHX2", "SomeOtherUAM"]
        let selected = AFPVersionNegotiator.selectUAM(from: serverUAMs, for: .tcp)

        #expect(selected == nil)
    }
}
