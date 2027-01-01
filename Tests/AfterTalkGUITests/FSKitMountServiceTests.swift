// FSKitMountServiceTests.swift
// AfterTalkGUITests

import Foundation
#if os(macOS)
import ServiceManagement
#endif
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("SMAppService Helper Status & Registration")
struct FSKitMountServiceTests {
    private struct SimulatedHelperError: LocalizedError {
        let errorDescription: String?
    }

    @Test("Maps platform-independent SMAppService status snapshots with bundle plist presence")
    func statusSnapshotMapping() {
        typealias Snapshot = FSKitMountService.SMAppServiceStatusSnapshot
        #expect(FSKitMountService.mapHelperStatus(Snapshot.enabled, bundlePlistExists: true) == .enabled)
        #expect(FSKitMountService.mapHelperStatus(Snapshot.enabled, bundlePlistExists: false) == .enabled)

        #expect(FSKitMountService.mapHelperStatus(Snapshot.requiresApproval, bundlePlistExists: true) == .requiresApproval)
        #expect(FSKitMountService.mapHelperStatus(Snapshot.requiresApproval, bundlePlistExists: false) == .requiresApproval)

        #expect(FSKitMountService.mapHelperStatus(Snapshot.notRegistered, bundlePlistExists: true) == .notRegistered)
        #expect(FSKitMountService.mapHelperStatus(Snapshot.notRegistered, bundlePlistExists: false) == .notRegistered)

        // Fresh macOS installs return .notFound before any BTM record exists; when the plist
        // is bundled in Contents/Library/LaunchDaemons/, map to .notRegistered so Install Helper shows.
        #expect(FSKitMountService.mapHelperStatus(Snapshot.notFound, bundlePlistExists: true) == .notRegistered)
        // Bare SwiftPM CLI binary or stripped bundle genuinely missing the plist maps to .notFound.
        #expect(FSKitMountService.mapHelperStatus(Snapshot.notFound, bundlePlistExists: false) == .notFound)
    }

    #if os(macOS)
    @Test("Maps Apple SMAppService.Status with bundle plist presence")
    func appleSMAppServiceStatusMapping() {
        #expect(FSKitMountService.mapHelperStatus(SMAppService.Status.enabled, bundlePlistExists: true) == .enabled)
        #expect(FSKitMountService.mapHelperStatus(SMAppService.Status.requiresApproval, bundlePlistExists: true) == .requiresApproval)
        #expect(FSKitMountService.mapHelperStatus(SMAppService.Status.notRegistered, bundlePlistExists: true) == .notRegistered)
        #expect(FSKitMountService.mapHelperStatus(SMAppService.Status.notFound, bundlePlistExists: true) == .notRegistered)
        #expect(FSKitMountService.mapHelperStatus(SMAppService.Status.notFound, bundlePlistExists: false) == .notFound)
    }
    #endif

    @Test("Resolves bundled LaunchDaemon plist path inside AfterTalk.app")
    func bundledPlistLookup() {
        let appBundle = URL(fileURLWithPath: "/Applications/AfterTalk.app", isDirectory: true)
        let expectedPath = "/Applications/AfterTalk.app/Contents/Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist"
        #expect(FSKitMountService.helperLaunchDaemonPlistURL(bundleURL: appBundle).path == expectedPath)
        #expect(FSKitMountService.isHelperPlistBundled(bundleURL: appBundle, fileExists: { $0 == expectedPath }))
        #expect(!FSKitMountService.isHelperPlistBundled(bundleURL: appBundle, fileExists: { _ in false }))
    }

    @Test("Registration error preserves .requiresApproval when BTM enters pending authorization")
    func registrationThrowTransitionsToRequiresApproval() {
        let service = FSKitMountService()
        service.helperStatus = .notRegistered
        service.helperErrorMessage = "Stale helper error"
        service.errorMessage = "Could not eject \"Macintosh HD\"."

        service.performHelperRegistration(
            register: {
                throw SimulatedHelperError(errorDescription: "Operation not permitted")
            },
            refreshStatus: {
                service.applyRefreshedHelperStatus(.requiresApproval)
            }
        )

        #expect(service.helperStatus == .requiresApproval)
        #expect(service.helperErrorMessage == nil)
        #expect(service.errorMessage == "Could not eject \"Macintosh HD\".")
        #expect(service.statusMessage.contains("Login Items & Extensions"))
    }

    @Test("Registration error preserves .enabled when daemon is already approved")
    func registrationThrowTransitionsToEnabled() {
        let service = FSKitMountService()
        service.helperStatus = .notRegistered
        service.helperErrorMessage = "Stale helper error"
        service.errorMessage = "Mount failed for \"Archive\"."

        service.performHelperRegistration(
            register: {
                throw SimulatedHelperError(errorDescription: "Operation not permitted")
            },
            refreshStatus: {
                service.applyRefreshedHelperStatus(.enabled)
            }
        )

        #expect(service.helperStatus == .enabled)
        #expect(service.helperErrorMessage == nil)
        #expect(service.errorMessage == "Mount failed for \"Archive\".")
        #expect(service.statusMessage == "AfterTalk Helper enabled.")
    }

    @Test("Registration error surfaces .error in helperErrorMessage without touching mount errorMessage")
    func registrationThrowSurfacesGenuineError() {
        let service = FSKitMountService()
        service.helperStatus = .notRegistered
        service.errorMessage = "Could not eject \"System 7\"."

        service.performHelperRegistration(
            register: {
                throw SimulatedHelperError(errorDescription: "Code signature invalid")
            },
            refreshStatus: {
                service.applyRefreshedHelperStatus(.notRegistered)
            }
        )

        #expect(service.helperStatus == .error("Code signature invalid"))
        #expect(service.helperErrorMessage == "Code signature invalid")
        #expect(service.errorMessage == "Could not eject \"System 7\".")
        #expect(service.statusMessage.isEmpty)
    }

    @Test("Refreshing an enabled or pending helper clears helperErrorMessage while preserving mount errorMessage")
    func refreshClearsHelperErrorWithoutClearingMountError() {
        let service = FSKitMountService()
        service.helperStatus = .error("Previous helper failure")
        service.helperErrorMessage = "Previous helper failure"
        service.errorMessage = "Could not eject \"Macintosh HD\": resource busy."

        service.applyRefreshedHelperStatus(.requiresApproval)
        #expect(service.helperStatus == .requiresApproval)
        #expect(service.helperErrorMessage == nil)
        #expect(service.errorMessage == "Could not eject \"Macintosh HD\": resource busy.")

        service.helperErrorMessage = "Another stale helper error"
        service.applyRefreshedHelperStatus(.enabled)
        #expect(service.helperStatus == .enabled)
        #expect(service.helperErrorMessage == nil)
        #expect(service.errorMessage == "Could not eject \"Macintosh HD\": resource busy.")
    }
}
