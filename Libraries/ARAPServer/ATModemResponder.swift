// ATModemResponder.swift
// ARAPServer
//
// Pure-Swift, WASI-safe Hayes AT modem command responder & physical modem
// answerer state machine for ARAP serial and TCP (WiModem232 / emulator) links.
//
// Zero regular expressions: all AT command lines and modem result codes are
// tokenized with explicit byte/character state machines per ITU-T V.250
// ("Serial asynchronous automatic dialling and control") and classic Hayes
// Smartmodem conventions used by Apple Remote Access CCL scripts.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - AT Modem Mode & Events

/// Operating mode of `ATModemResponder` before the link transitions to binary MNP4/ARAP.
public enum ATModemMode: String, Codable, CaseIterable, Sendable {
    /// Emulate a local Hayes modem for direct null-modem cables, WiModem232, and
    /// Classic Mac emulators (SheepShaver / Basilisk II / Mini vMac / QEMU):
    /// answers `ATZ`, `ATE0`, `ATS0=1`, `ATDT...` → `CONNECT <baud>`, and also
    /// auto-detects raw `SYN DLE STX` MNP4 frames if the Mac uses a Direct Connect CCL.
    case nullModemEmulator
    /// Control a real physical Hayes/V.34/V.90 modem attached to a serial port:
    /// sends init string (`ATZ` / `ATE0V1`), waits for `RING`, answers with `ATA`,
    /// and enters binary MNP4/ARAP upon receiving `CONNECT`.
    case physicalModemAnswer
    /// Bypass AT modem handling entirely and expect raw MNP4 frames immediately.
    case directRawMNP4
}

/// Output produced by feeding incoming serial bytes into `ATModemResponder`.
public struct ATModemStepResult: Equatable, Sendable {
    /// ASCII bytes to write back to the serial port / TCP socket (echo, `OK`, `CONNECT`, `ATA`).
    public var bytesToSend: Data
    /// `true` on the transition where carrier is established and binary MNP4 framing begins.
    public var enteredDataMode: Bool
    /// Negotiated or advertised DCE speed in bits/sec when entering data mode (if known).
    public var connectSpeed: UInt32?
    /// Any trailing binary bytes (e.g., an immediate `SYN DLE STX` MNP4 frame) that belong
    /// to the MNP4 framer after entering `.onlineData`.
    public var trailingDataBytes: Data
    /// `true` if a physical modem reported `NO CARRIER` / hangup after being online.
    public var carrierLost: Bool

    public init(
        bytesToSend: Data = Data(),
        enteredDataMode: Bool = false,
        connectSpeed: UInt32? = nil,
        trailingDataBytes: Data = Data(),
        carrierLost: Bool = false
    ) {
        self.bytesToSend = bytesToSend
        self.enteredDataMode = enteredDataMode
        self.connectSpeed = connectSpeed
        self.trailingDataBytes = trailingDataBytes
        self.carrierLost = carrierLost
    }
}

// MARK: - AT Modem Responder State Machine (ITU-T V.250)

/// Pure-Swift finite-state machine implementing both:
/// 1. **Null-Modem / Virtual Modem Emulator** (`ATModemMode.nullModemEmulator`):
///    Parses Hayes `AT` command lines (ITU-T V.250 §5.2–§6.3) sent by Apple Remote Access
///    CCL scripts (`ATZ`, `ATE0`/`ATE1`, `ATQ0`/`ATQ1`, `ATV0`/`ATV1`, `ATS0=n`, `AT&F`,
///    `AT&C1`, `AT&D2`, `ATM0`, `ATX4`, `ATDT<digits>` / `ATDP<digits>` / `ATA` / `ATH`)
///    without regexes, plus auto-detection of raw MNP4 `SYN DLE STX` for direct-connect CCLs.
/// 2. **Physical Modem Answerer** (`ATModemMode.physicalModemAnswer`):
///    Initializes an external Hayes modem, answers incoming `RING` indications with `ATA\r`,
///    and transitions to `.onlineData` upon receiving `CONNECT [speed]`.
public struct ATModemResponder: Sendable {
    /// Internal modem link state per ITU-T V.250 §5.1 ("Command state vs Online data state").
    public enum State: Equatable, Sendable {
        /// Accepting ASCII `AT` commands (null-modem) or awaiting `RING` (physical modem).
        case command
        /// Physical modem has received `RING`, sent `ATA`, and is awaiting `CONNECT`.
        case answering
        /// Carrier established; bytes pass transparently to the MNP4/ARAP layer.
        case onlineData
    }

    public let mode: ATModemMode
    /// Advertised DTE/DCE connect speed used in emulated `CONNECT <baud>` result codes.
    public let advertisedBaudRate: UInt32
    /// Init command transmitted when starting in `.physicalModemAnswer` mode (default `"ATZ\r"`).
    public let physicalInitCommand: String

    public private(set) var state: State
    /// ITU-T V.250 §6.2.4 `E` parameter: echo incoming command characters (`true` = `ATE1`).
    public private(set) var echoEnabled: Bool = true
    /// ITU-T V.250 §6.2.5 `Q` parameter: suppress result codes when `true` (`ATQ1`).
    public private(set) var quietMode: Bool = false
    /// ITU-T V.250 §6.2.6 `V` parameter: verbose text result codes (`true` = `ATV1`, `false` = numeric `ATV0`).
    public private(set) var verboseResponses: Bool = true
    /// ITU-T V.250 `S0` register: auto-answer ring count (`0` = manual answer).
    public private(set) var s0AutoAnswerRings: UInt8 = 0
    /// Last dialed number captured from `ATD`/`ATDT`/`ATDP` (for diagnostics).
    public private(set) var lastDialedNumber: String?

    /// Line accumulator for incoming ASCII command/response bytes (bounded to 256 bytes).
    private var lineBuffer: [UInt8] = []
    /// Tracks consecutive `SYN` / `DLE` prefix bytes for raw MNP4 auto-detection.
    private var mnpDetectBytes: [UInt8] = []
    /// Maximum buffered AT line length (ITU-T V.250 §5.2.4 specifies >= 40 chars; 256 is generous).
    private static let maxLineLength = 256

    public init(
        mode: ATModemMode = .nullModemEmulator,
        advertisedBaudRate: UInt32 = 57_600,
        physicalInitCommand: String = "ATZ\r"
    ) {
        self.mode = mode
        self.advertisedBaudRate = advertisedBaudRate
        self.physicalInitCommand = physicalInitCommand
        self.state = (mode == .directRawMNP4) ? .onlineData : .command
    }

    /// Initial bytes that should be written to the serial port immediately upon opening
    /// (non-empty only in `.physicalModemAnswer` mode to initialize the attached modem).
    public func initialOutboundBytes() -> Data {
        guard mode == .physicalModemAnswer, !physicalInitCommand.isEmpty else {
            return Data()
        }
        return Data(physicalInitCommand.utf8)
    }

    /// Reset the responder back to command/idle state after a call disconnects.
    public mutating func resetForNextCall() {
        lineBuffer.removeAll(keepingCapacity: true)
        mnpDetectBytes.removeAll(keepingCapacity: true)
        state = (mode == .directRawMNP4) ? .onlineData : .command
    }

    /// Feed incoming serial/TCP bytes into the AT modem state machine.
    public mutating func feed(_ data: Data) -> ATModemStepResult {
        var result = ATModemStepResult()
        guard !data.isEmpty else { return result }

        // Already online: pass all bytes straight through to MNP4 without inspecting them.
        if state == .onlineData {
            result.trailingDataBytes = data
            return result
        }

        let bytes = Array(data)
        var i = 0
        while i < bytes.count {
            if state == .onlineData {
                // Hand remaining bytes of this chunk directly to MNP4.
                result.trailingDataBytes.append(contentsOf: bytes[i...])
                break
            }

            let b = bytes[i]
            i += 1

            switch mode {
            case .directRawMNP4:
                state = .onlineData
                result.enteredDataMode = true
                result.connectSpeed = advertisedBaudRate
                result.trailingDataBytes.append(b)

            case .nullModemEmulator:
                // Auto-detect raw MNP4 `SYN DLE STX` (0x16 0x10 0x02) when a Classic Mac
                // uses a Direct Connect CCL script that skips AT commands entirely.
                if lineBuffer.isEmpty && tryAutoDetectMNP4(byte: b, result: &result) {
                    continue
                }
                processNullModemByte(b, result: &result)

            case .physicalModemAnswer:
                processPhysicalModemByte(b, result: &result)
            }
        }
        return result
    }

    // MARK: - Raw MNP4 Auto-Detection

    /// Detect the 3-byte MNP4 async header `SYN (0x16) DLE (0x10) STX (0x02)` at the
    /// start of a stream so direct null-modem ARA clients connect without needing `ATDT`.
    private mutating func tryAutoDetectMNP4(byte: UInt8, result: inout ATModemStepResult) -> Bool {
        if mnpDetectBytes.isEmpty {
            if byte == MNP4Constants.syn {
                mnpDetectBytes = [byte]
                return true
            }
            return false
        }

        if mnpDetectBytes.count == 1 {
            if byte == MNP4Constants.dle {
                mnpDetectBytes.append(byte)
                return true
            } else if byte == MNP4Constants.syn {
                // Extra leading SYN sync byte.
                return true
            } else {
                mnpDetectBytes.removeAll(keepingCapacity: true)
                return false
            }
        }

        if mnpDetectBytes.count == 2 {
            if byte == MNP4Constants.stx {
                // Confirmed raw MNP4 frame start: switch immediately to onlineData and
                // replay SYN DLE STX into trailingDataBytes for the MNP4AsyncFramer.
                mnpDetectBytes.removeAll(keepingCapacity: true)
                state = .onlineData
                result.enteredDataMode = true
                result.connectSpeed = advertisedBaudRate
                result.trailingDataBytes.append(contentsOf: [
                    MNP4Constants.syn,
                    MNP4Constants.dle,
                    MNP4Constants.stx,
                ])
                return true
            } else {
                mnpDetectBytes.removeAll(keepingCapacity: true)
                return false
            }
        }

        mnpDetectBytes.removeAll(keepingCapacity: true)
        return false
    }

    // MARK: - Null-Modem AT Command Parser (ITU-T V.250 §5.2–§6.3)

    /// Accumulate one command byte, echoing if `ATE1` is active, and execute the command
    /// line on `CR` (`0x0D`) per ITU-T V.250 §5.2.1.
    private mutating func processNullModemByte(_ byte: UInt8, result: inout ATModemStepResult) {
        // Ignore leading LF (0x0A) left over from CRLF pairs.
        if byte == 0x0A && lineBuffer.isEmpty {
            return
        }

        // Handle Backspace (0x08) / DEL (0x7F) per ITU-T V.250 S5 register convention.
        if byte == 0x08 || byte == 0x7F {
            if !lineBuffer.isEmpty {
                lineBuffer.removeLast()
                if echoEnabled {
                    result.bytesToSend.append(contentsOf: [0x08, 0x20, 0x08])
                }
            }
            return
        }

        if echoEnabled {
            result.bytesToSend.append(byte)
        }

        if byte == 0x0D {
            // CR terminates an AT command line (V.250 §5.2.1).
            let rawLine = String(decoding: lineBuffer, as: UTF8.self)
            lineBuffer.removeAll(keepingCapacity: true)
            executeATCommandLine(rawLine, result: &result)
            return
        }

        if lineBuffer.count < Self.maxLineLength {
            lineBuffer.append(byte)
        }
    }

    /// Parse and execute a single Hayes `AT...` command line using a deterministic
    /// character scanner (ITU-T V.250 §5.2.2–§5.4; zero regular expressions).
    private mutating func executeATCommandLine(_ rawLine: String, result: inout ATModemStepResult) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let chars = Array(trimmed.uppercased())
        // V.250 §5.2.2: Command lines begin with "AT" (or "A/" repeat, handled as OK).
        if chars.count == 2 && chars[0] == "A" && chars[1] == "/" {
            appendResultCode(.ok, to: &result.bytesToSend)
            return
        }
        guard chars.count >= 2, chars[0] == "A", chars[1] == "T" else {
            appendResultCode(.error, to: &result.bytesToSend)
            return
        }

        var idx = 2
        var shouldConnect = false

        while idx < chars.count {
            let ch = chars[idx]
            if ch == " " || ch == "\t" || ch == ";" {
                idx += 1
                continue
            }

            switch ch {
            case "D":
                // Dial command (ATD / ATDT / ATDP): rest of line is dial string (V.250 §6.3.1).
                idx += 1
                if idx < chars.count && (chars[idx] == "T" || chars[idx] == "P") {
                    idx += 1
                }
                let dialString = String(chars[idx...]).trimmingCharacters(in: .whitespaces)
                lastDialedNumber = dialString
                shouldConnect = true
                idx = chars.count

            case "A":
                // Answer command (ATA, V.250 §6.3.5).
                idx += 1
                shouldConnect = true
                idx = chars.count

            case "H":
                // Hook control (ATH / ATH0 = on-hook / hangup, V.250 §6.3.6).
                idx += 1
                _ = consumeDigits(chars, from: &idx)
                state = .command

            case "Z":
                // Reset to default profile (ATZ / ATZ0, V.250 §6.1.1).
                idx += 1
                _ = consumeDigits(chars, from: &idx)
                echoEnabled = true
                quietMode = false
                verboseResponses = true
                s0AutoAnswerRings = 0

            case "E":
                // Command echo (ATE0 = off, ATE1 = on, V.250 §6.2.4).
                idx += 1
                let val = consumeDigits(chars, from: &idx) ?? 0
                echoEnabled = (val != 0)

            case "Q":
                // Result code suppression (ATQ0 = send, ATQ1 = quiet, V.250 §6.2.5).
                idx += 1
                let val = consumeDigits(chars, from: &idx) ?? 0
                quietMode = (val != 0)

            case "V":
                // DCE response format (ATV0 = numeric, ATV1 = verbose, V.250 §6.2.6).
                idx += 1
                let val = consumeDigits(chars, from: &idx) ?? 0
                verboseResponses = (val != 0)

            case "S":
                // S-parameter register assignment or query (ATS0=1, ATS7=60, ATS0?, V.250 §5.3.2).
                idx += 1
                let regNum = consumeDigits(chars, from: &idx)
                if idx < chars.count && chars[idx] == "=" {
                    idx += 1
                    let regVal = consumeDigits(chars, from: &idx) ?? 0
                    if regNum == 0 {
                        s0AutoAnswerRings = UInt8(clamping: regVal)
                    }
                } else if idx < chars.count && chars[idx] == "?" {
                    idx += 1
                    let value = (regNum == 0) ? Int(s0AutoAnswerRings) : 0
                    let formatted = String(format: "%03d", value)
                    result.bytesToSend.append(contentsOf: "\r\n\(formatted)\r\n".utf8)
                }

            case "&", "\\", "%", "-":
                // Extended Hayes/V.250 commands (&F, &C1, &D2, &K3, \N3, %C0, etc.):
                // consume one letter + optional numeric parameter.
                idx += 1
                if idx < chars.count && chars[idx].isLetter {
                    idx += 1
                    _ = consumeDigits(chars, from: &idx)
                }

            case "+":
                // ITU-T V.250 §5.4 extended syntax (+MS=..., +FCLASS=0, etc.):
                // consume up to next semicolon or end of line.
                while idx < chars.count && chars[idx] != ";" {
                    idx += 1
                }

            case "M", "L", "X", "I", "O", "W", "B", "N", "P", "T":
                // Standard single-letter Hayes parameters (speaker, volume, extended result codes, etc.).
                idx += 1
                _ = consumeDigits(chars, from: &idx)

            default:
                // Unknown token: fail cleanly with ERROR per V.250 §5.7.1.
                appendResultCode(.error, to: &result.bytesToSend)
                return
            }
        }

        if shouldConnect {
            appendResultCode(.connect(advertisedBaudRate), to: &result.bytesToSend)
            state = .onlineData
            result.enteredDataMode = true
            result.connectSpeed = advertisedBaudRate
        } else {
            appendResultCode(.ok, to: &result.bytesToSend)
        }
    }

    // MARK: - Physical Modem Response Scanner

    /// Parse result lines emitted by an attached real modem (`RING`, `CONNECT 57600`,
    /// `NO CARRIER`, `OK`, `ERROR`) using exact ASCII token matching.
    private mutating func processPhysicalModemByte(_ byte: UInt8, result: inout ATModemStepResult) {
        if byte == 0x0D || byte == 0x0A {
            guard !lineBuffer.isEmpty else { return }
            let line = String(decoding: lineBuffer, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lineBuffer.removeAll(keepingCapacity: true)
            handlePhysicalModemLine(line, result: &result)
            return
        }
        if lineBuffer.count < Self.maxLineLength {
            lineBuffer.append(byte)
        }
    }

    /// Evaluate one line received from a physical DCE modem (ITU-T V.250 Table 1).
    private mutating func handlePhysicalModemLine(_ line: String, result: inout ATModemStepResult) {
        guard !line.isEmpty else { return }
        let upper = line.uppercased()

        if upper == "RING" || upper == "2" {
            // Incoming telephone ring: command modem to go off-hook and answer (`ATA\r`).
            if state == .command {
                state = .answering
                result.bytesToSend.append(contentsOf: "ATA\r".utf8)
            }
            return
        }

        if upper == "CONNECT" || upper.hasPrefix("CONNECT ") || upper.hasPrefix("CONNECT/") {
            // Carrier negotiated (e.g. "CONNECT 57600" or "CONNECT 33600/ARQ/V34/LAPM").
            let parsedSpeed = parseConnectSpeed(from: upper) ?? advertisedBaudRate
            state = .onlineData
            result.enteredDataMode = true
            result.connectSpeed = parsedSpeed
            return
        }

        if upper == "NO CARRIER" || upper == "BUSY" || upper == "NO DIALTONE" || upper == "ERROR" {
            let wasAnswering = (state == .answering)
            state = .command
            if wasAnswering {
                result.carrierLost = true
            }
        }
    }

    /// Extract the first decimal baud-rate integer following `"CONNECT"` (e.g. `57600`
    /// from `"CONNECT 57600/ARQ"`), without using regular expressions.
    private func parseConnectSpeed(from upperLine: String) -> UInt32? {
        let chars = Array(upperLine)
        var idx = "CONNECT".count
        while idx < chars.count && (chars[idx] == " " || chars[idx] == "/" || chars[idx] == "\t") {
            idx += 1
        }
        var digits = ""
        while idx < chars.count && chars[idx].isNumber {
            digits.append(chars[idx])
            idx += 1
        }
        guard !digits.isEmpty, let speed = UInt32(digits), speed > 0 else {
            return nil
        }
        return speed
    }

    /// Consume zero or more consecutive ASCII decimal digits starting at `idx`.
    private func consumeDigits(_ chars: [Character], from idx: inout Int) -> Int? {
        let start = idx
        var value = 0
        while idx < chars.count, let d = chars[idx].wholeNumberValue {
            value = value * 10 + d
            idx += 1
        }
        return idx > start ? value : nil
    }

    /// Result code variants per ITU-T V.250 Table 1.
    private enum ResultCode {
        case ok
        case connect(UInt32)
        case error
    }

    /// Append a verbose (`\r\nOK\r\n`) or terse numeric (`0\r`) DCE result code respecting `ATQ`/`ATV`.
    private func appendResultCode(_ code: ResultCode, to buffer: inout Data) {
        guard !quietMode else { return }
        let text: String
        if verboseResponses {
            switch code {
            case .ok:
                text = "\r\nOK\r\n"
            case .connect(let speed):
                text = "\r\nCONNECT \(speed)\r\n"
            case .error:
                text = "\r\nERROR\r\n"
            }
        } else {
            switch code {
            case .ok:
                text = "0\r"
            case .connect:
                text = "1\r"
            case .error:
                text = "4\r"
            }
        }
        buffer.append(contentsOf: text.utf8)
    }
}
