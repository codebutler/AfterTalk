// CrashReportingService.swift
// CrashReporting
//
// Strictly idempotent cross-platform crash reporting coordinator:
// - macOS (`AfterTalk.app`, `AfterTalkFS.appex`, `AfterTalkHelper`, `aft`):
//   Integrates `sentry-cocoa` (`Sentry-WithoutUIKitOrAppKit`, Mac App Store & App Sandbox safe,
//   zero view-hierarchy/screenshot/session-replay capture, `sendDefaultPii = false`,
//   and shared `CrashReportSanitizer` in `beforeSend`).
// - Linux (`AfterTalk` GUI & `aft` CLI):
//   Installs async-signal-safe POSIX fatal signal handlers (`CCrashSignalHandler`) and
//   uploads any pending crash reports on next launch off the main thread as standard
//   Sentry Envelopes after scrubbing through `CrashReportSanitizer`.

public import Foundation
import Logging
#if os(macOS) && canImport(SentryWithoutUIKit)
import SentryWithoutUIKit
#elseif os(macOS) && canImport(Sentry)
import Sentry
#endif
#if os(Linux) && canImport(CCrashSignalHandler)
import CCrashSignalHandler
#endif

// MARK: - Start Result & Backend

/// Active crash reporting backend initialized by ``CrashReportingService``.
public enum CrashReportingBackend: String, Sendable, Equatable {
    case sentryCocoa = "sentry-cocoa"
    case linuxSignalHandler = "linux-signal-handler"
    case noop = "noop"
}

/// Result returned by ``CrashReportingService/startIfAllowed(config:store:environment:isDebugBuild:)``.
public enum CrashReportingStartResult: Sendable, Equatable {
    case started(backend: CrashReportingBackend)
    case alreadyStarted
    case disabled(reason: String)
}

// MARK: - Crash Reporting Service

/// Thread-safe, strictly idempotent coordinator for AfterTalk's cross-platform crash reporting.
///
/// Safe to invoke from `AfterTalk.app`, `AfterTalkFS.appex`, `AfterTalkHelper`, and `aft` CLI:
/// - Never double-initializes the underlying SDK or signal handlers.
/// - Remains a complete no-op (zero network calls, zero SDK init, zero signal handlers) when
///   unconfigured, in `DEBUG` builds, in CI/screenshot runs, or when opted out via Settings
///   or environment variables (`DO_NOT_TRACK=1`, `AFTERTALK_NO_TELEMETRY=1`,
///   `AFTERTALK_NO_CRASH_REPORTS=1`).
public final class CrashReportingService: @unchecked Sendable {
    /// Shared singleton instance used by AfterTalk entry points.
    public static let shared = CrashReportingService()

    private let lock = NSLock()
    private var isStarted = false
    private var activeBackend: CrashReportingBackend?
    private var activeConfig: CrashReportingConfig?
    private var activeEnvironment = ProcessInfo.processInfo.environment
    private var activeIsDebugBuild = CrashReportingPolicy.defaultIsDebugBuild
    private var activeLinuxUploadTransport: (any SentryEnvelopeTransport)?
    private var activeStore: (any CrashReportingPreferencesStore)?
    /// Sends the reports of earlier crashes, until ``stop()``.
    private var pendingUpload: Task<Void, Never>?
    private let logger = Logger(label: "com.codebutler.aftertalk.crash")

    /// Creates a new isolated service instance (primarily for unit tests).
    public init() {}

    /// Returns `true` when a crash reporting backend is currently active.
    public var isActive: Bool {
        lock.withLock { isStarted }
    }

    /// Evaluates ``CrashReportingPolicy`` and, if permitted, initializes crash reporting once.
    ///
    /// Subsequent calls while already active return `.alreadyStarted` without re-initializing
    /// `SentrySDK` or re-installing POSIX signal handlers.
    @discardableResult
    public func startIfAllowed(
        config: CrashReportingConfig,
        store: any CrashReportingPreferencesStore = UserDefaultsCrashReportingPreferencesStore(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = CrashReportingPolicy.defaultIsDebugBuild,
        linuxUploadTransport: (any SentryEnvelopeTransport)? = nil
    ) -> CrashReportingStartResult {
        lock.lock()
        if isStarted {
            lock.unlock()
            return .alreadyStarted
        }

        // Remember the inputs even when the policy refuses, so that `setEnabled(true)` later in the
        // same session can start reporting under the same rules.
        activeConfig = config
        activeStore = store
        activeEnvironment = environment
        activeIsDebugBuild = isDebugBuild
        activeLinuxUploadTransport = linuxUploadTransport

        let decision = CrashReportingPolicy.evaluate(
            config: config,
            isEnabled: store.isCrashReportingEnabled,
            environment: environment,
            isDebugBuild: isDebugBuild
        )

        guard case .enabled(let dsn) = decision else {
            if case .disabled(let reason) = decision {
                lock.unlock()
                logger.debug("Crash reporting disabled: \(reason)")
                return .disabled(reason: reason)
            }
            lock.unlock()
            return .disabled(reason: "disabled")
        }

        #if os(WASI)
        lock.unlock()
        return .disabled(reason: "unsupported on WASI")
        #elseif os(macOS) && (canImport(SentryWithoutUIKit) || canImport(Sentry))
        startSentryCocoa(config: config, dsn: dsn, store: store)
        isStarted = true
        activeBackend = .sentryCocoa
        lock.unlock()
        logger.debug("Crash reporting started via sentry-cocoa (component=\(config.component.rawValue))")
        return .started(backend: .sentryCocoa)
        #elseif os(Linux)
        let crashDir = config.cacheDirectoryURL ?? CrashReportingConfig.defaultCrashCacheDirectory(environment: environment)
        // List earlier reports before installing the handler. The upload below runs in the
        // background, and if it scanned the directory itself it could pick up a report this
        // process is still writing, see a truncated file, and delete it as corrupt.
        let pendingFiles = PendingCrashUploader.pendingCrashFiles(in: crashDir)
        installLinuxSignalHandler(config: config, crashDir: crashDir)
        isStarted = true
        activeBackend = .linuxSignalHandler

        // Upload any pending crash reports from previous runs asynchronously off the main/UI thread.
        let uploader = PendingCrashUploader(
            crashDirectory: crashDir,
            dsn: dsn,
            environment: config.environment,
            timeoutSeconds: config.timeoutSeconds,
            maxAgeSeconds: config.maxPendingCrashAgeSeconds,
            maxRetries: config.maxUploadRetries,
            transport: linuxUploadTransport
        )
        pendingUpload = Task.detached(priority: .background) { [stopped = pendingUpload] in
            // One that was stopped a moment ago may still be busy with the same files.
            await stopped?.value
            _ = await uploader.uploadPendingCrashes(files: pendingFiles)
        }
        lock.unlock()
        logger.debug("Crash reporting started via Linux POSIX signal handler (component=\(config.component.rawValue))")
        return .started(backend: .linuxSignalHandler)
        #else
        isStarted = true
        activeBackend = .noop
        lock.unlock()
        return .started(backend: .noop)
        #endif
    }

    /// Updates the persisted user opt-out preference.
    ///
    /// When set to `false`, immediately stops any active crash reporter (closes `SentrySDK`
    /// on macOS or uninstalls POSIX signal handlers on Linux) so no further crash reports are
    /// captured or transmitted.
    ///
    /// When set to `true`, starts reporting with the configuration last passed to
    /// ``startIfAllowed(config:store:environment:isDebugBuild:linuxUploadTransport:)``, if the
    /// environment opt-outs still allow it, even when the preference was off at launch.
    public func setEnabled(
        _ enabled: Bool,
        store: any CrashReportingPreferencesStore = UserDefaultsCrashReportingPreferencesStore()
    ) {
        var mutableStore = store
        mutableStore.isCrashReportingEnabled = enabled

        lock.lock()
        activeStore = mutableStore
        let wasStarted = isStarted
        let savedConfig = activeConfig
        let savedEnvironment = activeEnvironment
        let savedIsDebugBuild = activeIsDebugBuild
        let savedTransport = activeLinuxUploadTransport
        lock.unlock()

        if !enabled {
            stop()
        } else if !wasStarted, let savedConfig {
            _ = startIfAllowed(
                config: savedConfig,
                store: mutableStore,
                environment: savedEnvironment,
                isDebugBuild: savedIsDebugBuild,
                linuxUploadTransport: savedTransport
            )
        }
    }

    /// Stops any active crash reporter and resets the idempotency guard.
    public func stop() {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        let backend = activeBackend
        isStarted = false
        activeBackend = nil
        pendingUpload?.cancel()
        lock.unlock()

        #if os(macOS) && (canImport(SentryWithoutUIKit) || canImport(Sentry))
        if backend == .sentryCocoa {
            SentrySDK.close()
        }
        #elseif os(Linux) && canImport(CCrashSignalHandler)
        if backend == .linuxSignalHandler {
            aftertalk_crash_uninstall_handler()
        }
        #endif
    }

    // MARK: - macOS `sentry-cocoa` Backend

    #if os(macOS) && (canImport(SentryWithoutUIKit) || canImport(Sentry))
    private func startSentryCocoa(
        config: CrashReportingConfig,
        dsn: SentryDSN,
        store: any CrashReportingPreferencesStore
    ) {
        let componentName = config.component.rawValue
        let releaseName = config.releaseName
        let envName = config.environment

        SentrySDK.start { options in
            options.dsn = dsn.rawString
            options.releaseName = releaseName
            options.environment = envName
            options.debug = false

            // Strict privacy & Mac App Store / App Sandbox compliance:
            // Crash capture ONLY — disable all analytics, tracing, swizzling,
            // breadcrumbs, network capture, logs, metrics, screenshots, and view hierarchy.
            options.sendDefaultPii = false
            options.enableCrashHandler = true
            options.attachStacktrace = true
            options.attachAllThreads = false
            options.enableAutoSessionTracking = false
            options.enableAutoPerformanceTracing = false
            options.enableNetworkTracking = false
            options.enableNetworkBreadcrumbs = false
            options.enableFileIOTracing = false
            options.enableDataSwizzling = false
            options.enableFileManagerSwizzling = false
            options.enableSwizzling = false
            options.enableAutoBreadcrumbTracking = false
            options.enableCaptureFailedRequests = false
            options.enableAppHangTracking = false
            options.enableWatchdogTerminationTracking = false
            options.enableLogs = false
            options.enableMetrics = false
            options.sendClientReports = false
            options.maxBreadcrumbs = 0
            options.tracesSampleRate = nil

            options.beforeBreadcrumb = { _ in nil }
            options.beforeCaptureScreenshot = { _ in false }
            options.beforeCaptureViewHierarchy = { _ in false }

            options.initialScope = { scope in
                scope.setTag(value: componentName, key: "component")
                return scope
            }

            options.beforeSend = { event in
                // Re-check user opt-out dynamically so cached crash reports from before a
                // Settings opt-out are never transmitted.
                guard store.isCrashReportingEnabled else {
                    return nil
                }
                return CrashReportSanitizer.sanitize(sentryEvent: event)
            }
        }
    }
    #endif

    // MARK: - Linux POSIX Signal Handler Backend

    #if os(Linux)
    private func installLinuxSignalHandler(config: CrashReportingConfig, crashDir: URL) {
        try? FileManager.default.createDirectory(
            at: crashDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        #if canImport(CCrashSignalHandler)
        let osVersion = Self.currentLinuxOSVersion()
        let arch = Self.currentArchitecture()
        let appVer = (config.appVersion?.isEmpty == false ? config.appVersion! : "dev")
        let buildNum = config.buildNumber ?? ""

        crashDir.path.withCString { dirPtr in
            config.component.rawValue.withCString { compPtr in
                appVer.withCString { verPtr in
                    buildNum.withCString { buildPtr in
                        osVersion.withCString { osPtr in
                            arch.withCString { archPtr in
                                _ = aftertalk_crash_install_handler(
                                    dirPtr,
                                    compPtr,
                                    verPtr,
                                    buildPtr,
                                    osPtr,
                                    archPtr
                                )
                            }
                        }
                    }
                }
            }
        }
        #endif
    }

    /// Reads coarse distribution name and version from `/etc/os-release` without regexes.
    private static func currentLinuxOSVersion() -> String {
        guard let text = try? String(contentsOfFile: "/etc/os-release", encoding: .utf8) else {
            return "Linux"
        }
        var name: String?
        var versionID: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eqIdx = line.firstIndex(of: "=") else {
                continue
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if val.count >= 2 && ((val.first == "\"" && val.last == "\"") || (val.first == "'" && val.last == "'")) {
                val = String(val.dropFirst().dropLast())
            }
            if key == "NAME" { name = val }
            if key == "VERSION_ID" { versionID = val }
        }
        let distro = (name?.isEmpty == false ? name! : "Linux")
        if let versionID, !versionID.isEmpty {
            return "\(distro) \(versionID)"
        }
        return distro
    }

    private static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #elseif arch(arm)
        return "arm"
        #else
        return "unknown"
        #endif
    }
    #endif
}
