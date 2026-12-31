// MountPlatformSupportTests.swift
// AfterTalkClientTests
//
// Unit tests covering cross-platform mount UI labels (macOS Finder vs Linux FUSE),
// Linux FUSE readiness status messaging, and configurable default mount base directory resolution.

import Foundation
import Testing
@testable import AfterTalkClient

@Suite("Mount Platform Support & Linux FUSE Helpers")
struct MountPlatformSupportTests {
    @Test("macOS labels preserve native Finder and AfterTalk Helper copy")
    func macOSLabels() {
        let labels = MountPlatformLabels(platform: .macOS)
        #expect(labels.supportsHelperDaemon == true)
        #expect(labels.settingsTabTitle == "Finder")
        #expect(labels.mountDestinationName == "macOS Finder")
        #expect(labels.toolbarSettingsItem == "Finder Settings...")
        #expect(labels.mountedVolumesHeader == "Volumes mounted in macOS Finder:")
        #expect(labels.mountedVolumesOpenMenuItem == "Open in Finder")
        #expect(labels.mountedVolumesUnmountAction == "Eject")
        #expect(labels.toolbarTooltipMounted(count: 1) == "Finder (1 Mounted Volume)")
        #expect(labels.toolbarTooltipMounted(count: 3) == "Finder (3 Mounted Volumes)")
        #expect(labels.permissionDeniedError.contains("AfterTalk Helper"))
    }

    @Test("Web labels never name the macOS Finder or FUSE")
    func webLabelsOmitHostOSCopy() {
        let labels = MountPlatformLabels(platform: .web)
        #expect(labels.supportsHelperDaemon == false)
        #expect(labels.mountDestinationName == "Desktop")

        let mountStrings = [
            labels.settingsTabTitle,
            labels.toolbarSettingsItem,
            labels.volumeSelectSettingsButton,
            labels.mountDestinationName,
            labels.toolbarTooltipEmpty,
            labels.toolbarTooltipMounted(count: 1),
            labels.mountMenuItemLabel,
            labels.mountedVolumesHeader,
            labels.mountedVolumesEmptyHint,
            labels.mountedVolumesOpenMenuItem,
            labels.mountedVolumesUnmountAction,
            labels.volumeSelectDisabledCaption,
            labels.mountUnavailableAlertTitle,
            labels.mountUnavailableAlertMessage,
            labels.ltoUDPCaption,
            labels.permissionDeniedError,
            labels.helperUnavailableError
        ]
        for text in mountStrings {
            #expect(!text.contains("macOS"))
            #expect(!text.contains("Finder"))
            #expect(!text.contains("FUSE"))
        }
    }

    @Test("Linux labels use native FUSE / File Manager copy and omit macOS-only terms")
    func linuxLabelsOmitMacOSCopy() {
        let labels = MountPlatformLabels(platform: .linux)
        #expect(labels.supportsHelperDaemon == false)
        #expect(labels.settingsTabTitle == "FUSE Mounts")
        #expect(labels.mountDestinationName == "File Manager (FUSE)")
        #expect(labels.toolbarTooltipEmpty == "FUSE Mounts & Mounted Volumes")
        #expect(labels.toolbarTooltipMounted(count: 1) == "FUSE Mounts (1 Mounted Volume)")
        #expect(labels.toolbarTooltipMounted(count: 2) == "FUSE Mounts (2 Mounted Volumes)")
        #expect(labels.toolbarSettingsItem == "FUSE Mount Settings...")
        #expect(labels.mountMenuItemLabel == "Mount via FUSE")
        #expect(labels.mountedVolumesHeader == "Volumes mounted via FUSE:")
        #expect(labels.mountedVolumesOpenMenuItem == "Open in File Manager")
        #expect(labels.mountedVolumesUnmountAction == "Unmount")
        #expect(labels.volumeSelectSettingsButton == "FUSE Settings...")

        let allLinuxStrings = [
            labels.settingsTabTitle,
            labels.mountDestinationName,
            labels.toolbarTooltipEmpty,
            labels.toolbarTooltipMounted(count: 2),
            labels.toolbarSettingsItem,
            labels.mountMenuItemLabel,
            labels.mountedVolumesHeader,
            labels.mountedVolumesEmptyHint,
            labels.mountedVolumesOpenMenuItem,
            labels.mountedVolumesUnmountAction,
            labels.volumeSelectDisabledCaption,
            labels.volumeSelectSettingsButton,
            labels.mountUnavailableAlertTitle,
            labels.mountUnavailableAlertMessage,
            labels.ltoUDPCaption,
            labels.permissionDeniedError,
            labels.helperUnavailableError,
        ]
        for text in allLinuxStrings {
            #expect(!text.contains("Finder"), "Unexpected macOS term 'Finder' in Linux label: \(text)")
            #expect(!text.contains("FSKit"), "Unexpected macOS term 'FSKit' in Linux label: \(text)")
            #expect(!text.contains("AfterTalk Helper"), "Unexpected macOS term 'AfterTalk Helper' in Linux label: \(text)")
            #expect(!text.contains("System Settings"), "Unexpected macOS term 'System Settings' in Linux label: \(text)")
        }
    }

    @Test("LinuxFuseStatusInfo reports readiness and actionable guidance for every failure mode")
    func linuxFuseStatusStates() {
        let ready = LinuxFuseStatusInfo(
            fuseDeviceExists: true,
            fuseDeviceAccessible: true,
            fusermountPath: "/usr/bin/fusermount3"
        )
        #expect(ready.isReady == true)
        #expect(ready.overallStatusText == "Ready")
        #expect(ready.fuseDeviceStatusText == "Available (read/write)")
        #expect(ready.fusermountStatusText == "fusermount3 (/usr/bin/fusermount3)")
        #expect(ready.guidanceText == nil)

        let missingBoth = LinuxFuseStatusInfo(
            fuseDeviceExists: false,
            fuseDeviceAccessible: false,
            fusermountPath: nil
        )
        #expect(missingBoth.isReady == false)
        #expect(missingBoth.overallStatusText == "Unavailable")
        #expect(missingBoth.fuseDeviceStatusText == "Not found")
        #expect(missingBoth.fusermountStatusText == "Not found")
        #expect(missingBoth.guidanceText?.contains("fuse3") == true)
        #expect(missingBoth.guidanceText?.contains("modprobe fuse") == true)

        let missingDev = LinuxFuseStatusInfo(
            fuseDeviceExists: false,
            fuseDeviceAccessible: false,
            fusermountPath: "/usr/bin/fusermount3"
        )
        #expect(missingDev.isReady == false)
        #expect(missingDev.guidanceText?.contains("/dev/fuse") == true)

        let deniedDev = LinuxFuseStatusInfo(
            fuseDeviceExists: true,
            fuseDeviceAccessible: false,
            fusermountPath: "/usr/bin/fusermount3"
        )
        #expect(deniedDev.isReady == false)
        #expect(deniedDev.fuseDeviceStatusText == "Permission denied")
        #expect(deniedDev.guidanceText?.contains("fuse group") == true)

        let missingBinary = LinuxFuseStatusInfo(
            fuseDeviceExists: true,
            fuseDeviceAccessible: true,
            fusermountPath: nil
        )
        #expect(missingBinary.isReady == false)
        #expect(missingBinary.guidanceText?.contains("fusermount3") == true)
    }

    @Test("LinuxFuseMountBaseDirectory resolves defaults, tilde paths, and volume directory names")
    func mountBaseDirectoryHelpers() {
        #expect(LinuxFuseMountBaseDirectory.defaultPath(homeDirectory: "/home/eric") == "/home/eric/AfterTalk")
        #expect(LinuxFuseMountBaseDirectory.defaultPath(homeDirectory: "/home/eric/") == "/home/eric/AfterTalk")

        #expect(LinuxFuseMountBaseDirectory.resolve("", homeDirectory: "/home/eric") == "/home/eric/AfterTalk")
        #expect(LinuxFuseMountBaseDirectory.resolve("   ", homeDirectory: "/home/eric") == "/home/eric/AfterTalk")
        #expect(LinuxFuseMountBaseDirectory.resolve("~", homeDirectory: "/home/eric") == "/home/eric")
        #expect(LinuxFuseMountBaseDirectory.resolve("~/AfterTalk", homeDirectory: "/home/eric") == "/home/eric/AfterTalk")
        #expect(LinuxFuseMountBaseDirectory.resolve("~/Mounts/Mac", homeDirectory: "/home/eric/") == "/home/eric/Mounts/Mac")
        #expect(LinuxFuseMountBaseDirectory.resolve("/tmp/aftertalk-mounts", homeDirectory: "/home/eric") == "/tmp/aftertalk-mounts")

        #expect(LinuxFuseMountBaseDirectory.sanitizedVolumeDirectoryName("Macintosh HD") == "Macintosh HD")
        #expect(LinuxFuseMountBaseDirectory.sanitizedVolumeDirectoryName("Mac/OS 9") == "Mac_OS 9")
        #expect(LinuxFuseMountBaseDirectory.sanitizedVolumeDirectoryName("..") == "AFPVolume")
        #expect(LinuxFuseMountBaseDirectory.sanitizedVolumeDirectoryName(".") == "AFPVolume")
        #expect(LinuxFuseMountBaseDirectory.sanitizedVolumeDirectoryName("   ") == "AFPVolume")
    }

    @Test("LinuxDesktopOpenCommand builds clean xdg-open argv for FUSE mount paths and web URLs")
    func linuxDesktopOpenCommandFormatting() {
        #expect(LinuxDesktopOpenCommand.executablePath == "/usr/bin/env")

        let fuseMountURL = URL(fileURLWithPath: "/home/eric/AfterTalk/Macintosh HD-a1b2c3d4", isDirectory: true)
        #expect(
            LinuxDesktopOpenCommand.arguments(for: fuseMountURL) ==
            ["xdg-open", "/home/eric/AfterTalk/Macintosh HD-a1b2c3d4"]
        )

        let webURL = URL(string: "https://github.com/codebutler/AfterTalk")!
        #expect(
            LinuxDesktopOpenCommand.arguments(for: webURL) ==
            ["xdg-open", "https://github.com/codebutler/AfterTalk"]
        )
    }

    @Test("Keychain and LocalTalk over UDP are only offered where they exist")
    func platformSpecificPasswordAndUDPLabels() {
        let mac = MountPlatformLabels(platform: .macOS)
        let linux = MountPlatformLabels(platform: .linux)
        let web = MountPlatformLabels(platform: .web)

        #expect(mac.savePasswordLabel == "Add to Keychain")
        #expect(linux.savePasswordLabel == "Remember password")
        #expect(web.savePasswordLabel == nil)
        for saved in [false, true] {
            #expect(mac.storedPasswordHint(hasSavedPassword: saved).contains("Keychain"))
            #expect(!linux.storedPasswordHint(hasSavedPassword: saved).contains("Keychain"))
            #expect(web.storedPasswordHint(hasSavedPassword: saved) == "Not saved in the browser")
        }

        #expect(mac.supportsLToUDP)
        #expect(linux.supportsLToUDP)
        #expect(!web.supportsLToUDP)
    }
}
