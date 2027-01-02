// CrashReportingTests.swift
// CrashReportingTests
//
// Comprehensive unit and loopback HTTP tests for AfterTalk's cross-platform
// privacy-preserving crash reporting (macOS & Linux):
// - Sentry/GlitchTip DSN parsing
// - Shared `CrashReportSanitizer` PII redaction (paths, IPs, AppleTalk, NBP, URLs, peer IDs, CLI args, macOS Sentry Event)
// - Linux POSIX crash-file parsing, glibc backtrace line parsing, and Sentry Envelope wire serialization
// - Opt-out & no-op policy gating (DO_NOT_TRACK, AFTERTALK_NO_TELEMETRY, AFTERTALK_NO_CRASH_REPORTS, CI, screenshot, debug, empty DSN, Settings toggle)
// - End-to-end PendingCrashUploader against a local loopback HTTP server (success, retry exhaustion, expiration, corrupt cleanup)

import Foundation
import Testing
@testable import CrashReporting
#if os(macOS) && canImport(SentryWithoutUIKit)
import SentryWithoutUIKit
#elseif os(macOS) && canImport(Sentry)
import Sentry
#endif
#if !os(WASI)
import NIOCore
import NIOHTTP1
import NIOPosix
#endif

@Suite("Privacy-Preserving Crash Reporting")
struct CrashReportingTests {

    // MARK: - Sentry / GlitchTip DSN Parsing

    @Test("Parses standard Sentry.io HTTPS DSN and builds envelope endpoint + auth header")
    func parseStandardSentryDSN() throws {
        let dsn = try SentryDSN(parsing: "https://abcdef1234567890@o123456.ingest.us.sentry.io/4509999")
        #expect(dsn.scheme == "https")
        #expect(dsn.publicKey == "abcdef1234567890")
        #expect(dsn.secretKey == nil)
        #expect(dsn.host == "o123456.ingest.us.sentry.io")
        #expect(dsn.port == nil)
        #expect(dsn.pathPrefix == "")
        #expect(dsn.projectID == "4509999")
        #expect(
            dsn.envelopeEndpointURL.absoluteString
                == "https://o123456.ingest.us.sentry.io/api/4509999/envelope/"
        )
        #expect(
            dsn.authHeader(clientName: "aftertalk/1.0")
                == "Sentry sentry_version=7, sentry_client=aftertalk/1.0, sentry_key=abcdef1234567890"
        )
    }

    @Test("Parses self-hosted GlitchTip DSN with port, subpath, and optional secret key")
    func parseGlitchTipDSNWithSubpathAndPort() throws {
        let dsn = try SentryDSN(parsing: "https://pubKey:secKey@glitchtip.example.org:8443/sentry/sub/42")
        #expect(dsn.scheme == "https")
        #expect(dsn.publicKey == "pubKey")
        #expect(dsn.secretKey == "secKey")
        #expect(dsn.host == "glitchtip.example.org")
        #expect(dsn.port == 8443)
        #expect(dsn.pathPrefix == "/sentry/sub")
        #expect(dsn.projectID == "42")
        #expect(
            dsn.envelopeEndpointURL.absoluteString
                == "https://glitchtip.example.org:8443/sentry/sub/api/42/envelope/"
        )
        #expect(
            dsn.authHeader(clientName: "aftertalk/1.0")
                == "Sentry sentry_version=7, sentry_client=aftertalk/1.0, sentry_key=pubKey, sentry_secret=secKey"
        )
    }

    @Test("Rejects malformed, empty, missing-key, missing-project, and non-HTTP DSNs")
    func rejectInvalidDSNs() {
        #expect(throws: CrashReportingError.self) { _ = try SentryDSN(parsing: "") }
        #expect(throws: CrashReportingError.self) { _ = try SentryDSN(parsing: "   ") }
        #expect(throws: CrashReportingError.self) { _ = try SentryDSN(parsing: "https://sentry.io/42") }
        #expect(throws: CrashReportingError.self) { _ = try SentryDSN(parsing: "https://key@sentry.io/") }
        #expect(throws: CrashReportingError.self) { _ = try SentryDSN(parsing: "ftp://key@sentry.io/42") }
        #expect(throws: CrashReportingError.self) { _ = try SentryDSN(parsing: "not a dsn") }
    }

    // MARK: - CrashReportSanitizer PII Scrubbing

    @Test("Sanitizer strips macOS, Linux, and Windows home directory usernames while preserving /Users/Shared")
    func sanitizeHomeDirectoryPaths() {
        #expect(
            CrashReportSanitizer.sanitizePath("/Users/alice/Projects/AfterTalk/Sources/main.swift")
                == "~/Projects/AfterTalk/Sources/main.swift"
        )
        #expect(
            CrashReportSanitizer.sanitizePath("/home/bob/.cache/aftertalk/crashes/crash-1.crash")
                == "~/.cache/aftertalk/crashes/crash-1.crash"
        )
        #expect(
            CrashReportSanitizer.sanitizePath("C:\\Users\\carol\\Documents\\Share\\file.bin")
                == "~\\Documents\\Share\\file.bin"
        )
        #expect(
            CrashReportSanitizer.sanitizeString("Opened /Users/alice and /home/bob/data")
                == "Opened ~ and ~/data"
        )
        #expect(
            CrashReportSanitizer.sanitizePath("/Users/Shared/Public/ReadMe")
                == "/Users/Shared/Public/ReadMe"
        )
    }

    @Test("Sanitizer hides labelled values, quoted ones with spaces, and volume names", arguments: [
        ("connect(host: \"jane-mac.lan\", port: 548)", "connect(host: [REDACTED], port: 548)"),
        ("server: \"Jane's Mac Plus\" failed", "server: [REDACTED] failed"),
        ("password=\"two words\" next", "password=[REDACTED] next"),
        ("open /Volumes/Jane Backup/file.txt", "open /Volumes/[REDACTED]/file.txt"),
        ("/run/media/jane/USB Stick/a", "/run/media/[REDACTED]/[REDACTED]/a"),
        ("/media/jane/disk/a", "/media/[REDACTED]/[REDACTED]/a"),
        ("Foundation.URLError at index: 5", "Foundation.URLError at index: 5"),
    ])
    func sanitizeLabelledValues(input: String, expected: String) {
        #expect(CrashReportSanitizer.sanitizeString(input) == expected)
    }

    @Test("Sanitizer redacts IPv4 and IPv6 addresses without corrupting OS or app versions")
    func sanitizeIPAddressesPreservingVersions() {
        let input = "Connect failed to 192.168.1.42:548, 10.0.0.5, 172.16.4.1/24, 127.0.0.1, 203.0.113.99, ::1, fe80::1%en0, [2001:db8::dead:beef]:548 on macOS 26.0.0 (AfterTalk 1.2.3)"
        let scrubbed = CrashReportSanitizer.sanitizeString(input)

        #expect(!scrubbed.contains("192.168.1.42"))
        #expect(!scrubbed.contains("10.0.0.5"))
        #expect(!scrubbed.contains("172.16.4.1"))
        #expect(!scrubbed.contains("127.0.0.1"))
        #expect(!scrubbed.contains("203.0.113.99"))
        #expect(!scrubbed.contains("::1"))
        #expect(!scrubbed.contains("fe80::1"))
        #expect(!scrubbed.contains("2001:db8::dead:beef"))
        #expect(scrubbed.contains("[REDACTED_IP]"))
        // Legitimate version numbers must survive untouched.
        #expect(scrubbed.contains("macOS 26.0.0"))
        #expect(scrubbed.contains("AfterTalk 1.2.3"))
    }

    @Test("An apostrophe inside a name doesn't end it, and a quote still does", arguments: [
        ("connecting to Jane's Mac:AFPServer@Home failed", "connecting to [REDACTED_NBP] failed"),
        ("connecting to Mac:AFPServer@Jane's failed", "connecting to [REDACTED_NBP] failed"),
        ("connecting to Jane's:Custom@* failed", "connecting to [REDACTED_NBP] failed"),
        ("open /Volumes/Jane's Disk/file.txt", "open /Volumes/[REDACTED]/file.txt"),
        ("open /Users/o'brien/file.txt", "open ~/file.txt"),
        ("afp://jane's-mac/Share failed", "afp://[REDACTED] failed"),
        ("connecting to James' Mac:AFPServer@Home failed", "connecting to [REDACTED_NBP] failed"),
        ("can't open 'Mac:AFPServer@Home' now", "can't open '[REDACTED_NBP]' now"),
        ("it can't be read", "it can't be read"),
    ])
    func apostrophes(input: String, expected: String) {
        #expect(CrashReportSanitizer.sanitizeString(input) == expected)
        #expect(CrashReportSanitizer.sanitizePath(input) == expected)
    }

    @Test("The name of a printer is redacted once its NBP type is known")
    func printerNames() {
        CrashReportSanitizer.addNBPTypes(["Test Printer 880"])
        let scrubbed = CrashReportSanitizer.sanitizeString("printing to Jane Printer:Test Printer 880@Home failed")
        #expect(!scrubbed.contains("Jane") && !scrubbed.contains("Home"))
    }

    @Test("Sanitizer redacts AppleTalk net.node.socket addresses and NBP tuples")
    func sanitizeAppleTalkAndNBP() {
        let input = "AFP error on 65280.128.254 and AppleTalk 42.10.252 connecting to Macintosh IIci:AFPServer@Office and LaserWriter 16/600:LaserWriter@*"
        let scrubbed = CrashReportSanitizer.sanitizeString(input)

        #expect(!scrubbed.contains("65280.128.254"))
        #expect(!scrubbed.contains("42.10.252"))
        #expect(!scrubbed.contains("Macintosh IIci"))
        #expect(!scrubbed.contains("Office"))
        #expect(!scrubbed.contains("LaserWriter 16/600"))
        #expect(scrubbed.contains("[REDACTED_APPLETALK]"))
        #expect(scrubbed.contains("[REDACTED_NBP]"))
    }

    @Test("Sanitizer redacts AFP/AFT/EPPC URLs, embedded credentials, Tailscale/mDNS hosts, peer IDs, and CLI args")
    func sanitizeURLsCredentialsHostsPeersAndCLI() {
        let urls = CrashReportSanitizer.sanitizeString(
            "Mount failed for afp://alice:s3cr3t@192.168.1.10/MacintoshHD and aft+at://en0/65280.128.254/Files and https://bob:hunter2@proxy.example.com/test"
        )
        #expect(!urls.contains("alice"))
        #expect(!urls.contains("s3cr3t"))
        #expect(!urls.contains("192.168.1.10"))
        #expect(!urls.contains("MacintoshHD"))
        #expect(!urls.contains("65280.128.254"))
        #expect(!urls.contains("bob"))
        #expect(!urls.contains("hunter2"))
        #expect(urls.contains("afp://[REDACTED]"))
        #expect(urls.contains("aft+at://[REDACTED]"))
        #expect(urls.contains("https://[REDACTED_CREDENTIALS]@proxy.example.com/test"))

        let hostsAndPeers = CrashReportSanitizer.sanitizeString(
            "Peer npub1qqqqqqqqqqqqqqqqqqqqqqq at macbook-pro.tail12345.ts.net and quadra800.local:548 peer_id=peer-xyz-999"
        )
        #expect(!hostsAndPeers.contains("npub1"))
        #expect(!hostsAndPeers.contains("tail12345.ts.net"))
        #expect(!hostsAndPeers.contains("quadra800.local"))
        #expect(!hostsAndPeers.contains("peer-xyz-999"))
        #expect(hostsAndPeers.contains("[REDACTED_PEER]"))
        #expect(hostsAndPeers.contains("[REDACTED_HOST]"))

        let cli = CrashReportSanitizer.sanitizeString(
            "aft afp connect --host 10.0.1.5 --user alice --password topsecret --zone Office"
        )
        #expect(!cli.contains("10.0.1.5"))
        #expect(!cli.contains("alice"))
        #expect(!cli.contains("topsecret"))
        #expect(!cli.contains("Office"))
    }

    @Test("Sanitizer enforces strict tag allowlist and scrubs stack frames on SentryCrashEvent")
    func sanitizeSentryCrashEvent() {
        let rawEvent = SentryCrashEvent(
            eventID: "0123456789abcdef0123456789abcdef",
            timestamp: 1_766_765_400,
            release: "aftertalk@1.0.0",
            environment: "production",
            tags: [
                "component": "gui",
                "os": "Ubuntu 24.04",
                "arch": "arm64",
                "signal": "SIGSEGV",
                "hostname": "alices-macbook.local",
                "username": "alice",
                "ip": "192.168.1.5",
            ],
            contexts: SentryCrashEvent.Contexts(
                os: SentryCrashEvent.OSContext(name: "Linux", version: "Ubuntu 24.04"),
                app: SentryCrashEvent.AppContext(appVersion: "1.0.0", appBuild: "42"),
                device: SentryCrashEvent.DeviceContext(arch: "arm64")
            ),
            exception: SentryCrashEvent.ExceptionContainer(
                values: [
                    SentryCrashEvent.ExceptionValue(
                        type: "SIGSEGV",
                        value: "Crash connecting to afp://alice:secret@192.168.1.9/Disk",
                        stacktrace: SentryCrashEvent.Stacktrace(
                            frames: [
                                CrashStackFrame(
                                    filename: "/home/alice/AfterTalk/Sources/Main.swift",
                                    absPath: "/home/alice/AfterTalk/Sources/Main.swift",
                                    module: "AfterTalkGUI",
                                    package: "/home/alice/AfterTalk/.build/release/AfterTalkGUI",
                                    function: "connect()",
                                    instructionAddr: "0x55a1b2c3",
                                    inApp: true
                                ),
                            ]
                        )
                    ),
                ]
            )
        )

        let clean = CrashReportSanitizer.sanitizeEvent(rawEvent)
        #expect(clean.tags["component"] == "gui")
        #expect(clean.tags["signal"] == "SIGSEGV")
        #expect(clean.tags["hostname"] == nil)
        #expect(clean.tags["username"] == nil)
        #expect(clean.tags["ip"] == nil)

        let ex = clean.exception.values.first
        #expect(ex?.value.contains("alice") == false)
        #expect(ex?.value.contains("secret") == false)
        #expect(ex?.value.contains("192.168.1.9") == false)

        let frame = ex?.stacktrace?.frames.first
        #expect(frame?.filename == "~/AfterTalk/Sources/Main.swift")
        #expect(frame?.absPath == "~/AfterTalk/Sources/Main.swift")
        #expect(frame?.package == "~/AfterTalk/.build/release/AfterTalkGUI")
        #expect(frame?.instructionAddr == "0x55a1b2c3")
    }

    #if os(macOS) && (canImport(SentryWithoutUIKit) || canImport(Sentry))
    @Test("macOS Sentry.Event beforeSend sanitizer strips user, serverName, extra, breadcrumbs, vars, and device PII")
    func sanitizeMacOSSentryEvent() {
        let event = Event(level: .fatal)
        event.user = User(userId: "alice")
        event.serverName = "alices-macbook-pro.local"
        event.request = SentryRequest()
        event.breadcrumbs = [Breadcrumb(level: .info, category: "net")]
        event.extra = ["cli_args": ["--password", "secret"], "server": "192.168.1.10"]
        event.modules = ["secret": "/Users/alice/libfoo.dylib"]
        event.message = SentryMessage(formatted: "Crash opening afp://alice:pw@192.168.1.20/HD from /Users/alice/work")
        event.tags = [
            "component": "gui",
            "user_name": "alice",
            "hostname": "my-mac.local",
        ]
        event.context = [
            "os": ["name": "macOS", "version": "26.0.0", "build": "25A123"],
            "app": ["app_version": "1.0.0", "app_build": "42", "app_name": "AfterTalk"],
            "device": ["arch": "arm64", "name": "Alice's MacBook Pro", "model": "Mac16,1", "locale": "en_US"],
            "culture": ["timezone": "America/New_York"],
        ]

        let frame = Frame()
        frame.fileName = "/Users/alice/AfterTalk/Sources/AfterTalkGUI/main.swift"
        frame.package = "/Users/alice/Library/Developer/AfterTalk.app/Contents/MacOS/AfterTalk"
        frame.function = "AfterTalkGUI.connect()"
        frame.vars = ["password": "hunter2"]
        frame.preContext = ["let pw = \"hunter2\""]
        frame.postContext = ["connect(pw)"]

        let ex = Exception(value: "Fatal error at 65280.128.254 Macintosh:AFPServer@Office", type: "EXC_BAD_ACCESS")
        ex.stacktrace = SentryStacktrace(frames: [frame], registers: [:])
        event.exceptions = [ex]

        let debugMeta = DebugMeta()
        debugMeta.debugID = "11111111-2222-3333-4444-555555555555"
        debugMeta.codeFile = "/Users/alice/Build/AfterTalk.app/Contents/MacOS/AfterTalk"
        event.debugMeta = [debugMeta]

        let sanitized = CrashReportSanitizer.sanitize(sentryEvent: event)

        #expect(sanitized.user == nil)
        #expect(sanitized.serverName == nil)
        #expect(sanitized.request == nil)
        #expect(sanitized.breadcrumbs == nil)
        #expect(sanitized.extra == nil)
        #expect(sanitized.modules == nil)

        #expect(sanitized.tags == ["component": "gui"])
        #expect(sanitized.message?.formatted.contains("alice") == false)
        #expect(sanitized.message?.formatted.contains("192.168.1.20") == false)
        #expect(sanitized.message?.formatted.contains("~/work") == true)

        // Context retains ONLY coarse os/app/device.arch
        #expect(sanitized.context?["culture"] == nil)
        #expect(sanitized.context?["os"]?["name"] as? String == "macOS")
        #expect(sanitized.context?["os"]?["version"] as? String == "26.0.0")
        #expect(sanitized.context?["app"]?["app_version"] as? String == "1.0.0")
        #expect(sanitized.context?["app"]?["app_build"] as? String == "42")
        #expect(sanitized.context?["device"]?["arch"] as? String == "arm64")
        #expect(sanitized.context?["device"]?["name"] == nil)
        #expect(sanitized.context?["device"]?["model"] == nil)

        let outFrame = sanitized.exceptions?.first?.stacktrace?.frames.first
        #expect(outFrame?.fileName == "~/AfterTalk/Sources/AfterTalkGUI/main.swift")
        #expect(outFrame?.package == "~/Library/Developer/AfterTalk.app/Contents/MacOS/AfterTalk")
        #expect(outFrame?.vars == nil)
        #expect(outFrame?.preContext == nil)
        #expect(outFrame?.postContext == nil)

        #expect(sanitized.exceptions?.first?.value?.contains("65280.128.254") == false)
        #expect(sanitized.exceptions?.first?.value?.contains("Office") == false)

        // debugMeta preserves debugID for dSYM symbolication while scrubbing home paths
        #expect(sanitized.debugMeta?.first?.debugID == "11111111-2222-3333-4444-555555555555")
        #expect(sanitized.debugMeta?.first?.codeFile == "~/Build/AfterTalk.app/Contents/MacOS/AfterTalk")
    }
    #endif

    // MARK: - Linux Crash File Parsing & Sentry Envelope Serialization

    @Test("Parses Linux signal crash file, glibc backtrace lines, and encodes standard Sentry Envelope")
    func parsePendingCrashAndEncodeSentryEnvelope() throws {
        let rawCrashFile = """
        FORMAT=1
        TIMESTAMP=1766765400
        SIGNAL=11
        SIGNAL_NAME=SIGSEGV
        FAULT_ADDR=0xdeadbeef
        SI_CODE=1
        COMPONENT=gui
        APP_VERSION=1.2.3
        BUILD_NUMBER=99
        OS=Ubuntu 24.04
        ARCH=aarch64
        FRAMES_RAW:
        0x55a100001234
        0x7f1200042520
        FRAMES_SYMBOLS:
        /home/alice/AfterTalk/.build/release/AfterTalkGUI(_s12AfterTalkGUI5crashyyF+0x1c) [0x55a100001234]
        /lib/aarch64-linux-gnu/libc.so.6(+0x42520) [0x7f1200042520]
        END
        """

        let parsed = try PendingCrashReport.parse(rawCrashFile)
        #expect(parsed.formatVersion == 1)
        #expect(parsed.signalNumber == 11)
        #expect(parsed.signalName == "SIGSEGV")
        #expect(parsed.faultAddress == "0xdeadbeef")
        #expect(parsed.component == "gui")
        #expect(parsed.appVersion == "1.2.3")
        #expect(parsed.buildNumber == "99")
        #expect(parsed.osVersion == "Ubuntu 24.04")
        #expect(parsed.architecture == "aarch64")
        #expect(parsed.rawAddresses == ["0x55a100001234", "0x7f1200042520"])
        #expect(parsed.symbolLines.count == 2)

        let event = parsed.toSanitizedSentryEvent(
            environment: "production",
            eventID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        )
        #expect(event.platform == "native")
        #expect(event.level == "fatal")
        #expect(event.release == "aftertalk@1.2.3+99")
        #expect(event.tags == ["component": "gui", "os": "Ubuntu 24.04", "arch": "aarch64", "signal": "SIGSEGV"])

        // Frames are reversed to Sentry's oldest-caller-first order.
        let frames = try #require(event.exception.values.first?.stacktrace?.frames)
        #expect(frames.count == 2)
        #expect(frames[0].module == "libc.so.6")
        #expect(frames[0].inApp == false)
        #expect(frames[1].module == "AfterTalkGUI")
        #expect(frames[1].package == "~/AfterTalk/.build/release/AfterTalkGUI")
        #expect(frames[1].function == "_s12AfterTalkGUI5crashyyF+0x1c")
        #expect(frames[1].instructionAddr == "0x55a100001234")
        #expect(frames[1].inApp == true)

        let dsn = try SentryDSN(parsing: "https://pubkey123@o1.ingest.sentry.io/42")
        let fixedSentAt = Date(timeIntervalSince1970: 1_766_765_500.5)
        let envelopeData = try SentryEnvelope.encode(event: event, dsn: dsn, sentAt: fixedSentAt)
        let envelopeText = try #require(String(data: envelopeData, encoding: .utf8))

        // Sentry Envelope wire format: 3 newline-terminated JSON lines.
        let lines = envelopeText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        #expect(lines.count == 3)

        let envHeader = try #require(
            try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        #expect(envHeader["event_id"] as? String == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        #expect(envHeader["dsn"] as? String == dsn.rawString)
        #expect(envHeader["sent_at"] as? String == "2025-12-26T16:11:40.500Z")

        let itemHeader = try #require(
            try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        )
        #expect(itemHeader["type"] as? String == "event")
        #expect(itemHeader["content_type"] as? String == "application/json")
        #expect(itemHeader["length"] as? Int == Data(lines[2].utf8).count)

        let payloadObj = try #require(
            try JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any]
        )
        #expect(payloadObj["user"] == nil)
        #expect(payloadObj["server_name"] == nil)
        #expect(payloadObj["breadcrumbs"] == nil)
        #expect(payloadObj["extra"] == nil)
        #expect(!lines[2].contains("/home/alice"))
    }

    // MARK: - Opt-Out & No-Op Policy Gating

    @Test("Policy disables crash reporting for every opt-out env var, debug build, CI, screenshot, empty DSN, and Settings toggle")
    func optOutAndNoOpGates() {
        let validConfig = CrashReportingConfig(
            dsn: "https://pubkey@sentry.example.com/42",
            component: .gui
        )

        // Release build + valid DSN + enabled => enabled!
        if case .enabled(let dsn) = CrashReportingPolicy.evaluate(
            config: validConfig,
            isEnabled: true,
            environment: [:],
            isDebugBuild: false
        ) {
            #expect(dsn.projectID == "42")
        } else {
            Issue.record("Expected crash reporting to be enabled for valid release config")
        }

        // 1. User toggled Settings off
        #expect(isDisabled(CrashReportingPolicy.evaluate(
            config: validConfig, isEnabled: false, environment: [:], isDebugBuild: false
        )))

        // 2. Empty DSN
        #expect(isDisabled(CrashReportingPolicy.evaluate(
            config: CrashReportingConfig(dsn: ""), isEnabled: true, environment: [:], isDebugBuild: false
        )))

        // 3. Invalid DSN
        #expect(isDisabled(CrashReportingPolicy.evaluate(
            config: CrashReportingConfig(dsn: "not-a-valid-dsn"), isEnabled: true, environment: [:], isDebugBuild: false
        )))

        // 4. DEBUG build without explicit test opt-in
        #expect(isDisabled(CrashReportingPolicy.evaluate(
            config: validConfig, isEnabled: true, environment: [:], isDebugBuild: true
        )))

        // 5. DEBUG build WITH explicit testable configuration injection => enabled
        let testDebugConfig = CrashReportingConfig(
            dsn: "https://pubkey@sentry.example.com/42",
            component: .gui,
            allowInDebugBuild: true
        )
        #expect(!isDisabled(CrashReportingPolicy.evaluate(
            config: testDebugConfig, isEnabled: true, environment: [:], isDebugBuild: true
        )))

        // 6. All opt-out / CI / screenshot environment variables
        let blockingEnvs: [[String: String]] = [
            ["DO_NOT_TRACK": "1"],
            ["AFTERTALK_NO_TELEMETRY": "1"],
            ["AFTERTALK_NO_CRASH_REPORTS": "1"],
            ["CI": "true"],
            ["CI": "1"],
            ["AFTERTALK_CAPTURE_DIR": "/tmp/shots"],
            ["AFTERTALK_SCREENSHOT_MODE": "1"],
            ["AFTERTALK_WAYLAND_DEMO": "1"],
            ["AFTERTALK_IDLE_PURITY_CHECK": "1"],
        ]
        for env in blockingEnvs {
            #expect(isDisabled(CrashReportingPolicy.evaluate(
                config: validConfig, isEnabled: true, environment: env, isDebugBuild: false
            )))
        }
    }

    @Test("UserDefaultsCrashReportingPreferencesStore defaults to enabled and mirrors to shared App Group suite")
    func preferencesStorePersistenceAndMirroring() {
        let primarySuite = "com.codebutler.aftertalk.crash.primary.\(UUID().uuidString)"
        let sharedSuite = "com.codebutler.aftertalk.crash.shared.\(UUID().uuidString)"
        let primaryDefaults = UserDefaults(suiteName: primarySuite)!
        let sharedDefaults = UserDefaults(suiteName: sharedSuite)!
        defer {
            primaryDefaults.removePersistentDomain(forName: primarySuite)
            sharedDefaults.removePersistentDomain(forName: sharedSuite)
        }

        var appStore = UserDefaultsCrashReportingPreferencesStore(
            defaults: primaryDefaults,
            sharedSuiteName: sharedSuite
        )
        #expect(appStore.isCrashReportingEnabled == true)

        appStore.isCrashReportingEnabled = false
        #expect(appStore.isCrashReportingEnabled == false)

        // A separate extension-domain store pointing at the same shared App Group suite sees `false`.
        let extSuite = "com.codebutler.aftertalk.crash.ext.\(UUID().uuidString)"
        let extDefaults = UserDefaults(suiteName: extSuite)!
        defer { extDefaults.removePersistentDomain(forName: extSuite) }

        let extStore = UserDefaultsCrashReportingPreferencesStore(
            defaults: extDefaults,
            sharedSuiteName: sharedSuite
        )
        #expect(extStore.isCrashReportingEnabled == false)
    }

    @Test("Default built-in Sentry DSN parses cleanly for codebutler/aftertalk while staying disabled in DEBUG builds")
    func defaultSentryDSNIsValidAndRespectsDebugGate() throws {
        let dsn = try SentryDSN(parsing: CrashReportingConfig.defaultDSN)
        #expect(dsn.scheme == "https")
        #expect(dsn.host == "o4512674681847808.ingest.us.sentry.io")
        #expect(dsn.projectID == "4512674687942656")

        // Even with the real default DSN baked in, DEBUG builds must stay a strict no-op.
        #expect(isDisabled(CrashReportingPolicy.evaluate(
            config: CrashReportingConfig(),
            isEnabled: true,
            environment: [:],
            isDebugBuild: true
        )))
    }

    @Test("A program without a bundle reports the version it is given")
    func versionWithoutBundle() {
        #expect(CrashReportingConfig.forComponent(.cli, appVersion: "9.8.7", infoDictionary: nil).releaseName.contains("9.8.7"))
        let bundle = ["CFBundleShortVersionString": "1.2.3"]
        #expect(CrashReportingConfig.forComponent(.fskitExtension, infoDictionary: bundle).releaseName.contains("1.2.3"))
    }

    @Test("CrashReportingService is a strict no-op when unconfigured or opted out")
    func serviceNoOpWhenUnconfigured() {
        let service = CrashReportingService()
        let result = service.startIfAllowed(
            config: CrashReportingConfig(dsn: ""),
            store: InMemoryCrashReportingPreferencesStore(isCrashReportingEnabled: true),
            environment: [:],
            isDebugBuild: false
        )
        if case .disabled = result {
            #expect(service.isActive == false)
        } else {
            Issue.record("Expected .disabled for empty DSN, got \(result)")
        }
    }

    @Test("Turning crash reporting on mid-session starts it, under the rules seen at launch")
    func enablingMidSessionStartsReporting() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = CrashReportingConfig(dsn: "https://key@example.invalid/1", cacheDirectoryURL: directory)
        let off = InMemoryCrashReportingPreferencesStore(isCrashReportingEnabled: false)

        let service = CrashReportingService()
        let start = service.startIfAllowed(
            config: config, store: off, environment: [:], isDebugBuild: false,
            linuxUploadTransport: StubEnvelopeTransport(statusCode: 200)
        )
        #expect(start != .started(backend: .linuxSignalHandler))
        #expect(!service.isActive)
        service.setEnabled(true, store: off)
        #expect(service.isActive)
        service.setEnabled(false, store: off)
        #expect(!service.isActive)

        // An environment opt-out present at launch still wins over the setting.
        let optedOut = CrashReportingService()
        _ = optedOut.startIfAllowed(config: config, store: off, environment: ["DO_NOT_TRACK": "1"], isDebugBuild: false)
        optedOut.setEnabled(true, store: off)
        #expect(!optedOut.isActive)
    }

    #if os(Linux)
    @Test("A crash with the handler installed still ends the process by signal")
    func crashHandlerPreservesSignalStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // Exit tests run their body in a child process, so the abort() below ends only that child.
        await #expect(processExitsWith: .signal(SIGABRT)) { [path = directory.path as String] in
            let service = CrashReportingService()
            _ = service.startIfAllowed(
                config: CrashReportingConfig(
                    dsn: "https://key@example.invalid/1",
                    cacheDirectoryURL: URL(fileURLWithPath: path)
                ),
                store: InMemoryCrashReportingPreferencesStore(isCrashReportingEnabled: true),
                environment: [:],
                isDebugBuild: false,
                linuxUploadTransport: StubEnvelopeTransport(statusCode: 200)
            )
            guard service.isActive else { exit(3) }
            abort()
        }
        let reports = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(reports.contains { $0.hasSuffix(".crash") })
    }

    @Test("When two threads crash together, the first report is still complete")
    func twoCrashesAtOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(processExitsWith: .signal(SIGSEGV)) { [path = directory.path as String] in
            let service = CrashReportingService()
            _ = service.startIfAllowed(
                config: CrashReportingConfig(
                    dsn: "https://key@example.invalid/1",
                    cacheDirectoryURL: URL(fileURLWithPath: path)
                ),
                store: InMemoryCrashReportingPreferencesStore(isCrashReportingEnabled: true),
                environment: [:],
                isDebugBuild: false,
                linuxUploadTransport: StubEnvelopeTransport(statusCode: 200)
            )
            guard service.isActive else { exit(3) }
            for _ in 0..<4 {
                // Not SIGABRT, which threads that Dispatch started, and theirs, block.
                Thread { raise(SIGSEGV) }.start()
            }
            try? await Task.sleep(for: .seconds(30))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".crash") }
        #expect(names.count == 1)
        let record = try String(contentsOf: directory.appendingPathComponent(try #require(names.first)), encoding: .utf8)
        #expect(record.hasSuffix("END\n"))
    }

    // The sanitizers need their own pthread_create(), so there only the main thread is covered.
    @Test("A stack overflow on a thread started by Dispatch is recorded")
    func stackOverflowOnWorkerThread() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(processExitsWith: .signal(SIGSEGV)) { [path = directory.path as String] in
            let service = CrashReportingService()
            _ = service.startIfAllowed(
                config: CrashReportingConfig(
                    dsn: "https://key@example.invalid/1",
                    cacheDirectoryURL: URL(fileURLWithPath: path)
                ),
                store: InMemoryCrashReportingPreferencesStore(isCrashReportingEnabled: true),
                environment: [:],
                isDebugBuild: false,
                linuxUploadTransport: StubEnvelopeTransport(statusCode: 200)
            )
            guard service.isActive else { exit(3) }
            DispatchQueue(label: "overflow").async { print(recurseForever(0)) }
            try? await Task.sleep(for: .seconds(30))
        }
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasSuffix(".crash") })
        let record = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        #expect(record.contains("SIGNAL_NAME=SIGSEGV"))
        #expect(record.hasSuffix("END\n"))
    }
    #endif

    // MARK: - PendingCrashUploader End-to-End Loopback HTTP Tests

    #if !os(WASI)
    @Test("Uploading the reports listed at launch leaves a report written afterwards alone")
    func uploaderIgnoresReportsWrittenAfterLaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Both files are truncated, as a report is while the signal handler is still writing it.
        let earlier = directory.appendingPathComponent("crash-1-1-0.crash")
        try Data("partial".utf8).write(to: earlier)
        let listed = PendingCrashUploader.pendingCrashFiles(in: directory)
        let later = directory.appendingPathComponent("crash-2-2-0.crash")
        try Data("partial".utf8).write(to: later)

        let uploader = PendingCrashUploader(
            crashDirectory: directory,
            dsn: try SentryDSN(parsing: "https://key@example.invalid/1"),
            environment: "test",
            transport: StubEnvelopeTransport(statusCode: 200)
        )
        let summary = await uploader.uploadPendingCrashes(files: listed)
        #expect(summary.deletedCorrupt == 1)
        #expect(!FileManager.default.fileExists(atPath: earlier.path))
        #expect(FileManager.default.fileExists(atPath: later.path))
    }

    @Test("PendingCrashUploader uploads scrubbed Sentry Envelope over HTTP, cleans expired/corrupt files, and removes uploaded files")
    func pendingCrashUploaderEndToEnd() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-crash-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_766_765_500)

        // 1. Valid pending crash file containing user home path PII
        let validFile = tempDir.appendingPathComponent("crash-100-1.crash")
        let validContent = """
        FORMAT=1
        TIMESTAMP=1766765400
        SIGNAL=6
        SIGNAL_NAME=SIGABRT
        COMPONENT=cli
        APP_VERSION=1.0.0
        BUILD_NUMBER=12
        OS=Debian GNU/Linux 12
        ARCH=arm64
        FRAMES_RAW:
        0x401234
        FRAMES_SYMBOLS:
        /home/pi/AfterTalk/aft(_s3aft4mainyyF+0x10) [0x401234]
        END
        """
        try validContent.write(to: validFile, atomically: true, encoding: .utf8)

        // 2. Expired pending crash file (10 days old)
        let expiredFile = tempDir.appendingPathComponent("crash-100-2.crash")
        let expiredContent = """
        FORMAT=1
        TIMESTAMP=1765000000
        SIGNAL=11
        SIGNAL_NAME=SIGSEGV
        COMPONENT=cli
        APP_VERSION=1.0.0
        OS=Linux
        ARCH=arm64
        END
        """
        try expiredContent.write(to: expiredFile, atomically: true, encoding: .utf8)

        // 3. Corrupt pending crash file
        let corruptFile = tempDir.appendingPathComponent("crash-100-3.crash")
        try "NOT_A_VALID_CRASH_FILE".write(to: corruptFile, atomically: true, encoding: .utf8)

        let server = try await LoopbackSentryServer.start(statusCode: 200)
        defer { Task { await server.stop() } }

        let dsn = try SentryDSN(parsing: "http://testpublickey@127.0.0.1:\(server.port)/42")
        let uploader = PendingCrashUploader(
            crashDirectory: tempDir,
            dsn: dsn,
            environment: "production",
            // Not under test here. Under ThreadSanitizer in CI the whole process can stall for
            // several seconds at startup, and 5 s once expired before the request was sent.
            timeoutSeconds: 30,
            maxAgeSeconds: 7 * 24 * 60 * 60,
            maxRetries: 3
        )

        let summary = await uploader.uploadPendingCrashes(now: now)
        #expect(summary.uploaded == 1)
        #expect(summary.deletedExpired == 1)
        #expect(summary.deletedCorrupt == 1)
        #expect(summary.retried == 0)

        // Directory should now be completely empty.
        let remaining = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(remaining.isEmpty)

        // Verify exact wire request received by loopback Sentry server.
        let requests = await server.capturedRequests()
        #expect(requests.count == 1)
        let req = try #require(requests.first)
        #expect(req.method == "POST")
        #expect(req.uri == "/api/42/envelope/")
        #expect(req.contentType == "application/x-sentry-envelope")
        #expect(req.sentryAuth?.contains("sentry_key=testpublickey") == true)

        let bodyText = try #require(String(data: req.body, encoding: .utf8))
        #expect(!bodyText.contains("/home/pi"))
        #expect(bodyText.contains("~/AfterTalk/aft"))
        #expect(bodyText.contains("SIGABRT"))
    }

    @Test("When crash reporting is turned off, no more reports are sent, and they are kept")
    func uploadStops() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let report = "FORMAT=1\nTIMESTAMP=\(Int(Date().timeIntervalSince1970))\nSIGNAL=11\nSIGNAL_NAME=SIGSEGV\nCOMPONENT=gui\nAPP_VERSION=1\nOS=Linux\nARCH=x86_64\nEND\n"
        for number in 1...3 { try Data(report.utf8).write(to: directory.appendingPathComponent("crash-\(number)-1-0.crash")) }
        let transport = CancellingTransport()
        let uploader = PendingCrashUploader(
            crashDirectory: directory, dsn: try SentryDSN(parsing: "https://key@example.invalid/1"), environment: "test", transport: transport)
        let summary = await Task { await uploader.uploadPendingCrashes() }.value
        #expect(summary == PendingCrashUploadSummary())
        #expect(await transport.posts == 1)
        // No marks for failed tries either.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3)
    }

    @Test("PendingCrashUploader tracks transient 503 retries and discards after maxRetries")
    func pendingCrashUploaderBoundedRetries() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-crash-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_766_765_500)
        let crashFile = tempDir.appendingPathComponent("crash-200-1.crash")
        try """
        FORMAT=1
        TIMESTAMP=1766765450
        SIGNAL=11
        SIGNAL_NAME=SIGSEGV
        COMPONENT=gui
        APP_VERSION=1.0.0
        OS=Ubuntu 24.04
        ARCH=x86_64
        END
        """.write(to: crashFile, atomically: true, encoding: .utf8)

        let failingTransport = StubEnvelopeTransport(statusCode: 503)
        let dsn = try SentryDSN(parsing: "https://key@sentry.example.com/1")
        let uploader = PendingCrashUploader(
            crashDirectory: tempDir,
            dsn: dsn,
            environment: "production",
            maxRetries: 2,
            transport: failingTransport
        )

        // Attempt 1: kept for retry
        let first = await uploader.uploadPendingCrashes(now: now)
        #expect(first.retried == 1)
        #expect(first.deletedMaxRetries == 0)
        #expect(FileManager.default.fileExists(atPath: crashFile.path))

        // Attempt 2: hits maxRetries (2), both .crash and .retries deleted
        let second = await uploader.uploadPendingCrashes(now: now)
        #expect(second.retried == 0)
        #expect(second.deletedMaxRetries == 1)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(remaining.isEmpty)
    }
    #endif

    // MARK: - Helpers

    private func isDisabled(_ decision: CrashReportingPolicy.Decision) -> Bool {
        if case .disabled = decision { return true }
        return false
    }
}

// MARK: - Test Stubs & Loopback Sentry HTTP Server

private struct StubEnvelopeTransport: SentryEnvelopeTransport, Sendable {
    let statusCode: Int

    func postEnvelope(
        _ body: Data,
        to url: URL,
        sentryAuthHeader: String,
        timeoutSeconds: Int
    ) async throws -> Int {
        statusCode
    }
}

#if !os(WASI)
/// Crash reporting is turned off while it sends the first report.
private actor CancellingTransport: SentryEnvelopeTransport {
    private(set) var posts = 0
    func postEnvelope(_ body: Data, to url: URL, sentryAuthHeader: String, timeoutSeconds: Int) async throws -> Int {
        posts += 1
        withUnsafeCurrentTask { $0?.cancel() }
        throw CancellationError()
    }
}

private struct CapturedEnvelopeRequest: Sendable {
    let method: String
    let uri: String
    let contentType: String?
    let sentryAuth: String?
    let body: Data
}

private actor EnvelopeRequestRecorder {
    private var requests: [CapturedEnvelopeRequest] = []

    func append(_ req: CapturedEnvelopeRequest) {
        requests.append(req)
    }

    func all() -> [CapturedEnvelopeRequest] {
        requests
    }
}

private final class LoopbackSentryServer: @unchecked Sendable {
    let port: Int
    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let recorder: EnvelopeRequestRecorder

    private init(port: Int, group: MultiThreadedEventLoopGroup, channel: any Channel, recorder: EnvelopeRequestRecorder) {
        self.port = port
        self.group = group
        self.channel = channel
        self.recorder = recorder
    }

    static func start(statusCode: UInt) async throws -> LoopbackSentryServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let recorder = EnvelopeRequestRecorder()
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(LoopbackSentryHandler(statusCode: statusCode, recorder: recorder))
                }
            }
        let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        guard let boundPort = channel.localAddress?.port else {
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            throw CrashReportingError.transportError("Failed to bind loopback port")
        }
        return LoopbackSentryServer(port: boundPort, group: group, channel: channel, recorder: recorder)
    }

    func capturedRequests() async -> [CapturedEnvelopeRequest] {
        await recorder.all()
    }

    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
}

private final class LoopbackSentryHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let statusCode: UInt
    private let recorder: EnvelopeRequestRecorder
    private var head: HTTPRequestHead?
    private var bodyData = Data()

    init(statusCode: UInt, recorder: EnvelopeRequestRecorder) {
        self.statusCode = statusCode
        self.recorder = recorder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            bodyData = Data()
        case .body(var buffer):
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                bodyData.append(contentsOf: bytes)
            }
        case .end:
            if let head {
                let captured = CapturedEnvelopeRequest(
                    method: head.method.rawValue,
                    uri: head.uri,
                    contentType: head.headers.first(name: "Content-Type"),
                    sentryAuth: head.headers.first(name: "X-Sentry-Auth"),
                    body: bodyData
                )
                let recorder = self.recorder
                let responseStatus = HTTPResponseStatus(statusCode: Int(statusCode))
                let respBody = Data("{\"id\":\"ok\"}".utf8)
                let eventLoop = context.eventLoop
                let channel = context.channel
                Task {
                    await recorder.append(captured)
                    eventLoop.execute {
                        var headers = HTTPHeaders()
                        headers.add(name: "Content-Type", value: "application/json")
                        headers.add(name: "Content-Length", value: "\(respBody.count)")
                        headers.add(name: "Connection", value: "close")
                        let responseHead = HTTPResponseHead(version: .http1_1, status: responseStatus, headers: headers)
                        channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
                        var outBuf = channel.allocator.buffer(capacity: respBody.count)
                        outBuf.writeBytes(respBody)
                        channel.write(HTTPServerResponsePart.body(.byteBuffer(outBuf)), promise: nil)
                        channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
                            channel.close(promise: nil)
                        }
                    }
                }
            }
        }
    }
}
#endif

#if os(Linux)
/// Needs more stack than there is. Not optimized: in a release build it becomes a loop.
@_optimize(none)
private func recurseForever(_ depth: Int) -> Int {
    depth < 0 ? depth : recurseForever(depth + 1) &+ depth
}
#endif
