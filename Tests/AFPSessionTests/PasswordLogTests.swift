// PasswordLogTests.swift
// AFPSessionTests
//
// No password reaches a log line. The process's logging is bootstrapped once
// to a handler that records every line at trace level while a capture is
// running (and drops everything otherwise), then every UAM logs in, right
// and wrong, and a volume opens with its password. The capture must contain
// the client's own trace of those commands (or the check proves nothing),
// and none of its lines may hold the passwords as text or as hex.

import Foundation
import Testing
import Logging
@testable import AFPServer
@testable import AFPProtocol
import AFPSession
@testable import AppleTalkCore
import AfterTalkEmbedKit

/// Every log line of the process while `capturing` is on.
final class LogCapture: @unchecked Sendable {
    static let shared = LogCapture()
    private let lock = NSLock()
    private var isCapturing = false
    private var captured: [String] = []

    var capturing: Bool {
        get { lock.withLock { isCapturing } }
        set { lock.withLock { isCapturing = newValue } }
    }

    var lines: [String] { lock.withLock { captured } }

    func append(_ line: String) {
        lock.withLock { if isCapturing { captured.append(line) } }
    }

    /// Install the handler (once per process: swift-log allows one bootstrap).
    static let installed: Void = {
        LoggingSystem.bootstrap { label in CaptureHandler(label: label) }
    }()
}

struct CaptureHandler: LogHandler {
    let label: String
    var metadata: Logger.Metadata = [:]

    /// Trace while capturing, so every line is produced; otherwise nothing.
    var logLevel: Logger.Level {
        get { LogCapture.shared.capturing ? .trace : .critical }
        set {}
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        let extra = (metadata ?? [:]).merging(self.metadata) { a, _ in a }
        LogCapture.shared.append("[\(label)] \(level) \(message) \(extra)")
    }
}

@Suite("No password in any log line", .serialized, .timeLimit(.minutes(1)))
struct PasswordLogTests {
    /// Distinctive bytes, so a match is a leak and not a coincidence.
    static let password = Array("Zq7#Wx4!".utf8)
    static let wrongPassword = Array("Kv9%Jm2&".utf8)
    static let volumePassword = Array("Vp3*Yb8@".utf8)

    /// Short windows of a secret as they could appear in a line: ASCII, and
    /// hex (both cases, contiguous and space-separated).
    static func needles(_ secret: [UInt8]) -> [String] {
        var result: [String] = []
        for width in [3, 4] where secret.count >= width {
            for start in 0...(secret.count - width) {
                let window = Array(secret[start..<(start + width)])
                if width == 4 { result.append(String(decoding: window, as: UTF8.self)) }
                let hex = window.map { String($0, radix: 16).leftPadded() }
                for joined in [hex.joined(), hex.joined(separator: " ")] {
                    result.append(joined.lowercased())
                    result.append(joined.uppercased())
                }
            }
        }
        return result
    }

    @Test("Every UAM, right and wrong, and FPOpenVol with a password: the capture has the commands, never a password")
    func passwordsAreNeverLogged() async throws {
        LogCapture.installed
        let lan = ClosureSwitch()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        let secret = TreeVolume(name: "Secret", volumeID: 2)
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume, secret]) {
            $0.supportedUAMs = AFPServerUAM.allNames
            $0.allowGuest = false
            $0.users = [AFPServerUser(username: "Alice", passwordBytes: Self.password)]
            $0.volumeAccess = [2: AFPVolumeAccess(password: Self.volumePassword)]
        }
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }

        LogCapture.shared.capturing = true
        for uam: UInt8 in [1, 2, 3] {
            let handle = try await c.connect(alpha.address)
            #expect(try await c.login(handle, uam, user: "Alice", password: Self.wrongPassword) == AFPResultCode.userNotAuth.rawValue)
            #expect(try await c.login(handle, uam, user: "Alice", password: Self.password) == 0)
            let opened = try await c.call(.clientOpenVolumeRef) {
                $0.u32(handle); $0.string("Secret"); $0.u8(8); $0.bytes(Self.volumePassword)
            }
            #expect(opened.status == 0)
            let wrongVolume = try await c.call(.clientOpenVolumeRef) {
                $0.u32(handle); $0.string("Secret"); $0.u8(8); $0.bytes(Self.wrongPassword)
            }
            #expect(wrongVolume.status == AFPResultCode.accessDenied.rawValue)
            #expect(try await c.call(.clientDisconnect) { $0.u32(handle) }.status == 0)
        }
        LogCapture.shared.capturing = false
        await alpha.stop()

        let lines = LogCapture.shared.lines
        // Not vacuous: the client traced each sensitive command going out.
        for code in ["12", "13", "18"] {
            #expect(lines.contains { $0.hasPrefix("[com.codebutler.aftertalk.asp]") && $0.contains("cmd=0x\(code)") },
                    "no client trace of command 0x\(code)")
        }
        #expect(lines.contains { $0.hasPrefix("[com.codebutler.aftertalk.asp]") && $0.contains("AFP command block") })
        #expect(lines.contains { $0.hasPrefix("[com.codebutler.aftertalk.atp]") })

        let needles = Self.needles(Self.password) + Self.needles(Self.wrongPassword) + Self.needles(Self.volumePassword)
        let leaks = lines.filter { line in needles.contains { line.contains($0) } }
        #expect(leaks.isEmpty, "\(leaks.count) lines leak a password, e.g. \(leaks.prefix(3))")
    }
}

private extension String {
    func leftPadded() -> String { count == 1 ? "0" + self : self }
}
