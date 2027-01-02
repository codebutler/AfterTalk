// ATModemResponder.swift
// ARAPServer
//
// Pure-Swift, WASI-safe Hayes AT modem command responder & physical modem
// answerer state machine for ARAP serial and TCP (WiModem232 / emulator) links.
//
// Zero regular expressions: all AT command lines and modem result codes are
// tokenized with explicit byte/character state machines per:
// - ITU-T V.250 ("Serial asynchronous automatic dialling and control").
// - Apple Computer, "ARA 3.0 Modem Scripting Guide" (`ARA_Modem_Scripting_Guide.txt`)
//   and all 60 stock Classic Mac OS 9.2.2 Apple CCL modem scripts
//   (`Apple Personal Modem`, `Hayes Optima 288`, `US Robotics Universal`,
//   `Null Modem 9600/19200/57600/115200`, etc.):
//   - Multi-part dialing with trailing `;` (`ATD...;\r`, used 61x in stock CCLs)
//     MUST return `OK\r\n` and remain in command state.
//   - Extended AT modifiers (`=`, `@`, `>`, `*`, `+`, `&`, `\`, `%`, `-`) and
//     bare `%C0\r` (`Apple Personal Modem` line 91) MUST return `OK\r\n`.
//   - Direct-connect / Null-Modem CCLs emit raw `OTLib$AR2` `0x01 0x1B 0x02`
//     (`SOH ESC STX`, `OTLib_AR2.pef` `FUN_100004f4`) with zero AT commands.

public import Foundation

// MARK: - AT Modem Mode & Events

/// Operating mode of `ATModemResponder` before the link transitions to binary AR2/MNP4.
public enum ATModemMode: String, Codable, CaseIterable, Sendable {
    /// Emulate a local Hayes modem for direct null-modem cables, WiModem232, and
    /// Classic Mac emulators (SheepShaver / Basilisk II / Mini vMac / QEMU):
    /// answers stock Apple CCL AT scripts (`ATZ`, `ATE0`, `ATS0=1`, `ATD...;` -> `OK`,
    /// `ATDT...` -> `CONNECT <baud>`, extended `%A2=95`/`@B0=2`/`at>vdl`/`%C0`),
    /// and auto-detects raw Apple `OTLib$AR2` `SOH ESC STX` (`0x01 0x1B 0x02`) frames
    /// when a Classic Mac uses a `Null Modem` CCL script.
    case nullModemEmulator
    /// Control a real physical Hayes/V.34/V.90 modem attached to a serial port:
    /// sends init string (`ATZ` / `ATE0V1`), waits for `RING`, answers with `ATA`,
    /// and enters binary AR2/MNP4 upon receiving `CONNECT`.
    case physicalModemAnswer
    /// Bypass AT modem handling entirely and expect raw Apple AR2/MNP4 frames immediately.
    case directRawMNP4
}

/// Output produced by feeding incoming serial bytes into `ATModemResponder`.
public struct ATModemStepResult: Equatable, Sendable {
    /// ASCII bytes to write back to the serial port / TCP socket (echo, `OK`, `CONNECT`, `ATA`).
    public var bytesToSend: Data
    /// `true` on the transition where carrier is established and binary AR2/MNP4 framing begins.
    public var enteredDataMode: Bool
    /// Negotiated or advertised DCE speed in bits/sec when entering data mode (if known).
    public var connectSpeed: UInt32?
    /// Any trailing binary bytes (e.g., an immediate `SOH ESC STX` AR2 frame) that belong
    /// to the `MNP4AsyncFramer` after entering `.onlineData`.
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

// MARK: - AT Modem Responder State Machine (ITU-T V.250 & Apple ARA CCL Spec)

/// Pure-Swift finite-state machine implementing both:
/// 1. **Null-Modem / Virtual Modem Emulator** (`ATModemMode.nullModemEmulator`):
///    Parses Hayes `AT` command lines (ITU-T V.250 §5.2–§6.3) and vendor-extended
///    commands emitted by all 60 stock Classic Mac OS Apple Remote Access CCL scripts
///    (`ATZ`, `ATE0`/`ATE1`, `ATQ0`/`ATQ1`, `ATV0`/`ATV1`, `ATS0=n`, `AT&F`, `AT&Q6`,
///    `AT\N0`, `AT%A2=95`, `AT@B0=2`, `AT*NC10`, `AT+MS=...`, `at>vdl`, bare `%C0`,
///    multi-part `ATD...;` returning `OK\r\n`, and final `ATDT<digits>` / `ATDP<digits>` /
///    `ATA` returning `CONNECT <baud>`) without regexes, plus auto-detection of raw
///    Apple `OTLib$AR2` `SOH ESC STX` (`0x01 0x1B 0x02`) for `Null Modem` CCLs.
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
        /// Carrier established; bytes pass transparently to the AR2/MNP4 layer.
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
    /// Tracks consecutive `SOH` (`0x01`) / `ESC` (`0x1B`) prefix bytes for raw AR2 auto-detection.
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
                // Hand remaining bytes of this chunk directly to MNP4AsyncFramer.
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
                // Auto-detect raw Apple OTLib$AR2 `SOH ESC STX` (0x01 0x1B 0x02),
                // standard ITU-T MNP4 `SYN DLE STX` (0x16 0x10 0x02), or RFC 1662
                // PPP Flag `0x7E` when a Classic Mac uses a `Null Modem` CCL script
                // that skips AT commands entirely.
                // A stray byte, such as one from a cable that was just plugged in, may come first.
                if tryAutoDetectDirectFrame(byte: b, result: &result) {
                    continue
                }
                processNullModemByte(b, result: &result)

            case .physicalModemAnswer:
                processPhysicalModemByte(b, result: &result)
            }
        }
        return result
    }

    // MARK: - Raw Apple AR2 / MNP4 / PPP Auto-Detection

    /// Detect direct binary framing without AT commands (`Null Modem` CCL scripts):
    /// - RFC 1662 PPP Flag Sequence `0x7E` and the address `0xFF`
    /// - Apple `OTLib$AR2` start delimiter `SOH (0x01) ESC (0x1B) STX (0x02)` (`OTLib_AR2.pef` `FUN_100004f4`)
    /// - Standard ITU-T V.42 Annex A MNP4 start delimiter `SYN (0x16) DLE (0x10) STX (0x02)`
    private mutating func tryAutoDetectDirectFrame(byte: UInt8, result: inout ATModemStepResult) -> Bool {
        // A PPP frame starts with a flag and the address 0xFF, perhaps escaped as 0x7D 0xDF (RFC 1662 §3.1, §4.2).
        // A flag alone can also be the end of a frame that someone cut off.
        if mnpDetectBytes.first == PPPConstants.flagSequence {
            let start = mnpDetectBytes + [byte]
            if byte == PPPConstants.flagSequence {
                mnpDetectBytes = [byte]
                return true
            }
            if start == [PPPConstants.flagSequence, 0x7D] {
                mnpDetectBytes = start
                return true
            }
            mnpDetectBytes.removeAll(keepingCapacity: true)
            guard start.dropFirst() == [0xFF] || start.dropFirst() == [0x7D, 0xDF] else { return tryAutoDetectDirectFrame(byte: byte, result: &result) }
            lineBuffer.removeAll(keepingCapacity: true)
            state = .onlineData
            result.enteredDataMode = true
            result.connectSpeed = advertisedBaudRate
            result.trailingDataBytes.append(contentsOf: start)
            return true
        }
        // '~' is in no Hayes command, but may be in a dialed text.
        if byte == PPPConstants.flagSequence, !isTypingCommand {
            mnpDetectBytes = [byte]
            return true
        }

        if mnpDetectBytes.isEmpty {
            if byte == MNP4Constants.soh || byte == DialInProtocolDetector.standardMNP4SYN {
                mnpDetectBytes = [byte]
                return true
            }
            return false
        }

        let isAppleAR2 = (mnpDetectBytes[0] == MNP4Constants.soh)
        let expectedSecond = isAppleAR2 ? MNP4Constants.esc : DialInProtocolDetector.standardMNP4DLE
        let expectedThird = isAppleAR2 ? MNP4Constants.stx : DialInProtocolDetector.standardMNP4STX

        if mnpDetectBytes.count == 1 {
            if byte == expectedSecond {
                mnpDetectBytes.append(byte)
                return true
            } else if byte == mnpDetectBytes[0] {
                // Extra leading sync byte.
                return true
            } else if byte == MNP4Constants.soh || byte == DialInProtocolDetector.standardMNP4SYN {
                mnpDetectBytes = [byte]
                return true
            } else {
                mnpDetectBytes.removeAll(keepingCapacity: true)
                return false
            }
        }

        if mnpDetectBytes.count == 2 {
            if byte == expectedThird {
                // Confirmed raw AR2/MNP4 frame start: switch immediately to onlineData and
                // replay the 3-byte start delimiter into trailingDataBytes.
                let prefix = mnpDetectBytes
                mnpDetectBytes.removeAll(keepingCapacity: true)
                lineBuffer.removeAll(keepingCapacity: true)
                state = .onlineData
                result.enteredDataMode = true
                result.connectSpeed = advertisedBaudRate
                result.trailingDataBytes.append(contentsOf: prefix)
                result.trailingDataBytes.append(byte)
                return true
            } else if byte == MNP4Constants.soh || byte == DialInProtocolDetector.standardMNP4SYN {
                mnpDetectBytes = [byte]
                return true
            } else {
                mnpDetectBytes.removeAll(keepingCapacity: true)
                return false
            }
        }

        mnpDetectBytes.removeAll(keepingCapacity: true)
        return false
    }

    /// Whether the line begins with `AT`, so that what follows belongs to a command (V.250 §5.2.2).
    private var isTypingCommand: Bool {
        lineBuffer.count >= 2 && lineBuffer[0] & 0xDF == 0x41 && lineBuffer[1] & 0xDF == 0x54
    }

    // MARK: - Null-Modem AT Command Parser (ITU-T V.250 & Stock Apple CCLs)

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
    /// character scanner (ITU-T V.250 §5.2.2–§5.4 & stock Apple CCL scripts; zero regexes).
    private mutating func executeATCommandLine(_ rawLine: String, result: inout ATModemStepResult) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let chars = Array(trimmed.uppercased())

        // V.250 §5.2.2: "A/" repeats the previous command (handled as OK).
        if chars.count == 2 && chars[0] == "A" && chars[1] == "/" {
            appendResultCode(.ok, to: &result.bytesToSend)
            return
        }

        // Authentic Apple CCL quirk: stock `Apple Personal Modem` (line 91) sends bare
        // `%C0\r` WITHOUT an `AT` prefix and expects `OK\r\n`. Accept bare `%<cmd>` lines.
        if chars.first == "%" {
            appendResultCode(isVendorCommand(chars) ? .ok : .error, to: &result.bytesToSend)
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
                shouldConnect = dial(String(chars[(idx + 1)...]))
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
                setOrShowRegister(chars, from: &idx, result: &result)

            case "&", "\\", "%", "-", "@", "*", ">":
                idx += 1
                skipVendorCommand(ch, chars, from: &idx)

            case "+":
                // ITU-T V.250 §5.4 extended syntax (+MS=..., +FCLASS=0, +ES=..., etc.):
                // consume up to next semicolon or end of line.
                while idx < chars.count && chars[idx] != ";" {
                    idx += 1
                }

            case "M", "L", "X", "I", "O", "W", "B", "N", "P", "T", "C", "F", "K", "Y":
                // Standard single-letter Hayes parameters (speaker, volume, result codes, etc.)
                // with optional numeric value and optional `=<val>` / `?` modifier.
                idx += 1
                _ = consumeDigits(chars, from: &idx)
                consumeOptionalAssignmentOrQuery(chars, from: &idx)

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

    /// Handles the dial string of `ATD`. Returns whether to connect now.
    ///
    /// The rest of the line is the dial string (`ATD` / `ATDT` / `ATDP`, V.250 §6.3.1).
    /// Stock Apple CCL quirk (61 occurrences across `Apple Personal Modem`,
    /// `Hayes Optima 288`, `US Robotics Universal`, etc.):
    /// Multi-segment dialing sends `ATD^3^7;\r` with a trailing `;` modifier
    /// (V.250 §6.3.1 "return to command state after dialling") and matches
    /// `OK\r\n` before sending the final `ATD^8^9\r` segment!
    private mutating func dial(_ text: String) -> Bool {
        var number = Substring(text)
        if number.first == "T" || number.first == "P" {
            number.removeFirst()
        }
        let rawDial = number.trimmingCharacters(in: .whitespaces)
        guard rawDial.hasSuffix(";") else {
            lastDialedNumber = rawDial
            return true
        }
        let prefixDigits = String(rawDial.dropLast()).trimmingCharacters(in: .whitespaces)
        if !prefixDigits.isEmpty {
            lastDialedNumber = prefixDigits
        }
        return false
    }

    /// Whether `chars` is one whole `%` command, as Apple's scripts send it without `AT`.
    private func isVendorCommand(_ chars: [Character]) -> Bool {
        var idx = 1
        guard idx < chars.count, chars[idx].isLetter else { return false }
        while idx < chars.count && chars[idx].isLetter { idx += 1 }
        _ = consumeDigits(chars, from: &idx)
        consumeOptionalAssignmentOrQuery(chars, from: &idx)
        return idx == chars.count
    }

    /// Sets (`S0=1`) or shows (`S0?`) a register. Only S0, the rings before it answers, has an effect.
    private mutating func setOrShowRegister(
        _ chars: [Character],
        from idx: inout Int,
        result: inout ATModemStepResult
    ) {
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
            let digits = String(value)
            let formatted = digits.count < 3 ? String(repeating: "0", count: 3 - digits.count) + digits : digits
            result.bytesToSend.append(contentsOf: "\r\n\(formatted)\r\n".utf8)
        }
    }

    /// Reads over an extended Hayes or vendor command after its `prefix`; none of them has an effect.
    ///
    /// Audited across all 60 stock Apple CCL scripts:
    /// - `&`: `&F`, `&C1`, `&D2`, `&K0`, `&Q6`, `&M0`, `&N0`, `&U0`, `&B1`
    /// - `\`: `\N0`, `\Q3`, `\V1`, `\J0`
    /// - `%`: `%C0`, `%A2=95`, `%A4=0`, `%E1`
    /// - `-`: `-J1`, `-C1`, `-K0`
    /// - `@`: `@B0=2`, `@M0`
    /// - `*`: `*NC10`, `*H0`, `*F2`
    /// - `>`: `at>vdl` (GeoPort / Apple modem vendor commands)
    private func skipVendorCommand(_ prefix: Character, _ chars: [Character], from idx: inout Int) {
        if prefix == ">" {
            // Consume vendor command word + optional digits/assignment (e.g. `at>vdl`).
            while idx < chars.count && (chars[idx].isLetter || chars[idx].isNumber) {
                idx += 1
            }
            consumeOptionalAssignmentOrQuery(chars, from: &idx)
        } else if prefix == "*" {
            // Multi-letter `*` commands (e.g. `AT*NC10`) + optional digits/assignment.
            while idx < chars.count && chars[idx].isLetter {
                idx += 1
            }
            _ = consumeDigits(chars, from: &idx)
            consumeOptionalAssignmentOrQuery(chars, from: &idx)
        } else if idx < chars.count && chars[idx].isLetter {
            // Single-letter extended prefix (`&Q6`, `%A2=95`, `@B0=2`, `\N0`, `-J1`).
            idx += 1
            _ = consumeDigits(chars, from: &idx)
            consumeOptionalAssignmentOrQuery(chars, from: &idx)
        } else if idx < chars.count && chars[idx].isNumber {
            _ = consumeDigits(chars, from: &idx)
            consumeOptionalAssignmentOrQuery(chars, from: &idx)
        }
    }

    /// Consume an optional `=<numeric-value>` (digits, optional comma-separated digits) or `?`
    /// suffix on an AT modifier (e.g. `=95` in `AT%A2=95`, `=2` in `AT@B0=2`) without swallowing
    /// a subsequent concatenated AT command such as `S0=1`.
    private func consumeOptionalAssignmentOrQuery(_ chars: [Character], from idx: inout Int) {
        guard idx < chars.count else { return }
        if chars[idx] == "=" {
            idx += 1
            if idx < chars.count && chars[idx] == "-" {
                idx += 1
            }
            while idx < chars.count && (chars[idx].isNumber || chars[idx] == ",") {
                idx += 1
            }
        } else if chars[idx] == "?" {
            idx += 1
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

    /// Largest value `consumeDigits(_:from:)` returns. ITU-T V.250 §5.3.2 S-parameters are
    /// one octet and no Hayes parameter in the stock Apple CCL scripts exceeds five digits.
    private static let maxNumericParameter = 99_999

    /// Consume zero or more consecutive ASCII decimal digits starting at `idx`.
    ///
    /// The whole digit run is always consumed, and the value saturates at
    /// `maxNumericParameter`, because the caller has not authenticated yet and a command
    /// line may hold up to 256 digits (`Int` arithmetic would trap on overflow).
    private func consumeDigits(_ chars: [Character], from idx: inout Int) -> Int? {
        let start = idx
        var value = 0
        while idx < chars.count, let d = chars[idx].wholeNumberValue {
            value = min(Self.maxNumericParameter, value * 10 + d)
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
