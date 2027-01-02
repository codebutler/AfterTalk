// SentryEnvelope.swift
// CrashReporting
//
// Cross-platform Linux crash-file parser and Sentry Envelope v1 serializer
// compatible with both Sentry.io and self-hosted GlitchTip.
//
// References:
// - Sentry Envelopes specification: `https://develop.sentry.dev/sdk/envelopes/`
// - Sentry Event Payloads specification: `https://develop.sentry.dev/sdk/data-model/event-payloads/`
// - Sentry Stack Trace Interface: `https://develop.sentry.dev/sdk/data-model/event-payloads/stacktrace/`

public import Foundation

// MARK: - Stack Frame

/// A single stack frame in Sentry's Stack Trace Interface JSON format.
///
/// Per the Sentry Stack Trace Interface specification, frames are serialized with
/// snake_case keys (`abs_path`, `instruction_addr`, `symbol_addr`, `image_addr`, `in_app`)
/// and ordered oldest caller first (most recent / crashing frame last).
public struct CrashStackFrame: Sendable, Codable, Equatable {
    public let filename: String?
    public let absPath: String?
    public let module: String?
    public let package: String?
    public let function: String?
    public let instructionAddr: String?
    public let symbolAddr: String?
    public let imageAddr: String?
    public let lineno: Int?
    public let inApp: Bool?

    enum CodingKeys: String, CodingKey {
        case filename
        case absPath = "abs_path"
        case module
        case package
        case function
        case instructionAddr = "instruction_addr"
        case symbolAddr = "symbol_addr"
        case imageAddr = "image_addr"
        case lineno
        case inApp = "in_app"
    }

    public init(
        filename: String? = nil,
        absPath: String? = nil,
        module: String? = nil,
        package: String? = nil,
        function: String? = nil,
        instructionAddr: String? = nil,
        symbolAddr: String? = nil,
        imageAddr: String? = nil,
        lineno: Int? = nil,
        inApp: Bool? = nil
    ) {
        self.filename = filename
        self.absPath = absPath
        self.module = module
        self.package = package
        self.function = function
        self.instructionAddr = instructionAddr
        self.symbolAddr = symbolAddr
        self.imageAddr = imageAddr
        self.lineno = lineno
        self.inApp = inApp
    }
}

// MARK: - Pending Crash File Parser (Linux POSIX Signal Handler Format)

/// A crash report that an earlier run has left.
///
/// Parsed representation of a pending `.crash` file written by `CCrashSignalHandler`
/// during a fatal POSIX signal (`SIGSEGV`, `SIGABRT`, `SIGILL`, `SIGTRAP`, `SIGBUS`, `SIGFPE`).
public struct PendingCrashReport: Sendable, Equatable {
    public let formatVersion: Int
    public let timestamp: Date
    public let signalNumber: Int
    public let signalName: String
    public let faultAddress: String?
    public let signalCode: Int?
    public let component: String
    public let appVersion: String
    public let buildNumber: String?
    public let osVersion: String
    public let architecture: String
    public let rawAddresses: [String]
    public let symbolLines: [String]

    public init(
        formatVersion: Int = 1,
        timestamp: Date,
        signalNumber: Int,
        signalName: String,
        faultAddress: String? = nil,
        signalCode: Int? = nil,
        component: String,
        appVersion: String,
        buildNumber: String? = nil,
        osVersion: String,
        architecture: String,
        rawAddresses: [String] = [],
        symbolLines: [String] = []
    ) {
        self.formatVersion = formatVersion
        self.timestamp = timestamp
        self.signalNumber = signalNumber
        self.signalName = signalName
        self.faultAddress = faultAddress
        self.signalCode = signalCode
        self.component = component
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.architecture = architecture
        self.rawAddresses = rawAddresses
        self.symbolLines = symbolLines
    }

    /// Parses the line-oriented crash file emitted by `aftertalk_fatal_signal_handler`.
    public static func parse(_ text: String) throws -> PendingCrashReport {
        enum Section {
            case header
            case rawFrames
            case symbolFrames
        }

        var section: Section = .header
        var headers: [String: String] = [:]
        var rawAddresses: [String] = []
        var symbolLines: [String] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line == "END" {
                break
            } else if line == "FRAMES_RAW:" {
                section = .rawFrames
                continue
            } else if line == "FRAMES_SYMBOLS:" {
                section = .symbolFrames
                continue
            }

            switch section {
            case .header:
                if let eqIdx = line.firstIndex(of: "=") {
                    let key = String(line[..<eqIdx])
                    let value = String(line[line.index(after: eqIdx)...])
                    headers[key] = value
                }
            case .rawFrames:
                rawAddresses.append(line)
            case .symbolFrames:
                symbolLines.append(line)
            }
        }

        guard let formatStr = headers["FORMAT"], let formatVersion = Int(formatStr), formatVersion == 1 else {
            throw CrashReportingError.invalidPendingCrash("Missing or unsupported crash file FORMAT.")
        }
        guard let sigStr = headers["SIGNAL"], let signalNumber = Int(sigStr), signalNumber > 0 else {
            throw CrashReportingError.invalidPendingCrash("Missing or invalid SIGNAL in crash file.")
        }

        let signalName = headers["SIGNAL_NAME"]?.isEmpty == false ? headers["SIGNAL_NAME"]! : "SIG\(signalNumber)"
        let timestampEpoch = headers["TIMESTAMP"].flatMap(TimeInterval.init) ?? 0
        let timestamp = timestampEpoch > 0 ? Date(timeIntervalSince1970: timestampEpoch) : Date()
        let faultAddress = headers["FAULT_ADDR"]?.isEmpty == false ? headers["FAULT_ADDR"] : nil
        let signalCode = headers["SI_CODE"].flatMap(Int.init)
        let component = headers["COMPONENT"]?.isEmpty == false ? headers["COMPONENT"]! : "unknown"
        let appVersion = headers["APP_VERSION"]?.isEmpty == false ? headers["APP_VERSION"]! : "dev"
        let buildNumber = headers["BUILD_NUMBER"]?.isEmpty == false ? headers["BUILD_NUMBER"] : nil
        let osVersion = headers["OS"]?.isEmpty == false ? headers["OS"]! : "Linux"
        let architecture = headers["ARCH"]?.isEmpty == false ? headers["ARCH"]! : "unknown"

        return PendingCrashReport(
            formatVersion: formatVersion,
            timestamp: timestamp,
            signalNumber: signalNumber,
            signalName: signalName,
            faultAddress: faultAddress,
            signalCode: signalCode,
            component: component,
            appVersion: appVersion,
            buildNumber: buildNumber,
            osVersion: osVersion,
            architecture: architecture,
            rawAddresses: rawAddresses,
            symbolLines: symbolLines
        )
    }

    /// Parses a single glibc `backtrace_symbols_fd` line into a ``CrashStackFrame``
    /// without using regular expressions.
    ///
    /// Recognized glibc `backtrace_symbols_fd` formats:
    /// - `<path>(<symbol>+<offset>) [<addr>]`
    /// - `<path>(+<offset>) [<addr>]`
    /// - `<path>() [<addr>]`
    /// - `[<addr>]`
    public static func parseBacktraceSymbolLine(_ line: String) -> CrashStackFrame {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract trailing `[0x...]` instruction address if present.
        var instructionAddr: String? = nil
        var body = trimmed
        if let openBracket = trimmed.lastIndex(of: "["),
           let closeBracket = trimmed.lastIndex(of: "]"),
           openBracket < closeBracket {
            let candidate = String(trimmed[trimmed.index(after: openBracket)..<closeBracket])
                .trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty {
                instructionAddr = candidate
            }
            body = String(trimmed[..<openBracket]).trimmingCharacters(in: .whitespaces)
        }

        // Extract `package(symbol+offset)` if present.
        var packagePath: String? = nil
        var functionName: String? = nil
        if let openParen = body.lastIndex(of: "("),
           let closeParen = body.lastIndex(of: ")"),
           openParen < closeParen {
            let rawPkg = String(body[..<openParen]).trimmingCharacters(in: .whitespaces)
            if !rawPkg.isEmpty {
                packagePath = rawPkg
            }
            let inside = String(body[body.index(after: openParen)..<closeParen])
                .trimmingCharacters(in: .whitespaces)
            if !inside.isEmpty {
                if let plusIdx = inside.lastIndex(of: "+") {
                    let sym = String(inside[..<plusIdx]).trimmingCharacters(in: .whitespaces)
                    let offset = String(inside[plusIdx...]).trimmingCharacters(in: .whitespaces)
                    if !sym.isEmpty {
                        functionName = "\(sym)\(offset)"
                    } else if !offset.isEmpty {
                        functionName = offset
                    }
                } else {
                    functionName = inside
                }
            }
        } else if !body.isEmpty {
            packagePath = body
        }

        let moduleName: String? = packagePath.map { path in
            URL(fileURLWithPath: path).lastPathComponent
        }
        let isInApp: Bool = {
            guard let module = moduleName?.lowercased() else { return false }
            return module.contains("aftertalk") || module == "aft"
        }()

        return CrashStackFrame(
            filename: moduleName,
            absPath: nil,
            module: moduleName,
            package: packagePath,
            function: functionName,
            instructionAddr: instructionAddr,
            symbolAddr: nil,
            imageAddr: nil,
            lineno: nil,
            inApp: isInApp
        )
    }

    /// Converts this parsed pending crash report into a sanitized ``SentryCrashEvent`` ready
    /// for Sentry Envelope serialization.
    public func toSanitizedSentryEvent(
        environment: String,
        eventID: String = SentryEnvelope.makeEventID()
    ) -> SentryCrashEvent {
        // Prefer symbol lines when present; fall back to raw hex instruction pointers.
        var parsedFrames: [CrashStackFrame]
        if !symbolLines.isEmpty {
            parsedFrames = symbolLines.map(Self.parseBacktraceSymbolLine)
            // Backfill instruction_addr from rawAddresses when a symbol line omitted `[0x...]`.
            for idx in 0..<min(parsedFrames.count, rawAddresses.count) {
                if parsedFrames[idx].instructionAddr == nil {
                    let f = parsedFrames[idx]
                    parsedFrames[idx] = CrashStackFrame(
                        filename: f.filename,
                        absPath: f.absPath,
                        module: f.module,
                        package: f.package,
                        function: f.function,
                        instructionAddr: rawAddresses[idx],
                        symbolAddr: f.symbolAddr,
                        imageAddr: f.imageAddr,
                        lineno: f.lineno,
                        inApp: f.inApp
                    )
                }
            }
        } else {
            parsedFrames = rawAddresses.map { addr in
                CrashStackFrame(instructionAddr: addr, inApp: false)
            }
        }

        // Per Sentry Stack Trace Interface spec: frames are ordered oldest caller first.
        let orderedFrames = Array(parsedFrames.reversed())

        let releaseString: String
        if let buildNumber, !buildNumber.isEmpty {
            releaseString = "aftertalk@\(appVersion)+\(buildNumber)"
        } else {
            releaseString = "aftertalk@\(appVersion)"
        }

        let description: String
        if let faultAddress, !faultAddress.isEmpty {
            description = "Fatal signal \(signalName) (\(signalNumber)) at \(faultAddress)"
        } else {
            description = "Fatal signal \(signalName) (\(signalNumber))"
        }

        let mechanism = SentryCrashEvent.Mechanism(
            type: "signal",
            handled: false,
            meta: SentryCrashEvent.MechanismMeta(
                signal: SentryCrashEvent.SignalMeta(
                    number: signalNumber,
                    code: signalCode,
                    name: signalName
                )
            )
        )

        let rawEvent = SentryCrashEvent(
            eventID: eventID,
            timestamp: timestamp.timeIntervalSince1970,
            platform: "native",
            level: "fatal",
            release: releaseString,
            environment: environment,
            tags: [
                "component": component,
                "os": osVersion,
                "arch": architecture,
                "signal": signalName,
            ],
            contexts: SentryCrashEvent.Contexts(
                os: SentryCrashEvent.OSContext(name: "Linux", version: osVersion),
                app: SentryCrashEvent.AppContext(appVersion: appVersion, appBuild: buildNumber),
                device: SentryCrashEvent.DeviceContext(arch: architecture)
            ),
            exception: SentryCrashEvent.ExceptionContainer(
                values: [
                    SentryCrashEvent.ExceptionValue(
                        type: signalName,
                        value: description,
                        mechanism: mechanism,
                        stacktrace: orderedFrames.isEmpty
                            ? nil
                            : SentryCrashEvent.Stacktrace(frames: orderedFrames)
                    ),
                ]
            ),
            sdk: SentryCrashEvent.SDKInfo(
                name: "aftertalk.linux.crash",
                version: "1.0.0"
            )
        )

        return CrashReportSanitizer.sanitizeEvent(rawEvent)
    }
}

// MARK: - Sentry Event Payload

/// Privacy-minimal Sentry Event JSON payload used by AfterTalk's Linux crash reporter
/// (compatible with Sentry.io and self-hosted GlitchTip).
///
/// Intentionally omits `user`, `server_name`, `request`, `breadcrumbs`, `extra`,
/// environment variables, and command-line arguments.
public struct SentryCrashEvent: Sendable, Codable, Equatable {
    public struct SignalMeta: Sendable, Codable, Equatable {
        public let number: Int
        public let code: Int?
        public let name: String

        public init(number: Int, code: Int? = nil, name: String) {
            self.number = number
            self.code = code
            self.name = name
        }
    }

    public struct MechanismMeta: Sendable, Codable, Equatable {
        public let signal: SignalMeta

        public init(signal: SignalMeta) {
            self.signal = signal
        }
    }

    public struct Mechanism: Sendable, Codable, Equatable {
        public let type: String
        public let handled: Bool
        public let meta: MechanismMeta?

        public init(type: String, handled: Bool, meta: MechanismMeta? = nil) {
            self.type = type
            self.handled = handled
            self.meta = meta
        }
    }

    public struct Stacktrace: Sendable, Codable, Equatable {
        public let frames: [CrashStackFrame]

        public init(frames: [CrashStackFrame]) {
            self.frames = frames
        }
    }

    public struct ExceptionValue: Sendable, Codable, Equatable {
        public let type: String
        public let value: String
        public let mechanism: Mechanism?
        public let stacktrace: Stacktrace?

        public init(
            type: String,
            value: String,
            mechanism: Mechanism? = nil,
            stacktrace: Stacktrace? = nil
        ) {
            self.type = type
            self.value = value
            self.mechanism = mechanism
            self.stacktrace = stacktrace
        }
    }

    public struct ExceptionContainer: Sendable, Codable, Equatable {
        public let values: [ExceptionValue]

        public init(values: [ExceptionValue]) {
            self.values = values
        }
    }

    public struct OSContext: Sendable, Codable, Equatable {
        public let name: String
        public let version: String

        public init(name: String, version: String) {
            self.name = name
            self.version = version
        }
    }

    public struct AppContext: Sendable, Codable, Equatable {
        public let appVersion: String
        public let appBuild: String?

        enum CodingKeys: String, CodingKey {
            case appVersion = "app_version"
            case appBuild = "app_build"
        }

        public init(appVersion: String, appBuild: String? = nil) {
            self.appVersion = appVersion
            self.appBuild = appBuild
        }
    }

    public struct DeviceContext: Sendable, Codable, Equatable {
        public let arch: String

        public init(arch: String) {
            self.arch = arch
        }
    }

    public struct Contexts: Sendable, Codable, Equatable {
        public let os: OSContext
        public let app: AppContext
        public let device: DeviceContext

        public init(os: OSContext, app: AppContext, device: DeviceContext) {
            self.os = os
            self.app = app
            self.device = device
        }
    }

    public struct SDKInfo: Sendable, Codable, Equatable {
        public let name: String
        public let version: String

        public init(name: String, version: String) {
            self.name = name
            self.version = version
        }
    }

    public let eventID: String
    public let timestamp: Double
    public let platform: String
    public let level: String
    public let release: String
    public let environment: String
    public let tags: [String: String]
    public let contexts: Contexts
    public let exception: ExceptionContainer
    public let sdk: SDKInfo

    enum CodingKeys: String, CodingKey {
        case eventID = "event_id"
        case timestamp
        case platform
        case level
        case release
        case environment
        case tags
        case contexts
        case exception
        case sdk
    }

    public init(
        eventID: String,
        timestamp: Double,
        platform: String = "native",
        level: String = "fatal",
        release: String,
        environment: String,
        tags: [String: String],
        contexts: Contexts,
        exception: ExceptionContainer,
        sdk: SDKInfo = SDKInfo(name: "aftertalk.linux.crash", version: "1.0.0")
    ) {
        self.eventID = eventID
        self.timestamp = timestamp
        self.platform = platform
        self.level = level
        self.release = release
        self.environment = environment
        self.tags = tags
        self.contexts = contexts
        self.exception = exception
        self.sdk = sdk
    }
}

// MARK: - Sentry Envelope Serializer

/// Encodes a ``SentryCrashEvent`` into Sentry's standard newline-delimited Envelope wire format
/// (`Content-Type: application/x-sentry-envelope`).
///
/// Wire layout (Sentry Envelopes specification):
/// ```
/// {"dsn":"...","event_id":"<32-hex>","sdk":{"name":"...","version":"..."},"sent_at":"<ISO8601>"}\n
/// {"content_type":"application/json","length":<byte_count>,"type":"event"}\n
/// <event JSON payload>\n
/// ```
public enum SentryEnvelope {
    private struct EnvelopeHeader: Encodable {
        let eventID: String
        let sentAt: String
        let dsn: String
        let sdk: SentryCrashEvent.SDKInfo

        enum CodingKeys: String, CodingKey {
            case eventID = "event_id"
            case sentAt = "sent_at"
            case dsn
            case sdk
        }
    }

    private struct ItemHeader: Encodable {
        let type: String
        let length: Int
        let contentType: String

        enum CodingKeys: String, CodingKey {
            case type
            case length
            case contentType = "content_type"
        }
    }

    /// Generates a lowercase 32-character hexadecimal UUID without hyphens, as required for `event_id`.
    public static func makeEventID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Encodes `event` (after passing through ``CrashReportSanitizer/sanitizeEvent(_:)``) into a
    /// Sentry Envelope payload ready for `POST {dsn.envelopeEndpointURL}`.
    public static func encode(
        event: SentryCrashEvent,
        dsn: SentryDSN,
        sentAt: Date = Date()
    ) throws -> Data {
        let sanitizedEvent = CrashReportSanitizer.sanitizeEvent(event)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let payloadData = try encoder.encode(sanitizedEvent)

        let envelopeHeader = EnvelopeHeader(
            eventID: sanitizedEvent.eventID,
            sentAt: formatISO8601UTC(sentAt),
            dsn: dsn.rawString,
            sdk: sanitizedEvent.sdk
        )
        let envelopeHeaderData = try encoder.encode(envelopeHeader)

        let itemHeader = ItemHeader(
            type: "event",
            length: payloadData.count,
            contentType: "application/json"
        )
        let itemHeaderData = try encoder.encode(itemHeader)

        var output = Data()
        output.reserveCapacity(envelopeHeaderData.count + itemHeaderData.count + payloadData.count + 3)
        output.append(envelopeHeaderData)
        output.append(0x0A) // '\n'
        output.append(itemHeaderData)
        output.append(0x0A) // '\n'
        output.append(payloadData)
        output.append(0x0A) // '\n'
        return output
    }

    /// Formats a `Date` as ISO-8601 UTC with fractional seconds for the envelope `sent_at` header.
    public static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
