// TelemetryClientTests.swift
// AfterTalkClientTests
//
// Unit and loopback HTTP transport tests for AfterTalk's cross-platform
// TelemetryDeck Ingest API v3 client.

import Foundation
import Testing
import Utilities
@testable import AfterTalkClient
#if !os(WASI)
import NIOCore
import NIOHTTP1
import NIOPosix
#endif

@Suite("TelemetryDeck Ingest API v3 Client")
struct TelemetryClientTests {

    // MARK: - Configuration & Endpoint Validation

    @Test("Default AfterTalk configuration targets com.codebutler namespace and app ID")
    func defaultConfiguration() throws {
        let config = TelemetryConfig.afterTalk
        #expect(config.appID == "1D260624-EF41-4597-B670-4B77114BAC0B")
        #expect(config.namespace == "com.codebutler")

        let endpoint = try config.validatedEndpointURL()
        #expect(endpoint.absoluteString == "https://nom.telemetrydeck.com/v3/com.codebutler/")
    }

    @Test("Endpoint validation rejects empty appID, reserved 'w' namespace, and invalid chars")
    func endpointValidationRejectsInvalidConfigs() {
        #expect(throws: TelemetryError.self) {
            _ = try TelemetryConfig(appID: "   ", namespace: "com.codebutler").validatedEndpointURL()
        }
        #expect(throws: TelemetryError.self) {
            _ = try TelemetryConfig(appID: "ABC", namespace: "").validatedEndpointURL()
        }
        #expect(throws: TelemetryError.self) {
            _ = try TelemetryConfig(appID: "ABC", namespace: "w").validatedEndpointURL()
        }
        #expect(throws: TelemetryError.self) {
            _ = try TelemetryConfig(appID: "ABC", namespace: "bad/namespace").validatedEndpointURL()
        }
    }

    // MARK: - User ID Hashing & Persistence

    @Test("SHA-256 user identifier hashing matches FIPS 180-4 test vector")
    func sha256Hashing() {
        // SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
        #expect(
            TelemetryClient.hashUserIdentifier("abc")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        #expect(
            TelemetryClient.hashUserIdentifier("ab", salt: "c")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    @Test("Install UUID persists across events and resets when telemetry is disabled")
    func installIdentifierPersistenceAndReset() async {
        let store = InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: nil)
        let client = TelemetryClient(config: .afterTalk, store: store)

        let firstEvent = await client.makeAppOpenedEvent(isTestMode: false)
        let secondEvent = await client.makeAppOpenedEvent(isTestMode: false)

        // Same install => identical hashed clientUser, distinct per-launch sessionID.
        #expect(!firstEvent.clientUser.isEmpty)
        #expect(firstEvent.clientUser.count == 64)
        #expect(firstEvent.clientUser == secondEvent.clientUser)
        #expect(firstEvent.sessionID != secondEvent.sessionID)

        // Disabling resets stored install UUID so re-enabling starts fresh.
        await client.setEnabled(false)
        #expect(await client.isEnabled() == false)

        await client.setEnabled(true)
        #expect(await client.isEnabled() == true)

        let postResetEvent = await client.makeAppOpenedEvent(isTestMode: false)
        #expect(postResetEvent.clientUser != firstEvent.clientUser)
    }

    @Test("Turning it off in one program turns it off in the others of the same user")
    func optOutReachesOtherPrograms() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func store(_ name: String) -> UserDefaultsTelemetryPreferencesStore {
            UserDefaultsTelemetryPreferencesStore(
                defaults: UserDefaults(suiteName: "\(name).\(folder.lastPathComponent)")!,
                optOut: OptOutMarker(name: OptOutMarker.telemetryName, directory: folder)
            )
        }
        var app = store("app")
        let command = store("aft")
        #expect(app.isTelemetryEnabled && command.isTelemetryEnabled)
        app.isTelemetryEnabled = false
        #expect(!app.isTelemetryEnabled && !command.isTelemetryEnabled)
        app.isTelemetryEnabled = true
        #expect(app.isTelemetryEnabled && command.isTelemetryEnabled)
    }

    @Test("UserDefaults store defaults to enabled and persists toggle + install UUID")
    func userDefaultsStoreBehavior() {
        let suiteName = "com.codebutler.aftertalk.telemetry.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var store = UserDefaultsTelemetryPreferencesStore(defaults: defaults)
        #expect(store.isTelemetryEnabled == true)
        #expect(store.installIdentifier == nil)

        let firstID = store.getOrCreateInstallIdentifier()
        #expect(!firstID.isEmpty)
        #expect(store.getOrCreateInstallIdentifier() == firstID)

        store.isTelemetryEnabled = false
        store.resetInstallIdentifier()
        #expect(store.isTelemetryEnabled == false)
        #expect(store.installIdentifier == nil)
    }

    // MARK: - TelemetryDeck Ingest API v3 Wire Format

    @Test("Event encodes as flat TelemetryDeck Ingest API v3 JSON array without nested payload")
    func v3JSONWireFormat() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_765_400.125) // 2025-12-26T16:10:00.125Z
        let context = TelemetryDeviceContext(
            operatingSystem: "macOS",
            platform: "macOS",
            systemVersion: "macOS 26.0.0",
            systemMajorVersion: "macOS 26",
            systemMajorMinorVersion: "macOS 26.0",
            architecture: "arm64",
            appVersion: "1.2.3",
            buildNumber: "42",
            isDebug: false
        )
        var params = context.telemetryParameters()
        params["Invalid Key/Name"] = .string("sanitized")

        let event = TelemetryEvent(
            appID: TelemetryConfig.defaultAppID,
            clientUser: TelemetryClient.hashUserIdentifier("install-123"),
            type: TelemetryEvent.sessionStartedType,
            sessionID: "SESSION-0001",
            receivedAt: fixedDate,
            isTestMode: false,
            parameters: params
        )

        let data = try TelemetryEvent.encodeBatchJSON([event])
        let decoded = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        let obj = try #require(decoded?.first)

        #expect(decoded?.count == 1)
        #expect(obj["payload"] == nil) // Flat v3 format (no nested v2 payload dictionary)
        #expect(obj["appID"] as? String == "1D260624-EF41-4597-B670-4B77114BAC0B")
        #expect(obj["clientUser"] as? String == TelemetryClient.hashUserIdentifier("install-123"))
        #expect(obj["type"] as? String == "TelemetryDeck.Session.started")
        #expect(obj["sessionID"] as? String == "SESSION-0001")
        #expect(obj["isTestMode"] as? String == "false")
        #expect(obj["receivedAt"] as? String == "2025-12-26T16:10:00.125Z")
        #expect(obj["TelemetryDeck.AppInfo.version"] as? String == "1.2.3")
        #expect(obj["TelemetryDeck.AppInfo.buildNumber"] as? String == "42")
        #expect(obj["TelemetryDeck.AppInfo.versionAndBuildNumber"] as? String == "1.2.3 42")
        #expect(obj["TelemetryDeck.Device.operatingSystem"] as? String == "macOS")
        #expect(obj["TelemetryDeck.Device.platform"] as? String == "macOS")
        #expect(obj["TelemetryDeck.Device.systemVersion"] as? String == "macOS 26.0.0")
        #expect(obj["TelemetryDeck.Device.systemMajorVersion"] as? String == "macOS 26")
        #expect(obj["TelemetryDeck.Device.systemMajorMinorVersion"] as? String == "macOS 26.0")
        #expect(obj["TelemetryDeck.Device.architecture"] as? String == "arm64")
        #expect(obj["TelemetryDeck.RunContext.isDebug"] as? Bool == false)
        // Disallowed characters in custom keys are sanitized to `_`.
        #expect(obj["Invalid_Key_Name"] as? String == "sanitized")
        #expect(obj["Invalid Key/Name"] == nil)
    }

    // MARK: - Linux /etc/os-release Parser

    @Test("Linux os-release parser handles Ubuntu, Debian, Arch, quoted escapes, and empty input")
    func linuxOSReleaseParsing() {
        let ubuntu = """
        # Comment line
        PRETTY_NAME="Ubuntu 24.04.1 LTS"
        NAME="Ubuntu"
        VERSION_ID="24.04"
        """
        let u = TelemetryDeviceContext.parseLinuxOSRelease(ubuntu)
        #expect(u.systemVersion == "Ubuntu 24.04")
        #expect(u.majorVersion == "Ubuntu 24")
        #expect(u.majorMinorVersion == "Ubuntu 24.04")

        let debian = """
        NAME="Debian GNU/Linux"
        VERSION_ID="12"
        """
        let d = TelemetryDeviceContext.parseLinuxOSRelease(debian)
        #expect(d.systemVersion == "Debian GNU/Linux 12")
        #expect(d.majorVersion == "Debian GNU/Linux 12")
        #expect(d.majorMinorVersion == "Debian GNU/Linux 12")

        let arch = """
        NAME='Arch Linux'
        ID=arch
        """
        let a = TelemetryDeviceContext.parseLinuxOSRelease(arch)
        #expect(a.systemVersion == "Arch Linux")
        #expect(a.majorVersion == "Arch Linux")
        #expect(a.majorMinorVersion == "Arch Linux")

        let empty = TelemetryDeviceContext.parseLinuxOSRelease("")
        #expect(empty.systemVersion == "Linux")
        #expect(empty.majorVersion == "Linux")
        #expect(empty.majorMinorVersion == "Linux")
    }

    // MARK: - Opt-Out & Environment Policy

    @Test("Environment policy enforces user opt-out, DO_NOT_TRACK, CI, capture, and debug gating")
    func environmentPolicyDecisions() {
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: false, environment: [:], isDebugBuild: false)
                == .skip(reason: "disabled by user preference")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["DO_NOT_TRACK": "1"], isDebugBuild: false)
                == .skip(reason: "disabled by DO_NOT_TRACK")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["AFTERTALK_NO_TELEMETRY": "true"], isDebugBuild: false)
                == .skip(reason: "disabled by AFTERTALK_NO_TELEMETRY")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["CI": "true"], isDebugBuild: false)
                == .skip(reason: "disabled in CI environment")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["AFTERTALK_CAPTURE_DIR": "/tmp/shots"], isDebugBuild: false)
                == .skip(reason: "disabled during screenshot capture")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["AFTERTALK_SCREENSHOT_MODE": "1"], isDebugBuild: false)
                == .skip(reason: "disabled in AFTERTALK_SCREENSHOT_MODE")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["AFTERTALK_WAYLAND_DEMO": "1"], isDebugBuild: false)
                == .skip(reason: "disabled during Wayland demo run")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["AFTERTALK_IDLE_PURITY_CHECK": "1"], isDebugBuild: false)
                == .skip(reason: "disabled during idle purity check")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: [:], isDebugBuild: true)
                == .skip(reason: "disabled in DEBUG build (set AFTERTALK_TELEMETRY_TEST_MODE=1 to test)")
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: ["AFTERTALK_TELEMETRY_TEST_MODE": "1"], isDebugBuild: true)
                == .send(isTestMode: true)
        )
        #expect(
            TelemetryEnvironmentPolicy.evaluate(isEnabled: true, environment: [:], isDebugBuild: false)
                == .send(isTestMode: false)
        )
    }

    // MARK: - End-to-End Loopback HTTP Transport Tests

    #if !os(WASI)
    @Test("NIOTelemetryHTTPTransport posts valid TelemetryDeck v3 request to local loopback server")
    func nioLoopbackDeliverySuccess() async throws {
        let server = try await LoopbackTelemetryServer.start(statusCode: 200, responseBody: "1")
        defer { Task { await server.shutdown() } }

        let config = TelemetryConfig(
            appID: TelemetryConfig.defaultAppID,
            namespace: TelemetryConfig.defaultNamespace,
            apiBaseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            isTestMode: false,
            timeoutSeconds: 5
        )
        let store = InMemoryTelemetryPreferencesStore(
            isTelemetryEnabled: true,
            installIdentifier: "fixed-install-uuid"
        )
        let context = TelemetryDeviceContext(
            operatingSystem: "Linux",
            platform: "Linux",
            systemVersion: "Ubuntu 24.04",
            systemMajorVersion: "Ubuntu 24",
            systemMajorMinorVersion: "Ubuntu 24.04",
            architecture: "x86_64",
            appVersion: "1.0.0",
            isDebug: false
        )
        let client = TelemetryClient(
            config: config,
            store: store,
            transport: NIOTelemetryHTTPTransport(),
            contextProvider: { context },
            sessionIDProvider: { "LOOPBACK-SESSION" }
        )

        let result = await client.sendAppOpenedIfAllowed(environment: [:], isDebugBuild: false)
        #expect(result == .sent(statusCode: 200))

        let received = try #require(await server.lastRequest())
        #expect(received.method == "POST")
        #expect(received.uri == "/v3/com.codebutler/")
        #expect(received.contentType?.lowercased().contains("application/json") == true)

        let decoded = try JSONSerialization.jsonObject(with: received.body) as? [[String: Any]]
        let eventObj = try #require(decoded?.first)
        #expect(eventObj["appID"] as? String == "1D260624-EF41-4597-B670-4B77114BAC0B")
        #expect(eventObj["type"] as? String == "TelemetryDeck.Session.started")
        #expect(eventObj["sessionID"] as? String == "LOOPBACK-SESSION")
        #expect(eventObj["clientUser"] as? String == TelemetryClient.hashUserIdentifier("fixed-install-uuid"))
        #expect(eventObj["isTestMode"] as? String == "false")
        #expect(eventObj["TelemetryDeck.Device.operatingSystem"] as? String == "Linux")
        #expect(eventObj["TelemetryDeck.Device.systemVersion"] as? String == "Ubuntu 24.04")
        #expect(eventObj["TelemetryDeck.Device.architecture"] as? String == "x86_64")
        #expect(eventObj["TelemetryDeck.AppInfo.version"] as? String == "1.0.0")
    }

    @Test("NIOTelemetryHTTPTransport handles HTTP 422 errors without throwing")
    func nioLoopbackDeliveryHTTP422() async throws {
        let server = try await LoopbackTelemetryServer.start(statusCode: 422, responseBody: "invalid")
        defer { Task { await server.shutdown() } }

        let config = TelemetryConfig(
            appID: TelemetryConfig.defaultAppID,
            namespace: TelemetryConfig.defaultNamespace,
            apiBaseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            timeoutSeconds: 5
        )
        let client = TelemetryClient(
            config: config,
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true),
            transport: NIOTelemetryHTTPTransport()
        )

        let result = await client.sendAppOpenedIfAllowed(environment: [:], isDebugBuild: false)
        #expect(result == .failed("HTTP 422"))
    }

    @Test("Opted-out client never opens a network connection")
    func optedOutNeverConnects() async throws {
        let server = try await LoopbackTelemetryServer.start(statusCode: 200, responseBody: "1")
        defer { Task { await server.shutdown() } }

        let config = TelemetryConfig(
            appID: TelemetryConfig.defaultAppID,
            namespace: TelemetryConfig.defaultNamespace,
            apiBaseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            timeoutSeconds: 5
        )
        let client = TelemetryClient(
            config: config,
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: false),
            transport: NIOTelemetryHTTPTransport()
        )

        let result = await client.sendAppOpenedIfAllowed(environment: [:], isDebugBuild: false)
        #expect(result == .skipped(reason: "disabled by user preference"))
        #expect(await server.lastRequest() == nil)
    }

    #if os(macOS)
    @Test("URLSessionTelemetryHTTPTransport delivers valid TelemetryDeck v3 POST on macOS")
    func urlSessionLoopbackDeliverySuccess() async throws {
        let server = try await LoopbackTelemetryServer.start(statusCode: 200, responseBody: "1")
        defer { Task { await server.shutdown() } }

        let config = TelemetryConfig(
            appID: TelemetryConfig.defaultAppID,
            namespace: TelemetryConfig.defaultNamespace,
            apiBaseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            timeoutSeconds: 5
        )
        let client = TelemetryClient(
            config: config,
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: "mac-uuid"),
            transport: URLSessionTelemetryHTTPTransport()
        )

        let result = await client.sendAppOpenedIfAllowed(environment: [:], isDebugBuild: false)
        #expect(result == .sent(statusCode: 200))

        let received = try #require(await server.lastRequest())
        #expect(received.method == "POST")
        #expect(received.uri == "/v3/com.codebutler/")
    }
    #endif

    // MARK: - 24-Hour Heartbeat & Surface Tests

    @Test("Default heartbeat interval is 24 hours (86,400 seconds)")
    func defaultHeartbeatIntervalIs24Hours() {
        #expect(TelemetryClient.defaultHeartbeatInterval == .seconds(86_400))
    }

    @Test("Surface parameter (gui vs cli-server) encodes cleanly on launch and heartbeat with zero PII")
    func surfaceParameterEncodesCleanlyWithZeroPII() throws {
        let context = TelemetryDeviceContext(
            operatingSystem: "macOS",
            platform: "macOS",
            systemVersion: "macOS 26.0.0",
            systemMajorVersion: "macOS 26",
            systemMajorMinorVersion: "macOS 26.0",
            architecture: "arm64",
            appVersion: "1.2.3",
            isDebug: false
        )

        let guiParams = context.telemetryParameters()
        #expect(guiParams["surface"] == .string("gui"))

        let cliContext = TelemetryDeviceContext(
            operatingSystem: "Linux",
            platform: "Linux",
            systemVersion: "Ubuntu 24.04",
            systemMajorVersion: "Ubuntu 24",
            systemMajorMinorVersion: "Ubuntu 24.04",
            architecture: "x86_64",
            appVersion: "1.2.3",
            isDebug: false,
            surface: .cliServer
        )
        let cliEvent = TelemetryEvent(
            appID: TelemetryConfig.defaultAppID,
            clientUser: TelemetryClient.hashUserIdentifier("cli-install-id"),
            type: TelemetryEvent.heartbeatType,
            sessionID: "CLI-HB-1",
            isTestMode: false,
            parameters: cliContext.telemetryParameters()
        )

        let data = try TelemetryEvent.encodeBatchJSON([cliEvent])
        let decoded = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        let obj = try #require(decoded?.first)

        #expect(obj["type"] as? String == "app.heartbeat")
        #expect(obj["surface"] as? String == "cli-server")
        // Verify strictly coarse keys only — no hostnames, usernames, IPs, paths, or CLI args.
        let allowedKeys: Set<String> = [
            "appID",
            "clientUser",
            "receivedAt",
            "type",
            "sessionID",
            "isTestMode",
            "surface",
            "TelemetryDeck.AppInfo.version",
            "TelemetryDeck.Device.operatingSystem",
            "TelemetryDeck.Device.platform",
            "TelemetryDeck.Device.systemVersion",
            "TelemetryDeck.Device.systemMajorVersion",
            "TelemetryDeck.Device.systemMajorMinorVersion",
            "TelemetryDeck.Device.architecture",
            "TelemetryDeck.RunContext.isDebug",
        ]
        #expect(Set(obj.keys) == allowedKeys)
    }

    @Test("Heartbeat sends periodically at configured interval and stops cleanly on stopHeartbeat()")
    func heartbeatPeriodicSendingAndCleanStop() async throws {
        let transport = RecordingTelemetryTransport()
        let client = TelemetryClient(
            config: TelemetryConfig(isTestMode: false),
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: "hb-uuid"),
            transport: transport,
            surface: .gui
        )

        let tickCounter = TickWaiter(target: 3)
        await client.startHeartbeat(
            interval: .milliseconds(20),
            environmentProvider: { [:] },
            isDebugBuild: false,
            onTick: { result in
                if case .sent = result {
                    await tickCounter.record()
                }
            }
        )
        #expect(await client.isHeartbeatRunning == true)

        await tickCounter.wait()
        await client.stopHeartbeat()
        #expect(await client.isHeartbeatRunning == false)

        let countAtStop = await transport.requestCount()
        #expect(countAtStop >= 3)

        // Wait several intervals after stopping and confirm no additional requests fire.
        try await Task.sleep(for: .milliseconds(80))
        #expect(await transport.requestCount() == countAtStop)

        // Verify payload shape of emitted heartbeat events.
        let payloads = await transport.decodedEvents()
        let first = try #require(payloads.first)
        #expect(first["type"] == .string(TelemetryEvent.heartbeatType))
        #expect(first["surface"] == .string("gui"))
        #expect(first["clientUser"] == .string(TelemetryClient.hashUserIdentifier("hb-uuid")))
    }

    @Test("Disabling telemetryEnabled mid-run immediately suppresses subsequent heartbeat ticks")
    func disablingTelemetryMidRunSuppressesHeartbeats() async throws {
        let transport = RecordingTelemetryTransport()
        let client = TelemetryClient(
            config: TelemetryConfig(isTestMode: false),
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: "midrun-uuid"),
            transport: transport,
            surface: .gui
        )

        let firstTickWaiter = TickWaiter(target: 1)
        let skippedWaiter = TickWaiter(target: 2)
        await client.startHeartbeat(
            interval: .milliseconds(20),
            environmentProvider: { [:] },
            isDebugBuild: false,
            onTick: { result in
                switch result {
                case .sent:
                    await firstTickWaiter.record()
                case .skipped(let reason) where reason == "disabled by user preference":
                    await skippedWaiter.record()
                default:
                    break
                }
            }
        )

        await firstTickWaiter.wait()
        await client.setEnabled(false)
        let countAfterDisable = await transport.requestCount()

        // Wait for at least two post-disable ticks to be evaluated and skipped.
        await skippedWaiter.wait()
        await client.stopHeartbeat()

        // Zero additional network requests after opt-out.
        #expect(await transport.requestCount() == countAfterDisable)
    }

    @Test("Environment guards suppress heartbeat completely (DO_NOT_TRACK, AFTERTALK_NO_TELEMETRY, CAPTURE, SCREENSHOT, IDLE_PURITY, CI)")
    func environmentGuardsSuppressHeartbeat() async throws {
        let suppressedEnvironments: [(String, [String: String])] = [
            ("DO_NOT_TRACK", ["DO_NOT_TRACK": "1"]),
            ("AFTERTALK_NO_TELEMETRY", ["AFTERTALK_NO_TELEMETRY": "1"]),
            ("AFTERTALK_CAPTURE_DIR", ["AFTERTALK_CAPTURE_DIR": "/tmp/shots"]),
            ("AFTERTALK_SCREENSHOT_MODE", ["AFTERTALK_SCREENSHOT_MODE": "1"]),
            ("AFTERTALK_IDLE_PURITY_CHECK", ["AFTERTALK_IDLE_PURITY_CHECK": "1"]),
            ("CI", ["CI": "true"]),
        ]

        for (_, env) in suppressedEnvironments {
            let transport = RecordingTelemetryTransport()
            let client = TelemetryClient(
                config: TelemetryConfig(isTestMode: false),
                store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: "env-uuid"),
                transport: transport,
                surface: .cliServer
            )

            // Direct single-tick check
            let direct = await client.sendHeartbeatIfAllowed(environment: env, isDebugBuild: false)
            if case .skipped = direct {
                // expected
            } else {
                Issue.record("Expected heartbeat skip for env \(env), got \(direct)")
            }

            // Periodic heartbeat loop check
            let skipWaiter = TickWaiter(target: 2)
            await client.startHeartbeat(
                interval: .milliseconds(15),
                environmentProvider: { env },
                isDebugBuild: false,
                onTick: { result in
                    if case .skipped = result {
                        await skipWaiter.record()
                    }
                }
            )
            await skipWaiter.wait()
            await client.stopHeartbeat()

            #expect(await transport.requestCount() == 0)
        }
    }

    @Test("Idempotent startHeartbeat() never creates duplicate timers")
    func startHeartbeatIsIdempotent() async throws {
        let transport = RecordingTelemetryTransport()
        let sleepRecorder = SleepInvocationCounter()
        let client = TelemetryClient(
            config: TelemetryConfig(isTestMode: false),
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: "idem-uuid"),
            transport: transport,
            surface: .gui,
            sleep: { duration in
                await sleepRecorder.recordStart()
                do {
                    try await Task.sleep(for: duration)
                    await sleepRecorder.recordEnd()
                } catch {
                    await sleepRecorder.recordEnd()
                    throw error
                }
            }
        )

        let twoTicks = TickWaiter(target: 2)
        // Call startHeartbeat multiple times concurrently/sequentially.
        await client.startHeartbeat(
            interval: .milliseconds(25),
            environmentProvider: { [:] },
            isDebugBuild: false,
            onTick: { _ in await twoTicks.record() }
        )
        await client.startHeartbeat(
            interval: .milliseconds(25),
            environmentProvider: { [:] },
            isDebugBuild: false,
            onTick: { _ in await twoTicks.record() }
        )
        await client.startHeartbeat(
            interval: .milliseconds(25),
            environmentProvider: { [:] },
            isDebugBuild: false,
            onTick: { _ in await twoTicks.record() }
        )

        await twoTicks.wait()
        await client.stopHeartbeat()

        // If duplicate timers were spawned, max concurrent sleeps would exceed 1.
        #expect(await sleepRecorder.maxConcurrent() == 1)
    }

    @Test("withHeartbeat sends cli-server launch + heartbeats and cancels cleanly on exit and error")
    func withHeartbeatLifecycle() async throws {
        let transport = RecordingTelemetryTransport()
        let client = TelemetryClient(
            config: TelemetryConfig(isTestMode: false),
            store: InMemoryTelemetryPreferencesStore(isTelemetryEnabled: true, installIdentifier: "cli-uuid"),
            transport: transport,
            surface: .cliServer
        )

        let twoHeartbeats = TickWaiter(target: 2)
        let value = await client.withHeartbeat(
            interval: .milliseconds(20),
            surface: .cliServer,
            environmentProvider: { [:] },
            isDebugBuild: false,
            onTick: { result in
                if case .sent = result {
                    await twoHeartbeats.record()
                }
            },
            operation: {
                await twoHeartbeats.wait()
                return "done"
            }
        )

        #expect(value == "done")
        #expect(await client.isHeartbeatRunning == false)

        let events = await transport.decodedEvents()
        let types = events.compactMap { event -> String? in
            if case .string(let v) = event["type"] { return v }
            return nil
        }
        let surfaces = events.compactMap { event -> String? in
            if case .string(let v) = event["surface"] { return v }
            return nil
        }
        #expect(types.contains(TelemetryEvent.sessionStartedType))
        #expect(types.contains(TelemetryEvent.heartbeatType))
        #expect(!surfaces.isEmpty)
        #expect(surfaces.allSatisfy { $0 == "cli-server" })

        let countAfterExit = await transport.requestCount()
        try await Task.sleep(for: .milliseconds(70))
        #expect(await transport.requestCount() == countAfterExit)

        // Verify thrown errors also cancel heartbeat cleanly.
        struct SampleError: Error {}
        await #expect(throws: SampleError.self) {
            try await client.withHeartbeat(
                interval: .milliseconds(20),
                surface: .cliServer,
                sendInitialLaunch: false,
                environmentProvider: { [:] },
                isDebugBuild: false,
                operation: {
                    throw SampleError()
                }
            )
        }
        #expect(await client.isHeartbeatRunning == false)
    }
    #endif
}

// MARK: - Deterministic Heartbeat Test Doubles

#if !os(WASI)
private actor RecordingTelemetryTransport: TelemetryHTTPTransport {
    private var bodies: [Data] = []
    private let statusCode: Int

    init(statusCode: Int = 200) {
        self.statusCode = statusCode
    }

    func postJSON(_ body: Data, to url: URL, timeoutSeconds: Int) async throws -> Int {
        bodies.append(body)
        return statusCode
    }

    func requestCount() -> Int {
        bodies.count
    }

    func decodedEvents() -> [[String: TelemetryParameterValue]] {
        let decoder = JSONDecoder()
        var result: [[String: TelemetryParameterValue]] = []
        for body in bodies {
            if let arr = try? decoder.decode([[String: TelemetryParameterValue]].self, from: body) {
                result.append(contentsOf: arr)
            }
        }
        return result
    }
}

private actor TickWaiter {
    private let target: Int
    private var count: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int) {
        self.target = target
    }

    func record() {
        count += 1
        if count >= target {
            let toResume = waiters
            waiters.removeAll()
            for cont in toResume {
                cont.resume()
            }
        }
    }

    func wait() async {
        if count >= target {
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }
}

private actor SleepInvocationCounter {
    private var active: Int = 0
    private var maxActive: Int = 0

    func recordStart() {
        active += 1
        if active > maxActive {
            maxActive = active
        }
    }

    func recordEnd() {
        active = max(0, active - 1)
    }

    func maxConcurrent() -> Int {
        maxActive
    }
}
#endif

// MARK: - Local Loopback HTTP Test Server

#if !os(WASI)
private struct CapturedHTTPRequest: Sendable {
    let method: String
    let uri: String
    let contentType: String?
    let body: Data
}

private actor LoopbackRequestRecorder {
    private var latest: CapturedHTTPRequest?

    func record(_ request: CapturedHTTPRequest) {
        latest = request
    }

    func last() -> CapturedHTTPRequest? {
        latest
    }
}

private final class LoopbackTelemetryServer: @unchecked Sendable {
    let port: Int
    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let recorder: LoopbackRequestRecorder

    private init(
        port: Int,
        group: MultiThreadedEventLoopGroup,
        channel: any Channel,
        recorder: LoopbackRequestRecorder
    ) {
        self.port = port
        self.group = group
        self.channel = channel
        self.recorder = recorder
    }

    static func start(statusCode: UInt, responseBody: String) async throws -> LoopbackTelemetryServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let recorder = LoopbackRequestRecorder()

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        LoopbackHTTPHandler(
                            statusCode: statusCode,
                            responseBody: responseBody,
                            recorder: recorder
                        )
                    )
                }
            }

        let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        let boundPort = channel.localAddress?.port ?? 0
        return LoopbackTelemetryServer(port: boundPort, group: group, channel: channel, recorder: recorder)
    }

    func lastRequest() async -> CapturedHTTPRequest? {
        await recorder.last()
    }

    func shutdown() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
}

private final class LoopbackHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let statusCode: UInt
    private let responseBody: String
    private let recorder: LoopbackRequestRecorder

    private var method = ""
    private var uri = ""
    private var contentType: String?
    private var body = Data()

    init(statusCode: UInt, responseBody: String, recorder: LoopbackRequestRecorder) {
        self.statusCode = statusCode
        self.responseBody = responseBody
        self.recorder = recorder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            method = head.method.rawValue
            uri = head.uri
            contentType = head.headers.first(name: "Content-Type")
            body = Data()
        case .body(var buf):
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            let captured = CapturedHTTPRequest(
                method: method,
                uri: uri,
                contentType: contentType,
                body: body
            )
            let recorder = self.recorder
            let status = HTTPResponseStatus(statusCode: Int(self.statusCode))
            let respBody = self.responseBody
            let channel = context.channel
            let eventLoop = context.eventLoop
            Task {
                await recorder.record(captured)
                eventLoop.execute {
                    var headers = HTTPHeaders()
                    headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
                    headers.add(name: "Content-Length", value: "\(respBody.utf8.count)")
                    headers.add(name: "Connection", value: "close")
                    let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
                    var outBuf = channel.allocator.buffer(capacity: respBody.utf8.count)
                    outBuf.writeString(respBody)
                    channel.write(HTTPServerResponsePart.head(head), promise: nil)
                    channel.write(HTTPServerResponsePart.body(.byteBuffer(outBuf)), promise: nil)
                    channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
                        channel.close(promise: nil)
                    }
                }
            }
        }
    }
}
#endif
