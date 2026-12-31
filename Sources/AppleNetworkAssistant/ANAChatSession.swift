// ANAChatSession.swift
// AppleNetworkAssistant
//
// Authentic Apple Network Assistant 4.0 / Apple Remote Desktop 1.0–1.2 real-time two-way
// Text Chat wire codec (`0x0035` Admin→Client / `0x0036` Client→Admin) and `ANAChatSession` actor.
//
// Authoritative reverse-engineered specifications (`docs/reverse-engineering/01-ana-ard.md` §6.3):
// - ARD 1.2 Agent (`ARD Agent.app/Contents/MacOS/ARD Agent`, PPC Mach-O):
//   - `Handler_0x35 @ 0x0003b56c` (privilege check `naprivs & 0x80000001`, status rejections
//     `0x13`/`0x18`/`0x1E`/`0x20`, peer-address lock, `0x0000` RPC replies on open & `sub=2` close)
//   - `FUN_0000ec88 @ 0x0000ec88` (UI worker opening `DLOG 15160` / `0x3B38`
//     "Text Chat With Administrator", reading admin computer name `Str31` at `+0x22`,
//     300-tick / 5s keepalive `sub=4`, 1800-tick / 30s peer timeout, `sub=3` live Pascal `Str255`
//     line updates, `len==0 && byte[3]!=0xFF` Next Line commit, `len==0 && byte[3]==0xFF` clear)
// - ARD 1.2 Admin (`Remote Desktop.app/Contents/MacOS/Remote Desktop`, PPC Mach-O):
//   - `FUN_000639e0 @ 0x000639e0` (`0x0035 sub=1` 258-byte open with `Str31` user at `+0x02` and
//     `Str31` admin computer name at `+0x22`, `0x0036` handler registration, `sub=2` 2-byte RPC
//     close, `sub=3` `len+4`-byte live/commit/clear text frames, `sub=4` 2-byte keepalive)
// - Classic Mac OS 9 `Network Assistant Startup` v4.0.3:
//   - `DLOG 15160` / `DITL 15160` (`0x3B38`: "Text Chat With Administrator", "Next Line",
//     "Begin typing your message:", "Responses from “^0”:"), `PROC_1003.bin @ 0x35c4`.

public import Foundation
import AppleTalkCore
import Logging
import Utilities

// MARK: - Text Chat Wire Protocol Types (`0x0035` / `0x0036`)

/// Subcommand discriminator carried at payload byte `+0x00` of NetCommander Text Chat
/// datagrams (`0x0035` Admin→Client and `0x0036` Client→Admin; verified in `Remote Desktop`
/// `FUN_000639e0 @ 0x000639e0` and `ARD Agent` `Handler_0x35 @ 0x0003b56c`, `FUN_0000ec88 @ 0x0000ec88`).
public enum ANAChatSubcommand: UInt8, Sendable, Equatable, Hashable {
    /// Open / start a Text Chat session (`0x0035` Admin→Client, `258` B = `0x102`, RPC reply).
    case open = 1
    /// Close / end the active Text Chat session (`0x0035` / `0x0036`, `2` B, RPC reply on `0x0035`).
    case close = 2
    /// Live text line update, Next Line commit (`len=0, flag=0x00`), or backspace clear (`len=0, flag=0xFF`).
    case text = 3
    /// Periodic liveness keepalive (`2` B `[0x04, 0x00]`, sent every 5s / 300 ticks).
    case keepalive = 4
}

/// Decoded payload of a NetCommander Text Chat datagram (`0x0035` Admin→Client or `0x0036` Client→Admin).
///
/// Wire layouts verified directly from `Remote Desktop` `FUN_000639e0 @ 0x000639e0` and
/// `ARD Agent` `Handler_0x35 @ 0x0003b56c` / `FUN_0000ec88 @ 0x0000ec88`:
/// - **`open` (`sub=1`, `258` B = `0x102`, `0x0035` only):**
///   `+0x00`: `0x01`, `+0x01`: `0x00` (pad), `+0x02..+0x21`: MacRoman Pascal `Str31` admin user/owner
///   name, `+0x22..+0x41`: MacRoman Pascal `Str31` admin computer name (displayed in the workstation's
///   `Responses from “<name>”:` label), `+0x42..+0x101`: zero padding.
/// - **`close` (`sub=2`, `2` B):** `[0x02, 0x00]`.
/// - **`text` (`sub=3`, `len > 0`):** `[0x03, 0x00, len: UInt8, MacRoman(text)... (, 0x00)]`.
///   Admin (`FUN_000639e0`) sends `len + 4` bytes (trailing NUL); Agent (`FUN_0000ec88`) sends `len + 3`
///   bytes during idle typing polling and `len + 4` bytes on key events.
/// - **`nextLine` (`sub=3`, `4` B):** `[0x03, 0x00, 0x00, 0x00]` — peer pressed Return / Next Line,
///   committing the previously displayed live line into the transcript and clearing the live box.
/// - **`clearLine` (`sub=3`, `4` B):** `[0x03, 0x00, 0x00, 0xFF]` — peer backspaced the live input
///   box to empty; receiver clears the live display without committing a line.
/// - **`keepalive` (`sub=4`, `2` B):** `[0x04, 0x00]`.
public enum ANAChatPacket: Sendable, Equatable {
    /// Open Text Chat session (`0x0035`, `sub=1`, `258` B).
    case open(adminUserName: String, adminComputerName: String)
    /// Close Text Chat session (`sub=2`, `2` B).
    case close
    /// Live MacRoman text line update (`sub=3`, non-empty `1...255` bytes).
    case text(String)
    /// Commit currently displayed live line to transcript (`sub=3`, `len=0, flag=0x00`, `4` B).
    case nextLine
    /// Clear live typing buffer via backspace without committing (`sub=3`, `len=0, flag=0xFF`, `4` B).
    case clearLine
    /// Keepalive heartbeat (`sub=4`, `2` B).
    case keepalive

    /// The `ANAChatSubcommand` wire byte at offset `+0x00`.
    public var subcommand: ANAChatSubcommand {
        switch self {
        case .open: return .open
        case .close: return .close
        case .text, .nextLine, .clearLine: return .text
        case .keepalive: return .keepalive
        }
    }
}

extension ANAWireCodec {
    /// Encode an `ANAChatPacket` into its exact big-endian NetCommander payload bytes
    /// for opcode `0x0035` (Admin→Client) or `0x0036` (Client→Admin)
    /// (`Remote Desktop` `FUN_000639e0 @ 0x000639e0`, `ARD Agent` `FUN_0000ec88 @ 0x0000ec88`).
    ///
    /// - Note: Text strings are encoded in MacRoman and clamped to `255` bytes (`Str255`).
    ///   An empty `.text("")` is normalized to `.clearLine` (`[0x03, 0x00, 0x00, 0xFF]`) so it
    ///   never accidentally triggers a `nextLine` commit on the remote workstation.
    public static func encodeTextChat(_ packet: ANAChatPacket) -> Data {
        switch packet {
        case .open(let adminUserName, let adminComputerName):
            // Fixed 258-byte (`0x102`) struct matching `FUN_000639e0` (`local_a10`, size `0x102`).
            var out = Data(repeating: 0, count: ANAConstants.textChatOpenPacketSize)
            out[0] = ANAChatSubcommand.open.rawValue
            out[1] = 0x00 // 2-byte struct alignment pad
            // `+0x02..+0x21`: Admin user/owner name (MacRoman Pascal `Str31`).
            writePascalStr31(adminUserName, into: &out, at: 0x02)
            // `+0x22..+0x41`: Admin computer name (MacRoman Pascal `Str31`), read by
            // `ARD Agent` `FUN_0000ec88` (`payload + 0x22`) and displayed in
            // Classic Mac OS `DITL 15160` Item 7: `Responses from “^0”:`.
            writePascalStr31(adminComputerName, into: &out, at: 0x22)
            return out

        case .close:
            return Data([ANAChatSubcommand.close.rawValue, 0x00])

        case .text(let line):
            let encoded = Array(MacRomanCodec.encodeWithReplacement(line).prefix(ANAConstants.textChatMaxLineLength))
            guard !encoded.isEmpty else {
                // Empty text update uses the `0xFF` clear marker so the peer clears its live box
                // without committing a blank line (`FUN_000639e0` / `FUN_0000ec88`).
                return Data([ANAChatSubcommand.text.rawValue, 0x00, 0x00, 0xFF])
            }
            // Admin sends `len + 4` bytes (`[0x03, 0x00, len, bytes..., 0x00]`) matching
            // `FUN_000639e0`: `FUN_0000a488(0x35, addr, buf, local_a0e + 4, ...)`.
            var out = Data(capacity: encoded.count + 4)
            out.append(ANAChatSubcommand.text.rawValue)
            out.append(0x00)
            out.append(UInt8(encoded.count))
            out.append(contentsOf: encoded)
            out.append(0x00)
            return out

        case .nextLine:
            // `[0x03, 0x00, 0x00, 0x00]`: `len == 0` with `byte[3] != 0xFF` triggers transcript
            // commit + live-box clear on both `FUN_0000ec88` and `FUN_000639e0`.
            return Data([ANAChatSubcommand.text.rawValue, 0x00, 0x00, 0x00])

        case .clearLine:
            // `[0x03, 0x00, 0x00, 0xFF]`: `len == 0` with `byte[3] == 0xFF` clears the live box
            // without committing a line (`FUN_000639e0` item `0x0c` / `FUN_0000ec88` item `0x0d`).
            return Data([ANAChatSubcommand.text.rawValue, 0x00, 0x00, 0xFF])

        case .keepalive:
            return Data([ANAChatSubcommand.keepalive.rawValue, 0x00])
        }
    }

    /// Decode an opcode `0x0035` or `0x0036` Text Chat payload into an `ANAChatPacket`
    /// (`Remote Desktop` `FUN_000639e0`, `ARD Agent` `Handler_0x35` / `FUN_0000ec88`).
    ///
    /// Accepts both `len + 3`-byte (`ARD Agent` idle polling) and `len + 4`-byte (`Remote Desktop`
    /// / key-event) `sub=3` frames.
    public static func decodeTextChat(_ payload: Data) throws -> ANAChatPacket {
        guard payload.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: payload.count)
        }
        let b = payload.startIndex
        let rawSub = payload[b]
        guard let sub = ANAChatSubcommand(rawValue: rawSub) else {
            throw ANAWireError.invalidField("Unknown text chat subcommand 0x\(String(rawSub, radix: 16))")
        }

        switch sub {
        case .open:
            // Full packet is 258 bytes (`0x102`), with `Str31` user at `+0x02` and
            // `Str31` computer name at `+0x22`. Tolerate shorter packets gracefully.
            let userName = payload.count >= 0x22 ? readPascalStr31(payload, at: 0x02) : ""
            let computerName = payload.count >= 0x42 ? readPascalStr31(payload, at: 0x22) : ""
            return .open(adminUserName: userName, adminComputerName: computerName)

        case .close:
            return .close

        case .text:
            guard payload.count >= 3 else {
                throw ANAWireError.truncatedData(expected: 3, available: payload.count)
            }
            let len = Int(payload[b + 2])
            if len == 0 {
                // `len == 0`: inspect `byte[3]` to distinguish Next Line commit (`!= 0xFF`) from
                // backspace-to-empty clear (`== 0xFF`), matching `FUN_000639e0` and `FUN_0000ec88`.
                let flag: UInt8 = payload.count >= 4 ? payload[b + 3] : 0x00
                return flag == 0xFF ? .clearLine : .nextLine
            }
            guard 3 + len <= payload.count else {
                throw ANAWireError.truncatedData(expected: 3 + len, available: payload.count)
            }
            let textBytes = Data(payload[(b + 3)..<(b + 3 + len)])
            let text = MacRomanCodec.decode(textBytes) ?? ""
            return .text(text)

        case .keepalive:
            return .keepalive
        }
    }

    /// Split an arbitrary user message into MacRoman-safe lines each `<= 255` bytes (`Str255`)
    /// so every emitted `0x0035 sub=3` datagram obeys the Classic Mac Pascal string length limit.
    internal static func splitTextChatLines(_ text: String) -> [String] {
        // Normalize CRLF / CR / LF line endings into individual chat lines.
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [String] = []
        for rawLine in rawLines {
            let line = String(rawLine)
            if line.isEmpty {
                continue
            }
            let encoded = MacRomanCodec.encodeWithReplacement(line)
            if encoded.count <= ANAConstants.textChatMaxLineLength {
                result.append(line)
            } else {
                // Chunk by Character while keeping each MacRoman chunk <= 255 bytes.
                var chunk = ""
                var chunkByteCount = 0
                for ch in line {
                    let chBytes = MacRomanCodec.encodeWithReplacement(String(ch)).count
                    if chunkByteCount + chBytes > ANAConstants.textChatMaxLineLength, !chunk.isEmpty {
                        result.append(chunk)
                        chunk = String(ch)
                        chunkByteCount = chBytes
                    } else {
                        chunk.append(ch)
                        chunkByteCount += chBytes
                    }
                }
                if !chunk.isEmpty {
                    result.append(chunk)
                }
            }
        }
        return result
    }
}

// MARK: - Chat Domain Models

/// Participant role for a committed Text Chat message.
public enum ANAChatSender: String, Sendable, Equatable, Codable {
    /// Local administrator (AfterTalk).
    case local
    /// Remote Classic Mac OS / Mac OS X workstation user.
    case remote
    /// Local session lifecycle notice (opened, closed, timed out).
    case system
}

/// A single committed line in an ANA Text Chat transcript.
public struct ANAChatMessage: Sendable, Equatable, Identifiable, Codable {
    /// Strictly increasing per-session message sequence number.
    public let sequence: UInt64
    /// Participant who authored this line.
    public let sender: ANAChatSender
    /// Decoded message text (transmitted on the wire in MacRoman).
    public let text: String
    /// Local wall-clock timestamp when the message was sent or committed.
    public let timestamp: Date

    public var id: UInt64 { sequence }

    public init(
        sequence: UInt64,
        sender: ANAChatSender,
        text: String,
        timestamp: Date = Date()
    ) {
        self.sequence = sequence
        self.sender = sender
        self.text = text
        self.timestamp = timestamp
    }
}

/// Reason an `ANAChatSession` transitioned to `.closed`.
public enum ANAChatCloseReason: String, Sendable, Equatable, Codable {
    /// Closed locally via `ANAChatSession.close()` (sent `0x0035 sub=2`).
    case localClosed
    /// Closed by the remote workstation (received `0x0036 sub=2`).
    case remoteClosed
    /// Remote workstation stopped sending `0x0036` text/keepalive frames for the peer timeout window.
    case peerTimedOut
    /// Underlying `ANASession` disconnected or transport closed.
    case sessionDisconnected
}

/// Lifecycle state of an `ANAChatSession`.
public enum ANAChatState: String, Sendable, Equatable, Codable {
    /// Session not yet opened.
    case idle
    /// Chat dialog is open on the remote workstation and exchanging `0x0035`/`0x0036` datagrams.
    case active
    /// Chat session has ended cleanly or timed out.
    case closed
}

/// Asynchronous event emitted on `ANAChatSession.events` as the remote workstation types,
/// commits lines, sends keepalives, or terminates the chat.
public enum ANAChatEvent: Sendable, Equatable {
    /// The remote workstation acknowledged `0x0035 sub=1` and opened `Text Chat With Administrator`.
    case opened(workstationName: String, adminName: String)
    /// Real-time live line currently displayed in the remote user's typing box (`""` when cleared or committed).
    case peerTyping(String)
    /// A committed line from the remote user (emitted on `Next Line` / Return or flush on close).
    case message(ANAChatMessage)
    /// A `0x0036 sub=4` liveness keepalive was received from the remote workstation.
    case keepaliveReceived
    /// The chat session ended for the specified reason.
    case closed(ANAChatCloseReason)
}

// MARK: - Real-Time Two-Way Text Chat Session Actor

/// Pure-Swift actor managing an authentic Apple Network Assistant 4.0 / ARD 1.0–1.2
/// real-time two-way Text Chat session (`0x0035` Admin→Client / `0x0036` Client→Admin).
///
/// Protocol lifecycle (`Remote Desktop` `FUN_000639e0`, `ARD Agent` `Handler_0x35` & `FUN_0000ec88`):
/// 1. Open with `0x0035 sub=1` (`258` B, MacRoman `Str31` admin user at `+0x02` and admin computer
///    name at `+0x22`) awaiting the workstation's `0x0000` RPC status reply (`0x0000` OK, or
///    `0x13` no privileges, `0x18` screen sharing active, `0x1E` screen locked, `0x20` already in use).
/// 2. Exchange one-way `0x0035` / `0x0036` `sub=3` MacRoman live text updates (`len > 0`),
///    Next Line commits (`[0x03, 0x00, 0x00, 0x00]`), and backspace clears (`[0x03, 0x00, 0x00, 0xFF]`).
/// 3. Maintain liveness with `0x0035 sub=4` (`[0x04, 0x00]`) every 5 seconds (`300` ticks) so the
///    workstation's 30-second (`1800`-tick) inactivity watchdog never fires Alert `15165`, while also
///    touching the underlying `0x002C` session keepalive periodically so the 120s NetCommander
///    session never expires during long conversations.
/// 4. Close cleanly with `0x0035 sub=2` (`[0x02, 0x00]`, awaiting `0x0000` OK) so the workstation
///    dismisses `Text Chat With Administrator` and restores its previous frontmost application.
public actor ANAChatSession {
    /// Display name of the remote workstation.
    public nonisolated let workstationName: String
    /// Administrator computer name sent at `+0x22` of `0x0035 sub=1` (shown on Mac OS 9 as
    /// `Responses from “<adminName>”:`).
    public nonisolated let adminName: String
    /// Stream of incoming chat lifecycle, live-typing, message, and close events.
    public nonisolated let events: AsyncStream<ANAChatEvent>

    /// Current session lifecycle state (`.active` or `.closed`).
    public private(set) var state: ANAChatState = .active
    /// Chronological transcript of all committed local and remote messages.
    public private(set) var messages: [ANAChatMessage] = []
    /// Live text currently being typed by the remote workstation user (before pressing Next Line).
    public private(set) var peerLiveText: String = ""
    /// Current text displayed in the remote workstation's `Responses from ...` field.
    public private(set) var localLiveText: String = ""
    /// Reason the chat closed, if `state == .closed`.
    public private(set) var closeReason: ANAChatCloseReason?
    /// Total number of `0x0036 sub=4` keepalives received from the remote workstation.
    public private(set) var receivedKeepaliveCount: Int = 0
    /// Total number of `0x0035 sub=4` keepalives transmitted to the remote workstation.
    public private(set) var sentKeepaliveCount: Int = 0

    private let session: ANASession
    private let continuation: AsyncStream<ANAChatEvent>.Continuation
    private let incomingContinuation: AsyncStream<ANAChatPacket>.Continuation
    private let incomingStream: AsyncStream<ANAChatPacket>
    private let keepaliveInterval: Duration
    private let peerTimeout: Duration

    private var keepaliveTask: Task<Void, Never>?
    private var incomingTask: Task<Void, Never>?
    private var lastOutgoingActivity: ContinuousClock.Instant = .now
    private var lastPeerActivity: ContinuousClock.Instant = .now
    private var lastSessionKeepalive: ContinuousClock.Instant = .now
    private var nextMessageSequence: UInt64 = 1
    /// Tracks whether `localLiveText` has been displayed on the remote workstation and should be
    /// committed via `[0x03, 0x00, 0x00, 0x00]` before replacing it with a subsequent message line.
    private var hasDisplayedLocalLine: Bool = false
    /// Time between two packets of a message.
    ///
    /// Classic Mac / ARD `Handler_0x35` uses a 1-slot mailbox (`FUN_0000ec88`) that drops packets arriving before the
    /// UI thread wakes and consumes the previous datagram.
    private static let packetInterval = Duration.milliseconds(40)
    private var lastMessagePacket: ContinuousClock.Instant?
    /// Chat events and packets kept for a reader that falls behind. The workstation decides how many it sends.
    private static let maxBufferedEvents = 1024

    private static let logger = Logger(label: "com.codebutler.aftertalk.ana.chat")

    internal init(
        session: ANASession,
        workstationName: String,
        adminName: String,
        keepaliveInterval: Duration,
        peerTimeout: Duration
    ) {
        self.session = session
        self.workstationName = workstationName
        self.adminName = adminName
        self.keepaliveInterval = keepaliveInterval
        self.peerTimeout = peerTimeout
        let (stream, cont) = AsyncStream.makeStream(
            of: ANAChatEvent.self,
            bufferingPolicy: .bufferingNewest(Self.maxBufferedEvents)
        )
        self.events = stream
        self.continuation = cont
        let (inStream, inCont) = AsyncStream.makeStream(
            of: ANAChatPacket.self,
            bufferingPolicy: .bufferingNewest(Self.maxBufferedEvents)
        )
        self.incomingStream = inStream
        self.incomingContinuation = inCont
    }

    deinit {
        keepaliveTask?.cancel()
        incomingTask?.cancel()
        incomingContinuation.finish()
        continuation.finish()
    }

    /// Enqueue a decoded incoming `0x0036` packet in strict FIFO wire arrival order without
    /// spawning unordered per-packet tasks (prevents `nextLine` from racing ahead of `text`).
    internal nonisolated func enqueueIncomingPacket(_ packet: ANAChatPacket) {
        incomingContinuation.yield(packet)
    }

    /// Emit `.opened` and launch the FIFO incoming processor + periodic `sub=4` keepalive loop.
    internal func activate() {
        guard state == .active else { return }
        lastOutgoingActivity = .now
        lastPeerActivity = .now
        lastSessionKeepalive = .now
        continuation.yield(.opened(workstationName: workstationName, adminName: adminName))
        let inStream = self.incomingStream
        incomingTask = Task { [weak self] in
            for await packet in inStream {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                await self.handleIncomingPacket(packet)
            }
        }
        startKeepaliveLoop()
    }

    // MARK: - Sending Messages, Live Drafts & Keepalives (`0x0035`)

    /// Send one or more complete text lines to the remote workstation (`0x0035 sub=3`).
    ///
    /// To interoperate cleanly with **both** Classic Mac OS 9 (`Network Assistant Startup` v4.0.3
    /// `DITL 15160`, whose single-line `Responses from ...` field displays only the active live line)
    /// and Mac OS X (`ARD Agent` 1.2 `FUN_0000ec88`, which archives the active line into a scrolling
    /// transcript upon receiving `[0x03, 0x00, 0x00, 0x00]`):
    /// - If a prior line is already displayed on the workstation, a `Next Line` commit packet
    ///   (`[0x03, 0x00, 0x00, 0x00]`) is sent first so ARD 1.2 archives it cleanly.
    /// - Then the new line is sent as `sub=3` MacRoman text, remaining visibly displayed in the
    ///   workstation's `Responses from ...` field until the next line is sent or the chat closes.
    ///
    /// Multi-line strings and strings longer than 255 MacRoman bytes are split automatically.
    @discardableResult
    public func sendMessage(_ text: String) async throws -> [ANAChatMessage] {
        guard state == .active else {
            throw ANAClientError.sessionClosed
        }
        let lines = ANAWireCodec.splitTextChatLines(text)
        guard !lines.isEmpty else { return [] }

        var sent: [ANAChatMessage] = []
        for line in lines {
            if hasDisplayedLocalLine {
                // Commit the previous line on ARD 1.2 before replacing the live box.
                try await sendPacedPacket(.nextLine)
                hasDisplayedLocalLine = false
            }
            try await sendPacedPacket(.text(line))
            localLiveText = line
            hasDisplayedLocalLine = true

            let msg = ANAChatMessage(
                sequence: allocateSequence(),
                sender: .local,
                text: line,
                timestamp: Date()
            )
            messages.append(msg)
            sent.append(msg)
        }
        return sent
    }

    /// Mirror live in-progress typing directly into the remote workstation's `Responses from ...`
    /// box (`0x0035 sub=3`), matching official ANA 4.0 real-time character-by-character chat.
    ///
    /// Passing an empty string emits `.clearLine` (`[0x03, 0x00, 0x00, 0xFF]`) so the remote
    /// workstation clears the box without committing a blank line.
    public func updateLocalDraft(_ text: String) async throws {
        guard state == .active else {
            throw ANAClientError.sessionClosed
        }
        let encoded = MacRomanCodec.encodeWithReplacement(text)
        let clamped = encoded.count <= ANAConstants.textChatMaxLineLength
            ? text
            : (MacRomanCodec.decode(Data(encoded.prefix(ANAConstants.textChatMaxLineLength))) ?? "")

        if clamped.isEmpty {
            try await sendPacket(.clearLine)
            localLiveText = ""
            hasDisplayedLocalLine = false
        } else {
            try await sendPacket(.text(clamped))
            localLiveText = clamped
            hasDisplayedLocalLine = true
        }
    }

    /// Explicitly send a `Next Line` commit frame (`0x0035 sub=3`, `[0x03, 0x00, 0x00, 0x00]`),
    /// recording any non-empty `localLiveText` into `messages` and clearing the live box.
    @discardableResult
    public func commitLocalLine() async throws -> ANAChatMessage? {
        guard state == .active else {
            throw ANAClientError.sessionClosed
        }
        try await sendPacket(.nextLine)
        let committedText = localLiveText
        localLiveText = ""
        hasDisplayedLocalLine = false
        guard !committedText.isEmpty else { return nil }
        let msg = ANAChatMessage(
            sequence: allocateSequence(),
            sender: .local,
            text: committedText,
            timestamp: Date()
        )
        messages.append(msg)
        return msg
    }

    /// Manually transmit a `0x0035 sub=4` (`[0x04, 0x00]`) keepalive frame to refresh the remote
    /// workstation's 30-second (`1800`-tick) Text Chat watchdog.
    public func sendKeepalive() async throws {
        guard state == .active else {
            throw ANAClientError.sessionClosed
        }
        try await sendPacket(.keepalive)
        sentKeepaliveCount += 1
    }

    /// Gracefully end the Text Chat session by sending `0x0035 sub=2` (`[0x02, 0x00]`) and
    /// awaiting the workstation's `0x0000` status acknowledgement so it immediately closes
    /// `Text Chat With Administrator`. Safe to call multiple times (idempotent).
    public func close() async {
        guard state == .active else { return }
        // Transition state & stop keepalive loop immediately so no further `sub=3`/`sub=4`
        // datagrams race with `sub=2`, BUT transmit `0x0035 sub=2` BEFORE finishing `events`
        // so callers awaiting `for await event in chat.events` cannot call `session.disconnect()`
        // (`0x7D02` logout) before the workstation receives `0x0035 sub=2`!
        state = .closed
        closeReason = .localClosed
        keepaliveTask?.cancel()
        keepaliveTask = nil
        flushPendingPeerDraftIfNeeded()

        // `Handler_0x35` replies with a 2-byte `0x0000` OK status on `sub=2` (`*param_3 == 2`).
        let payload = ANAWireCodec.encodeTextChat(.close)
        _ = try? await session.sendStatusRPC(handlerID: ANAOpcodes.textChatAdmin, payload: payload)

        await session.clearActiveChatSession(ifMatches: self)
        incomingTask?.cancel()
        incomingTask = nil
        incomingContinuation.finish()
        continuation.yield(.closed(.localClosed))
        continuation.finish()
    }

    // MARK: - Incoming `0x0036` Dispatch & Lifecycle Handlers

    /// Process a decoded incoming `0x0036` (Client→Admin) Text Chat packet from `ANASession`.
    internal func handleIncomingPacket(_ packet: ANAChatPacket) async {
        guard state == .active else { return }
        lastPeerActivity = .now

        switch packet {
        case .text(let line):
            peerLiveText = line
            continuation.yield(.peerTyping(line))

        case .nextLine:
            // Peer pressed Return / Next Line (`[0x03, 0x00, 0x00, 0x00]`): commit current live
            // line to the transcript and clear `peerLiveText`.
            let committed = peerLiveText
            peerLiveText = ""
            continuation.yield(.peerTyping(""))
            if !committed.isEmpty {
                let msg = ANAChatMessage(
                    sequence: allocateSequence(),
                    sender: .remote,
                    text: committed,
                    timestamp: Date()
                )
                messages.append(msg)
                continuation.yield(.message(msg))
            }

        case .clearLine:
            // Peer backspaced input box to empty (`[0x03, 0x00, 0x00, 0xFF]`): clear without commit.
            peerLiveText = ""
            continuation.yield(.peerTyping(""))

        case .keepalive:
            receivedKeepaliveCount += 1
            continuation.yield(.keepaliveReceived)

        case .close:
            flushPendingPeerDraftIfNeeded()
            transitionToClosed(reason: .remoteClosed)
            await session.clearActiveChatSession(ifMatches: self)

        case .open:
            // `sub=1` is Admin→Client only; ignore if echoed unexpectedly on `0x0036`.
            break
        }
    }

    /// Called by `ANASession` when the underlying transport closes or `disconnect()` runs.
    internal func handleSessionDisconnected() {
        guard state == .active else { return }
        flushPendingPeerDraftIfNeeded()
        transitionToClosed(reason: .sessionDisconnected)
    }

    // MARK: - Private Keepalive & State Helpers

    /// Sends a packet of a message, at least ``packetInterval`` after the one before.
    private func sendPacedPacket(_ packet: ANAChatPacket) async throws {
        if let last = lastMessagePacket {
            try? await Task.sleep(until: last + Self.packetInterval, clock: .continuous)
        }
        lastMessagePacket = .now
        try await sendPacket(packet)
    }

    private func sendPacket(_ packet: ANAChatPacket) async throws {
        let payload = ANAWireCodec.encodeTextChat(packet)
        try await session.sendOneWayDatagram(
            ANADatagram(handlerID: ANAOpcodes.textChatAdmin, payload: payload)
        )
        lastOutgoingActivity = .now
    }

    private func startKeepaliveLoop() {
        keepaliveTask?.cancel()
        // Poll at half the keepalive interval (clamped cleanly) so we emit `sub=4` right on time
        // and detect peer timeouts promptly even in short-timeout unit tests.
        let pollStep = keepaliveInterval / 2
        let minimumPoll: Duration = .milliseconds(25)
        let effectivePoll = pollStep < minimumPoll ? minimumPoll : pollStep

        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: effectivePoll)
                guard !Task.isCancelled else { return }
                guard let self else { return }
                let shouldContinue = await self.runWatchdogTick()
                if !shouldContinue { return }
            }
        }
    }

    private func runWatchdogTick() async -> Bool {
        guard state == .active else { return false }
        let now = ContinuousClock.now

        // 1. Check peer inactivity timeout (`0x708` = 1800 ticks = 30s on real ANA/ARD).
        if peerTimeout > .zero && (now - lastPeerActivity) >= peerTimeout {
            Self.logger.warning("ANA Text Chat peer '\(workstationName)' timed out after \(peerTimeout)")
            flushPendingPeerDraftIfNeeded()
            transitionToClosed(reason: .peerTimedOut)
            await session.clearActiveChatSession(ifMatches: self)
            return false
        }

        // 2. Send `0x0035 sub=4` keepalive if idle for >= keepaliveInterval (300 ticks = 5s).
        if keepaliveInterval > .zero && (now - lastOutgoingActivity) >= keepaliveInterval {
            do {
                try await sendPacket(.keepalive)
                sentKeepaliveCount += 1
            } catch {
                Self.logger.debug("ANA Text Chat keepalive send failed: \(error)")
                flushPendingPeerDraftIfNeeded()
                transitionToClosed(reason: .sessionDisconnected)
                await session.clearActiveChatSession(ifMatches: self)
                return false
            }
        }

        // 3. Refresh the outer NetCommander 120s session idle timer (`0x002C`) every 60 seconds.
        if (now - lastSessionKeepalive) >= .seconds(60) {
            try? await session.sendKeepalive()
            lastSessionKeepalive = now
        }

        return true
    }

    private func flushPendingPeerDraftIfNeeded() {
        guard !peerLiveText.isEmpty else { return }
        let committed = peerLiveText
        peerLiveText = ""
        continuation.yield(.peerTyping(""))
        let msg = ANAChatMessage(
            sequence: allocateSequence(),
            sender: .remote,
            text: committed,
            timestamp: Date()
        )
        messages.append(msg)
        continuation.yield(.message(msg))
    }

    private func transitionToClosed(reason: ANAChatCloseReason) {
        state = .closed
        closeReason = reason
        keepaliveTask?.cancel()
        keepaliveTask = nil
        incomingTask?.cancel()
        incomingTask = nil
        incomingContinuation.finish()
        continuation.yield(.closed(reason))
        continuation.finish()
    }

    private func allocateSequence() -> UInt64 {
        let seq = nextMessageSequence
        nextMessageSequence &+= 1
        return seq
    }
}

// MARK: - ANASession Text Chat Entry Point

extension ANASession {
    /// Open a real-time two-way Text Chat session (`0x0035` / `0x0036`) on this authenticated
    /// workstation session (`Remote Desktop` `FUN_000639e0`, `ARD Agent` `Handler_0x35` / `FUN_0000ec88`).
    ///
    /// Sends the 258-byte `0x0035 sub=1` open packet carrying `adminUserName` (`+0x02`) and
    /// `adminName` (`+0x22`), awaits the workstation's `0x0000` status acknowledgement, and
    /// opens the authentic `Text Chat With Administrator` dialog on Mac OS 8.1–9.2.2 / Mac OS X.
    ///
    /// - Parameters:
    ///   - adminName: Administrator computer name displayed on the workstation (`Responses from “<adminName>”:`,
    ///     clamped to 31 MacRoman bytes).
    ///   - adminUserName: Optional administrator owner/user name encoded at `+0x02` (`Str31`).
    ///   - keepaliveInterval: Interval between automatic `0x0035 sub=4` keepalives (default: `5` s / `300` ticks).
    ///   - peerTimeout: Maximum silence from the workstation before closing with `.peerTimedOut`
    ///     (default: `30` s / `1800` ticks). Pass `.zero` to disable automatic peer timeout.
    /// - Throws: `ANAClientError.remoteError` if the workstation rejects the chat (`0x13` no privileges,
    ///   `0x18` screen sharing active, `0x1E` screen locked, `0x20` already in use).
    public func startTextChat(
        adminName: String = "AfterTalk",
        adminUserName: String = "",
        keepaliveInterval: Duration = ANAConstants.textChatKeepaliveInterval,
        peerTimeout: Duration = ANAConstants.textChatPeerTimeout
    ) async throws -> ANAChatSession {
        guard !isClosed, !isDisconnecting else { throw ANAClientError.sessionClosed }
        guard activeChatSession == nil, !isStartingChat else {
            throw ANAClientError.remoteError(.inUse, "Text Chat is already active on this session")
        }
        isStartingChat = true
        defer { isStartingChat = false }

        let openPayload = ANAWireCodec.encodeTextChat(
            .open(adminUserName: adminUserName, adminComputerName: adminName)
        )
        _ = try await sendStatusRPC(handlerID: ANAOpcodes.textChatAdmin, payload: openPayload)

        guard !isClosed, !isDisconnecting, activeChatSession == nil else {
            throw ANAClientError.sessionClosed
        }

        let chat = ANAChatSession(
            session: self,
            workstationName: endpoint.name,
            adminName: adminName,
            keepaliveInterval: keepaliveInterval,
            peerTimeout: peerTimeout
        )
        activeChatSession = chat

        // Classic Mac OS (`Network Assistant Startup` v4.0.3 `PROC_1003`) & ARD 1.2 (`Handler_0x35`)
        // send `0x0000` OK from the network interrupt handler immediately, then take ~60–150ms for
        // the foreground UI thread to open `DLOG 15160` and clear the 1-slot `Handler_0x35` mailbox.
        // Wait briefly BEFORE starting the peer-timeout clock so an immediate `sendMessage(...)`
        // right after `startTextChat()` is never dropped by the busy mailbox and short peer timeouts
        // never expire during dialog startup.
        try? await Task.sleep(for: .milliseconds(200))
        guard !isClosed, !isDisconnecting, activeChatSession === chat else {
            await chat.handleSessionDisconnected()
            throw ANAClientError.sessionClosed
        }
        await chat.activate()
        return chat
    }
}
