// Behavior that depends on the version and the answers of the host, and drawing that hosts rely on.

import Foundation
import Testing
import TestSupport
@testable import TimbuktuProtocol

@Suite("Timbuktu host versions and errors", .timeLimit(.minutes(1)))
struct TimbuktuHostVersionTests {
    private func send(to configuration: TimbuktuMockHost.Configuration, files: [String] = ["Readme.txt"]) async throws -> [TimbuktuMockHost.ReceivedFile] {
        let host = TimbuktuMockHost(configuration: configuration)
        defer { Task { await host.stop() } }
        let attachments = files.map { TimbuktuFileAttachment(filename: $0, dataFork: Data("Hello".utf8), resourceFork: Data([1, 2])) }
        try await TimbuktuClient.sendFlashNote(
            provider: host, note: TimbuktuFlashNote(message: "Hi", attachments: attachments), timeout: .seconds(5)
        )
        return await host.recordedFiles()
    }

    @Test("Files reach hosts that answer every step and hosts that don't", arguments: [UInt16(4), 5])
    func sendVersions(version: UInt16) async throws {
        var configuration = TimbuktuMockHost.Configuration()
        configuration.sendVersion = version
        let files = try await send(to: configuration)
        #expect(files.map(\.filename) == ["FlashNote", "Readme.txt"])
        #expect(files.last?.dataFork == Data("Hello".utf8))
        #expect(files.last?.resourceFork == Data([1, 2]))
    }

    @Test("An error in any step fails the transfer", arguments: [UInt16(4), 5], [
        TimbuktuWire.SendOpcode.startTransfer, .startFile, .startFork, .endFork, .endFile,
    ])
    func sendErrors(version: UInt16, step: TimbuktuWire.SendOpcode) async throws {
        var configuration = TimbuktuMockHost.Configuration()
        configuration.sendVersion = version
        configuration.sendErrors = [step.rawValue: -34] // dskFulErr
        await #expect(throws: TimbuktuError.fromHostCode(-34, service: .send)) {
            _ = try await send(to: configuration)
        }
    }

    @Test("Long file names keep their extension and stay different")
    func longNames() async throws {
        let stem = "Quarterly report for the board of directors"
        let files = try await send(to: .init(), files: ["\(stem) 2023.txt", "\(stem) 2024.txt"])
        let names = files.dropFirst().map(\.filename)
        #expect(names.allSatisfy { $0.count == 31 && $0.hasSuffix(".txt") })
        #expect(Set(names).count == 2)
    }

    @Test("A host that can only be watched refuses control")
    func controlOldHost() async throws {
        var configuration = TimbuktuMockHost.Configuration()
        configuration.screenShareVersion = 8
        let host = TimbuktuMockHost(configuration: configuration)
        await #expect(throws: TimbuktuError.self) {
            _ = try await TimbuktuClient.openScreenSession(provider: host, mode: .control, timeout: .seconds(5))
        }
        let session = try await TimbuktuClient.openScreenSession(provider: host, mode: .observe, timeout: .seconds(5))
        await session.close()
        await host.stop()
    }

    // MARK: Drawing

    private func decoder(_ width: Int, _ height: Int) throws -> TimbuktuQDPDecoder {
        let decoder = TimbuktuQDPDecoder(initialWidth: width, initialHeight: height, initialDepth: 8)
        _ = try decoder.feed(TimbuktuQDPEncoder.encodeStreamHeader(width: width, height: height, depth: 8, qdpVersion: 11))
        return decoder
    }

    private func draw(_ payload: [UInt8], with decoder: TimbuktuQDPDecoder) throws {
        _ = try decoder.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: payload)))
    }

    /// One character per pixel, "#" for black.
    private func rows(_ decoder: TimbuktuQDPDecoder) -> [String] {
        let frame = decoder.snapshot()
        return (0..<frame.height).map { y in
            String((0..<frame.width).map { frame.rgba[(y * frame.width + $0) * 4] == 0 ? "#" : "." })
        }
    }

    @Test("Scrolling stays inside its rectangle and clears what it uncovers")
    func scroll() throws {
        let decoder = try decoder(8, 12)
        try draw([0x46] + TimbuktuQDPEncoder.encodeDeltaRect(dt: 4, dl: 0, dh: 8, dw: 8), with: decoder)
        // The same rectangle, 3 pixels up.
        try draw([0x42] + TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 0, dw: 0) + [0x00, 0xFF, 0xFF, 0xFD], with: decoder)
        let white = String(repeating: ".", count: 8), black = String(repeating: "#", count: 8)
        #expect(rows(decoder) == Array(repeating: white, count: 4) + Array(repeating: black, count: 5) + Array(repeating: white, count: 3))
    }

    @Test("Ovals are round")
    func oval() throws {
        let decoder = try decoder(10, 10)
        try draw([0x55] + TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 10, dw: 10), with: decoder)
        let picture = rows(decoder)
        #expect(picture.first?.first == ".")
        #expect(picture.last?.last == ".")
        #expect(picture[5] == "##########")
        #expect(picture[0] == String(picture[0].reversed()))
        #expect(picture[0].contains("#"))
    }

    @Test("Making room in a cache with tens of thousands of blocks is fast")
    func eviction() throws {
        let slots = 65_535, count = 20_000
        let cacheBytes = 72 + 36 * count
        let decoder = TimbuktuQDPDecoder(initialWidth: 4096, initialHeight: 4096, initialDepth: 8)
        let sizes = [cacheBytes >> 24, cacheBytes >> 16, cacheBytes >> 8, cacheBytes, slots >> 8, slots].map { UInt8($0 & 255) }
        _ = try decoder.feed(Data([0x3B, 8, 0x78, 0, 11] + sizes))
        let pattern: [UInt8] = [0x19, 0, 1, 2, 3, 4, 5, 6, 7, 8]
        for _ in 0..<(count / 1_000) {
            try draw([UInt8](repeatElement(pattern, count: 1_000).joined()), with: decoder)
        }
        let duration = try ContinuousClock().measure { try draw(pattern, with: decoder) }
        // Took minutes when the cache was searched for every block that had to go.
        #expect(duration < .seconds(5))
    }
}
