// AFPServerTests.swift
// Integration Tests
//
// Integration tests against a real or emulated AFP server
// Requires a running AFP server (e.g., Basilisk II with Personal File Sharing)

import XCTest
@testable import AFPProtocol

/// Integration tests that require a running AFP server
/// Set the AFP_TEST_HOST environment variable to the server address
/// These tests are skipped by default unless a test server is configured
final class AFPServerTests: XCTestCase {

    var client: AFPClient?
    var testHost: String?
    var testPort: UInt16 = 548

    override func setUp() async throws {
        // Get test server from environment
        testHost = ProcessInfo.processInfo.environment["AFP_TEST_HOST"]

        if let portString = ProcessInfo.processInfo.environment["AFP_TEST_PORT"],
           let port = UInt16(portString) {
            testPort = port
        }

        // Skip tests if no server configured
        try XCTSkipUnless(testHost != nil, "AFP_TEST_HOST not set - skipping integration tests")
    }

    override func tearDown() async throws {
        if let client = client {
            await client.disconnect()
        }
        client = nil
    }

    // MARK: - Connection Tests

    func testConnect() async throws {
        let host = try XCTUnwrap(testHost)
        client = AFPClient(host: host, port: testPort)

        try await client?.connect()
        // If we get here without throwing, connection succeeded
    }

    func testGuestLogin() async throws {
        let host = try XCTUnwrap(testHost)
        client = AFPClient(host: host, port: testPort)

        try await client?.connect()
        try await client?.loginGuest()

        // Verify we can get server info after login
        let volumes = try await client?.getVolumes()
        XCTAssertNotNil(volumes)
        print("Available volumes: \(volumes?.map { $0.name } ?? [])")
    }

    // MARK: - Volume Tests

    func testGetVolumes() async throws {
        let host = try XCTUnwrap(testHost)
        client = AFPClient(host: host, port: testPort)

        try await client?.connect()
        try await client?.loginGuest()

        let volumes = try await client?.getVolumes()
        XCTAssertNotNil(volumes)
        XCTAssertFalse(volumes?.isEmpty ?? true, "Server should have at least one volume")

        for volume in volumes ?? [] {
            print("Volume: \(volume.name), hasPassword: \(volume.hasPassword)")
        }
    }

    func testOpenVolume() async throws {
        let host = try XCTUnwrap(testHost)
        client = AFPClient(host: host, port: testPort)

        try await client?.connect()
        try await client?.loginGuest()

        let volumes = try await client?.getVolumes() ?? []
        try XCTSkipIf(volumes.isEmpty, "No volumes available on server")

        let volumeID = try await client?.openVolume(name: volumes[0].name)
        XCTAssertNotNil(volumeID)

        print("Opened volume '\(volumes[0].name)' with ID: \(volumeID ?? 0)")
    }

    // MARK: - Directory Tests

    func testEnumerateRoot() async throws {
        let host = try XCTUnwrap(testHost)
        client = AFPClient(host: host, port: testPort)

        try await client?.connect()
        try await client?.loginGuest()

        let volumes = try await client?.getVolumes() ?? []
        try XCTSkipIf(volumes.isEmpty, "No volumes available on server")

        let volumeID = try await client?.openVolume(name: volumes[0].name)
        let volumeIDUnwrapped = try XCTUnwrap(volumeID)

        let items = try await client?.enumerate(
            volumeID: volumeIDUnwrapped,
            directoryID: 2  // Root directory
        )

        XCTAssertNotNil(items)
        print("Root directory contains \(items?.count ?? 0) items:")
        for item in items ?? [] {
            let type = item.isDirectory ? "[DIR]" : "[FILE]"
            print("  \(type) \(item.name)")
        }
    }

    // MARK: - Performance Tests

    func testConnectionPerformance() async throws {
        let host = try XCTUnwrap(testHost)

        // Measure connection time
        let startTime = Date()

        client = AFPClient(host: host, port: testPort)
        try await client?.connect()
        try await client?.loginGuest()

        let elapsed = Date().timeIntervalSince(startTime)
        print("Connection + login took \(elapsed) seconds")

        XCTAssertLessThan(elapsed, 10.0, "Connection should complete within 10 seconds")
    }
}

// MARK: - Test Configuration

extension AFPServerTests {
    /// Instructions for setting up a test server
    static let setupInstructions = """
    To run integration tests, you need an AFP server.

    Option 1: Basilisk II or SheepShaver
    1. Set up a Mac OS 8/9 emulator
    2. Enable Personal File Sharing in the Sharing control panel
    3. Note the IP address from the TCP/IP control panel

    Option 2: Netatalk (Linux/BSD)
    1. Install netatalk: apt install netatalk
    2. Configure for AFP 2.2: add 'afp2.2 = yes' to afp.conf
    3. Restart: systemctl restart netatalk

    Then run tests with:
    AFP_TEST_HOST=192.168.1.100 swift test --filter AFPServerTests
    """
}
