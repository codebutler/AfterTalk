// UpdateSystemTests.swift
// AfterTalkClientTests
//
// Thorough unit & loopback HTTP tests covering AfterTalk's channel-aware
// auto-update core (Issue #232):
// - SemanticVersion parsing & SemVer 2.0.0 precedence
// - InstallChannel detection (all 6 channels, overrides, MAS flag & receipt)
// - AfterTalkVersionResolver (env override, XML/binary Info.plist, build-info.json)
// - UpdateManifest parsing, validation & per-channel/arch download selection
// - UpgradeInstructions formatting for every channel
// - UpdateCheckPolicy gating (AFTERTALK_NO_UPDATE_CHECK, MAS, CI, capture, debug)
// - UpdateCheckService end-to-end (mock fetcher, file:// manifest, NIO loopback + 302 redirects)
// - Release automation script (`scripts/generate-update-manifest.py`) round-trip verification

import Foundation
#if !os(WASI)
import Dispatch
#endif
import Testing
@testable import AfterTalkClient
#if !os(WASI)
import NIOCore
import NIOHTTP1
import NIOPosix
#endif

@Suite("Channel-Aware Auto-Update System")
struct UpdateSystemTests {

    // MARK: - SemanticVersion

    @Test("SemanticVersion parses standard, v-prefixed, 2-part, pre-release, and build metadata forms")
    func semverParsing() throws {
        let v1 = try #require(SemanticVersion("1.2.3"))
        #expect(v1.major == 1 && v1.minor == 2 && v1.patch == 3)
        #expect(!v1.isPrerelease)
        #expect(v1.description == "1.2.3")

        let vTag = try #require(SemanticVersion("  v2.4.1  "))
        #expect(vTag == SemanticVersion(major: 2, minor: 4, patch: 1))

        let shortBundle = try #require(SemanticVersion("1.0"))
        #expect(shortBundle == SemanticVersion(major: 1, minor: 0, patch: 0))

        let majorOnly = try #require(SemanticVersion("3"))
        #expect(majorOnly == SemanticVersion(major: 3, minor: 0, patch: 0))

        let pre = try #require(SemanticVersion("1.3.0-beta.2+sha.abc123"))
        #expect(pre.isPrerelease)
        #expect(pre.prerelease == [.alphanumeric("beta"), .numeric(2)])
        #expect(pre.buildMetadata == ["sha", "abc123"])
        #expect(pre.description == "1.3.0-beta.2+sha.abc123")

        // Invalid inputs
        #expect(SemanticVersion("") == nil)
        #expect(SemanticVersion("v") == nil)
        #expect(SemanticVersion("1.2.3.4") == nil)
        #expect(SemanticVersion("1.2.a") == nil)
        #expect(SemanticVersion("1.2.3-") == nil)
        #expect(SemanticVersion("1.2.3+") == nil)
        #expect(SemanticVersion("1.2.3-01") == nil) // Leading zero in numeric pre-release (§9)
        #expect(SemanticVersion("1.2.3-alpha..1") == nil)
    }

    @Test("SemanticVersion enforces SemVer 2.0.0 §11 precedence and ignores build metadata")
    func semverPrecedence() throws {
        // Canonical ordering chain from SemVer 2.0.0 §11.4.4
        let ordered = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0",
            "1.0.1",
            "1.1.0",
            "2.0.0-alpha.1",
            "2.0.0",
        ].compactMap(SemanticVersion.init)

        #expect(ordered.count == 12)
        for i in 0..<(ordered.count - 1) {
            #expect(ordered[i] < ordered[i + 1], "\(ordered[i]) should be < \(ordered[i + 1])")
            #expect(!(ordered[i + 1] < ordered[i]))
        }

        // Build metadata never affects equality or ordering (§10)
        let buildA = try #require(SemanticVersion("1.4.0+build.1"))
        let buildB = try #require(SemanticVersion("1.4.0+build.999"))
        #expect(buildA == buildB)
        #expect(!(buildA < buildB))
        #expect(!(buildB < buildA))
    }

    // MARK: - InstallChannel Detection

    @Test("InstallChannelDetector recognizes macOS DMG, Mac App Store flag, and _MASReceipt")
    func detectMacOSChannels() {
        let dmgProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .macOS,
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            bundlePath: "/Applications/AfterTalk.app",
            isMacAppStoreBuild: false,
            fileExists: { _ in false }
        )
        let dmg = InstallChannelDetector.detect(dmgProbe)
        #expect(dmg.channel == .macOSDMG)
        #expect(dmg.channel.prefersSparkle)
        #expect(dmg.channel.allowsInAppUpdateChecks)

        // Bundled CLI inside AfterTalk.app also resolves to macOSDMG
        let bundledCLIProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .macOS,
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/aft",
            bundlePath: nil,
            isMacAppStoreBuild: false,
            fileExists: { _ in false }
        )
        #expect(InstallChannelDetector.detect(bundledCLIProbe).channel == .macOSDMG)

        // Compile-time AFTERTALK_MAC_APP_STORE flag forces macAppStore
        let masFlagProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .macOS,
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            bundlePath: "/Applications/AfterTalk.app",
            isMacAppStoreBuild: true
        )
        let masFlag = InstallChannelDetector.detect(masFlagProbe)
        #expect(masFlag.channel == .macAppStore)
        #expect(!masFlag.channel.allowsInAppUpdateChecks)
        #expect(!masFlag.channel.prefersSparkle)

        // Live _MASReceipt detection
        let masReceiptProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .macOS,
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            bundlePath: "/Applications/AfterTalk.app",
            isMacAppStoreBuild: false,
            fileExists: { $0 == "/Applications/AfterTalk.app/Contents/_MASReceipt/receipt" }
        )
        #expect(InstallChannelDetector.detect(masReceiptProbe).channel == .macAppStore)

        // Local SwiftPM binary on macOS falls back to sourceBuild
        let spmProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .macOS,
            executablePath: "/Users/dev/AfterTalk/.build/debug/aft",
            bundlePath: nil
        )
        #expect(InstallChannelDetector.detect(spmProbe).channel == .sourceBuild)
    }

    @Test("Shared data directory follows the executable's install prefix")
    func sharedDataDirectoryFollowsPrefix() {
        func directory(_ executable: String) -> String {
            AfterTalkBuildInfo.sharedDataDirectory(forExecutable: executable).path
        }
        // Unpacked .tar.gz, .deb, and AppImage all keep bin/ and share/aftertalk/ under one prefix.
        #expect(directory("/home/me/AfterTalk-1.1.0-linux-x86_64/bin/AfterTalkGUI")
            == "/home/me/AfterTalk-1.1.0-linux-x86_64/share/aftertalk")
        #expect(directory("/usr/bin/AfterTalkGUI") == "/usr/share/aftertalk")
        #expect(AfterTalkBuildInfo.bakedFilePath(forExecutable: "/usr/bin/aft")
            == "/usr/share/aftertalk/build-info.json")
    }

    @Test("InstallChannelDetector recognizes Linux AppImage, Debian APT, Arch AUR, baked build-info, and source builds")
    func detectLinuxChannels() {
        // 1. $APPIMAGE
        let appImageProbe = InstallChannelProbe(
            environment: [
                "APPIMAGE": "/home/user/Applications/AfterTalk-1.2.0-linux-x86_64.AppImage",
                "APPDIR": "/tmp/.mount_AfterTalk",
            ],
            hostOS: .linux,
            executablePath: "/tmp/.mount_AfterTalk/usr/bin/AfterTalkGUI"
        )
        #expect(InstallChannelDetector.detect(appImageProbe).channel == .linuxAppImage)

        // The .deb, started from a terminal or editor that is an AppImage itself
        let insideOther = InstallChannelProbe(
            environment: ["APPIMAGE": "/home/user/Other.AppImage", "APPDIR": "/tmp/.mount_Other"],
            hostOS: .linux,
            executablePath: "/usr/bin/aft",
            directoryContents: { $0 == "/var/lib/dpkg/info" ? ["aftertalk-cli.list"] : [] }
        )
        #expect(InstallChannelDetector.detect(insideOther).channel == .debianAPT)
        #expect(UpdateCheckConfiguration.current(probe: insideOther).appImagePath == nil)

        // 2. dpkg ownership (desktop & headless CLI)
        let debProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/usr/bin/AfterTalkGUI",
            directoryContents: { path in
                path == "/var/lib/dpkg/info" ? ["aftertalk:amd64.list", "libc6:amd64.list"] : []
            }
        )
        let debResult = InstallChannelDetector.detect(debProbe)
        #expect(debResult.channel == .debianAPT)
        #expect(debResult.packageName == "aftertalk")

        let cliDebProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/usr/bin/aft",
            directoryContents: { path in
                path == "/var/lib/dpkg/info" ? ["aftertalk-cli.list"] : []
            }
        )
        let cliDebResult = InstallChannelDetector.detect(cliDebProbe)
        #expect(cliDebResult.channel == .debianAPT)
        #expect(cliDebResult.packageName == "aftertalk-cli")

        // 3. pacman / AUR ownership
        let aurProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/usr/bin/aft",
            directoryContents: { path in
                path == "/var/lib/pacman/local" ? ["aftertalk-bin-1.2.0-1", "glibc-2.40-1"] : []
            }
        )
        let aurResult = InstallChannelDetector.detect(aurProbe)
        #expect(aurResult.channel == .archAUR)
        #expect(aurResult.packageName == "aftertalk-bin")

        // 4. Baked share/aftertalk/build-info.json
        let bakedJSON = Data(#"{"version":"1.2.0","channel":"arch-aur"}"#.utf8)
        let bakedProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/opt/aftertalk/bin/aft",
            readFile: { path in
                path == "/opt/aftertalk/share/aftertalk/build-info.json" ? bakedJSON : nil
            }
        )
        #expect(InstallChannelDetector.detect(bakedProbe).channel == .archAUR)
        // The headless .deb carries the file too, and the update must be the headless .deb.
        let headlessJSON = Data(#"{"version":"1.2.0","channel":"debian-apt","package":"aftertalk-cli"}"#.utf8)
        let headless = InstallChannelDetector.detect(InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/usr/bin/aft",
            readFile: { path in path == "/usr/share/aftertalk/build-info.json" ? headlessJSON : nil }
        ))
        #expect(headless.channel == .debianAPT)
        #expect(headless.packageName == "aftertalk-cli")

        // The published Docker image carries the file below /usr/local.
        let dockerJSON = Data(#"{ "version": "1.2.0", "channel": "docker" }"#.utf8)
        let dockerProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/usr/local/bin/aft",
            readFile: { path in path == "/usr/local/share/aftertalk/build-info.json" ? dockerJSON : nil }
        )
        #expect(InstallChannelDetector.detect(dockerProbe).channel == .docker)
        #expect(AfterTalkVersionResolver.resolve(probe: dockerProbe).displayString == "1.2.0")

        // 5. Fallback source build
        let srcProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/home/dev/AfterTalk/.build/release/aft"
        )
        #expect(InstallChannelDetector.detect(srcProbe).channel == .sourceBuild)

        // 6. Explicit AFTERTALK_INSTALL_CHANNEL override (including aliases)
        let overrideProbe = InstallChannelProbe(
            environment: [InstallChannelDetector.overrideEnvironmentKey: "apt"],
            hostOS: .macOS,
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            bundlePath: "/Applications/AfterTalk.app"
        )
        #expect(InstallChannelDetector.detect(overrideProbe).channel == .debianAPT)
        #expect(InstallChannel(identifier: "brew") == .macOSDMG)
        #expect(InstallChannel(identifier: "mas") == .macAppStore)
        #expect(InstallChannel(identifier: "omarchy") == .archAUR)
        #expect(InstallChannel(identifier: "appimage") == .linuxAppImage)
        #expect(InstallChannel(identifier: "swiftpm") == .sourceBuild)
        #expect(InstallChannel(identifier: "nonexistent") == nil)
    }

    @Test("The daemon's own package is built again, and no other package is suggested for it")
    func daemonPackage() throws {
        let probe = InstallChannelProbe(
            environment: [:], hostOS: .linux, executablePath: "/usr/bin/aft",
            directoryContents: { $0 == "/var/lib/dpkg/info" ? ["aftertalk-daemon.list"] : [] }
        )
        let detection = InstallChannelDetector.detect(probe)
        #expect(detection.channel == .debianAPT)
        #expect(detection.packageName == "aftertalk-daemon")
        let url = "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/aftertalk_1.3.0_arm64.deb"
        let manifest = try UpdateManifest.parse(Data("""
        {"schemaVersion": 1, "version": "1.3.0", "tag": "v1.3.0", "publishedAt": "2026-07-28T12:00:00Z",
         "releaseURL": "https://github.com/codebutler/AfterTalk/releases/tag/v1.3.0", "releaseNotes": "",
         "downloads": {"debian-apt-arm64": {"url": "\(url)"}}}
        """.utf8))
        let advice = UpgradeInstructions.make(detection: detection, manifest: manifest, architecture: .arm64)
        #expect(advice.downloadURL == nil)
        #expect(advice.commands.last == "sudo apt install ./dist/aftertalk-daemon_1.3.0_arm64.deb")
        #expect(!advice.commands.contains { $0.contains("apt upgrade") })
    }

    @Test("Compile-time AFTERTALK_MAC_APP_STORE flag matches build configuration")
    func compileTimeMacAppStoreFlag() {
        #if AFTERTALK_MAC_APP_STORE
        #expect(AfterTalkBuildFlags.isMacAppStoreBuild == true)
        #else
        #expect(AfterTalkBuildFlags.isMacAppStoreBuild == false)
        #endif
    }

    // MARK: - Version Resolution

    @Test("AfterTalkVersionResolver resolves env override, Info.plist, and baked build-info.json")
    func versionResolution() throws {
        // 1. Environment override wins
        let envProbe = InstallChannelProbe(
            environment: [AfterTalkVersionResolver.overrideEnvironmentKey: "2.1.0"],
            hostOS: .linux,
            executablePath: "/usr/bin/aft"
        )
        let fromEnv = AfterTalkVersionResolver.resolve(probe: envProbe, infoDictionaryVersion: "1.0.0")
        #expect(fromEnv.version == SemanticVersion("2.1.0"))

        // 2. Bundled CLI reading enclosing Info.plist (XML plist)
        let xmlPlist = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleShortVersionString</key>
            <string>1.4.2</string>
        </dict>
        </plist>
        """.utf8)
        let plistProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .macOS,
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/aft",
            readFile: { path in
                path == "/Applications/AfterTalk.app/Contents/Info.plist" ? xmlPlist : nil
            }
        )
        let fromPlist = AfterTalkVersionResolver.resolve(probe: plistProbe)
        #expect(fromPlist.version == SemanticVersion("1.4.2"))
        #expect(fromPlist.source == "Info.plist")
        let beta = ["CFBundleShortVersionString": "1.4.2", "AfterTalkFullVersion": "1.4.2-beta.1"]
        #expect(AfterTalkVersionResolver.version(inInfoDictionary: beta) == "1.4.2-beta.1")

        // 3. Linux baked build-info.json
        let buildInfo = Data(#"{"version":"1.5.0","channel":"debian-apt"}"#.utf8)
        let linuxProbe = InstallChannelProbe(
            environment: [:],
            hostOS: .linux,
            executablePath: "/usr/bin/aft",
            readFile: { path in
                path == "/usr/share/aftertalk/build-info.json" ? buildInfo : nil
            }
        )
        let fromBaked = AfterTalkVersionResolver.resolve(probe: linuxProbe)
        #expect(fromBaked.version == SemanticVersion("1.5.0"))
        #expect(fromBaked.source == "build-info.json")
    }

    // MARK: - Manifest Parsing & Asset Selection

    @Test("UpdateManifest parses valid latest.json, selects per-channel assets, and rejects invalid/insecure manifests")
    func manifestParsingAndValidation() throws {
        let json = """
        {
          "schemaVersion": 1,
          "version": "1.3.0",
          "tag": "v1.3.0",
          "publishedAt": "2026-12-27T14:00:00Z",
          "releaseURL": "https://github.com/codebutler/AfterTalk/releases/tag/v1.3.0",
          "releaseNotes": "• Channel-aware updates\\n• Sparkle 2 support",
          "downloads": {
            "macos-dmg": {
              "url": "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/AfterTalk-1.3.0-macOS.dmg",
              "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "size": 42000000
            },
            "debian-apt-amd64": {
              "url": "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/aftertalk_1.3.0_amd64.deb"
            },
            "debian-apt-cli-arm64": {
              "url": "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/aftertalk-cli_1.3.0_arm64.deb"
            },
            "linux-appimage-x86_64": {
              "url": "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/AfterTalk-1.3.0-linux-x86_64.AppImage"
            },
            "linux-tarball-aarch64": {
              "url": "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/AfterTalk-1.3.0-linux-aarch64.tar.gz"
            }
          }
        }
        """

        let manifest = try UpdateManifest.parse(Data(json.utf8))
        #expect(manifest.version == "1.3.0")
        #expect(manifest.tag == "v1.3.0")
        #expect(manifest.semanticVersion == SemanticVersion("1.3.0"))
        #expect(manifest.download(for: .macOSDMG, architecture: .arm64)?.fileName == "AfterTalk-1.3.0-macOS.dmg")
        #expect(manifest.download(for: .debianAPT, architecture: .x86_64)?.fileName == "aftertalk_1.3.0_amd64.deb")
        #expect(manifest.download(for: .debianAPT, architecture: .arm64, packageName: "aftertalk-cli")?.fileName == "aftertalk-cli_1.3.0_arm64.deb")
        #expect(manifest.download(for: .linuxAppImage, architecture: .x86_64)?.fileName == "AfterTalk-1.3.0-linux-x86_64.AppImage")
        #expect(manifest.download(for: .archAUR, architecture: .arm64)?.fileName == "AfterTalk-1.3.0-linux-aarch64.tar.gz")
        #expect(manifest.download(for: .sourceBuild, architecture: .arm64) == nil)
        #expect(manifest.download(for: .macAppStore, architecture: .arm64) == nil)

        // Unsupported schema version rejected
        #expect(throws: UpdateManifestError.unsupportedSchema(99)) {
            _ = try UpdateManifest.parse(Data(#"{"schemaVersion":99,"version":"1.3.0"}"#.utf8))
        }

        // Invalid semver rejected
        #expect(throws: UpdateManifestError.invalidVersion("not-a-version")) {
            _ = try UpdateManifest.parse(Data(#"{"schemaVersion":1,"version":"not-a-version"}"#.utf8))
        }

        // Plain HTTP download URL rejected (HTTPS required)
        #expect(throws: UpdateManifestError.insecureURL("http://example.com/AfterTalk.dmg")) {
            _ = try UpdateManifest.parse(Data(#"{"schemaVersion":1,"version":"1.3.0","releaseURL":"https://github.com/codebutler/AfterTalk/releases/tag/v1.3.0","downloads":{"macos-dmg":{"url":"http://example.com/AfterTalk.dmg"}}}"#.utf8))
        }
    }

    // MARK: - Upgrade Instructions

    @Test("UpgradeInstructions formats channel-appropriate commands and escapes AppImage paths")
    func upgradeInstructionsFormatting() {
        let manifest = UpdateManifest(
            version: "1.3.0",
            tag: "v1.3.0",
            releaseURL: "https://github.com/codebutler/AfterTalk/releases/tag/v1.3.0",
            downloads: [
                UpdateAssetKey.macOSDMG: UpdateDownload(url: "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/AfterTalk-1.3.0-macOS.dmg"),
                UpdateAssetKey.debianDesktop(.x86_64): UpdateDownload(url: "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/aftertalk_1.3.0_amd64.deb"),
                UpdateAssetKey.appImage(.x86_64): UpdateDownload(url: "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/AfterTalk-1.3.0-linux-x86_64.AppImage"),
            ]
        )

        let apt = UpgradeInstructions.make(
            detection: .init(channel: .debianAPT, reason: "dpkg"),
            manifest: manifest,
            architecture: .x86_64
        )
        #expect(apt.primaryCommand == "sudo apt update && sudo apt upgrade")
        #expect(apt.commands.contains("sudo apt install ./aftertalk_1.3.0_amd64.deb"))

        // When the manifest carries a SHA-256, the manual install is gated on verifying it first.
        let digest = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let aptWithDigest = UpgradeInstructions.make(
            detection: .init(channel: .debianAPT, reason: "dpkg"),
            manifest: UpdateManifest(version: "1.3.0", tag: "v1.3.0", releaseURL: manifest.releaseURL, downloads: [
                UpdateAssetKey.debianDesktop(.x86_64): UpdateDownload(
                    url: "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/aftertalk_1.3.0_amd64.deb",
                    sha256: digest)
            ]),
            architecture: .x86_64
        )
        #expect(aptWithDigest.commands.contains("echo '\(digest)  aftertalk_1.3.0_amd64.deb' | sha256sum --check && sudo apt install ./aftertalk_1.3.0_amd64.deb"))
        #expect(!aptWithDigest.commands.contains("sudo apt install ./aftertalk_1.3.0_amd64.deb"))

        // A malformed (non-hex) digest is not placed in the command; fall back to the plain install.
        let aptBadDigest = UpgradeInstructions.make(
            detection: .init(channel: .debianAPT, reason: "dpkg"),
            manifest: UpdateManifest(version: "1.3.0", tag: "v1.3.0", releaseURL: manifest.releaseURL, downloads: [
                UpdateAssetKey.debianDesktop(.x86_64): UpdateDownload(
                    url: "https://github.com/codebutler/AfterTalk/releases/download/v1.3.0/aftertalk_1.3.0_amd64.deb",
                    sha256: "not-a-valid-digest")
            ]),
            architecture: .x86_64
        )
        #expect(aptBadDigest.commands.contains("sudo apt install ./aftertalk_1.3.0_amd64.deb"))
        #expect(!aptBadDigest.commands.contains { $0.contains("sha256sum") })

        // The name comes from the network and the command is run as root.
        for name in ["a;reboot.deb", "a$(id).deb", "-o.deb", "a b.deb"] {
            let odd = UpdateManifest(version: "1.3.0", tag: "v1.3.0", releaseURL: manifest.releaseURL, downloads: [
                UpdateAssetKey.debianDesktop(.x86_64): UpdateDownload(url: "https://example.invalid/" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
            ])
            let commands = UpgradeInstructions.make(
                detection: .init(channel: .debianAPT, reason: "dpkg"), manifest: odd, architecture: .x86_64
            ).commands
            #expect(!commands.contains { $0.contains(".deb") }, "\(name)")
        }

        let aur = UpgradeInstructions.make(
            detection: .init(channel: .archAUR, reason: "pacman", packageName: "aftertalk-bin"),
            manifest: manifest,
            architecture: .x86_64
        )
        #expect(aur.commands == ["sudo pacman -Syu"])

        let appImage = UpgradeInstructions.make(
            detection: .init(channel: .linuxAppImage, reason: "APPIMAGE"),
            manifest: manifest,
            architecture: .x86_64,
            appImagePath: "/home/me/My Apps/AfterTalk's.AppImage"
        )
        #expect(appImage.primaryCommand == "appimageupdatetool '/home/me/My Apps/AfterTalk'\\''s.AppImage'")
        #expect(appImage.downloadURL?.hasSuffix(".AppImage") == true)

        let dmg = UpgradeInstructions.make(
            detection: .init(channel: .macOSDMG, reason: "bundle"),
            manifest: manifest,
            architecture: .arm64
        )
        #expect(dmg.usesSparkle)
        #expect(dmg.commands.isEmpty)

        let mas = UpgradeInstructions.make(
            detection: .init(channel: .macAppStore, reason: "MAS"),
            manifest: manifest,
            architecture: .arm64
        )
        #expect(mas.commands.isEmpty)
        #expect(mas.downloadURL == nil)
        #expect(mas.releaseURL == nil)

        let docker = UpgradeInstructions.make(
            detection: .init(channel: .docker, reason: "baked"),
            manifest: manifest,
            architecture: .arm64
        )
        #expect(docker.primaryCommand == "docker compose pull && docker compose up -d")
        #expect(docker.commands.last == "docker pull ghcr.io/codebutler/aftertalk")
        #expect(docker.detail.contains("names a version")) // pulling alone never leaves a fixed tag
        #expect(docker.downloadURL == nil)

        let source = UpgradeInstructions.make(
            detection: .init(channel: .sourceBuild, reason: "dev"),
            manifest: manifest,
            architecture: .arm64
        )
        #expect(source.primaryCommand == "git pull && swift build -c release")
        #expect(source.releaseURL == manifest.releaseURL)
    }

    // MARK: - Policy Gating

    @Test("UpdateCheckPolicy respects AFTERTALK_NO_UPDATE_CHECK=1, Mac App Store, CI, capture, and debug suppression")
    func policyGating() {
        // AFTERTALK_NO_UPDATE_CHECK=1 blocks both automatic AND manual checks
        for trigger in [UpdateCheckTrigger.automatic, .manual] {
            let decision = UpdateCheckPolicy.evaluate(
                trigger: trigger,
                channel: .debianAPT,
                automaticChecksEnabled: true,
                environment: ["AFTERTALK_NO_UPDATE_CHECK": "1"],
                isDebugBuild: false
            )
            if case .skipped = decision {} else {
                Issue.record("Expected AFTERTALK_NO_UPDATE_CHECK=1 to skip \(trigger) check")
            }
        }

        // Mac App Store blocks both automatic AND manual checks
        for trigger in [UpdateCheckTrigger.automatic, .manual] {
            let decision = UpdateCheckPolicy.evaluate(
                trigger: trigger,
                channel: .macAppStore,
                automaticChecksEnabled: true,
                environment: [:],
                isDebugBuild: false
            )
            if case .skipped = decision {} else {
                Issue.record("Expected Mac App Store channel to skip \(trigger) check")
            }
        }

        // CI, screenshot capture, and DEBUG block automatic checks, while manual checks remain allowed
        for env in [
            ["CI": "true"],
            ["AFTERTALK_CAPTURE_DIR": "/tmp/shots"],
            ["AFTERTALK_WAYLAND_DEMO": "1"],
        ] {
            let auto = UpdateCheckPolicy.evaluate(
                trigger: .automatic,
                channel: .debianAPT,
                automaticChecksEnabled: true,
                environment: env,
                isDebugBuild: false
            )
            let manual = UpdateCheckPolicy.evaluate(
                trigger: .manual,
                channel: .debianAPT,
                automaticChecksEnabled: true,
                environment: env,
                isDebugBuild: false
            )
            if case .skipped = auto {} else { Issue.record("Expected automatic check skipped for \(env)") }
            #expect(manual == .allowed)
        }

        // DEBUG suppresses automatic checks unless AFTERTALK_UPDATE_CHECK_TEST_MODE=1
        let debugAuto = UpdateCheckPolicy.evaluate(
            trigger: .automatic,
            channel: .debianAPT,
            automaticChecksEnabled: true,
            environment: [:],
            isDebugBuild: true
        )
        if case .skipped = debugAuto {} else { Issue.record("Expected DEBUG automatic check skipped") }

        let debugOverride = UpdateCheckPolicy.evaluate(
            trigger: .automatic,
            channel: .debianAPT,
            automaticChecksEnabled: true,
            environment: ["AFTERTALK_UPDATE_CHECK_TEST_MODE": "1"],
            isDebugBuild: true
        )
        #expect(debugOverride == .allowed)

        // 24-hour cadence check
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(UpdateCheckPolicy.isAutomaticCheckDue(lastCheck: nil, now: now))
        #expect(!UpdateCheckPolicy.isAutomaticCheckDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        #expect(UpdateCheckPolicy.isAutomaticCheckDue(lastCheck: now.addingTimeInterval(-86401), now: now))
    }

    // MARK: - Service End-to-End (Mock, File URL, and Loopback NIO HTTP with 302 Redirect)

    private struct StubFetcher: UpdateManifestFetching {
        let handler: @Sendable (URL) async throws -> Data
        func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data {
            try await handler(url)
        }
    }

    @Test("UpdateCheckService compares versions and handles offline errors gracefully")
    func serviceComparisonAndOffline() async throws {
        let manifest = UpdateManifest(
            version: "1.3.0",
            tag: "v1.3.0",
            releaseURL: "https://github.com/codebutler/AfterTalk/releases/tag/v1.3.0",
            releaseNotes: "• Update system"
        )
        let manifestBytes = try manifest.encodedJSON()

        let olderConfig = UpdateCheckConfiguration(
            detection: .init(channel: .debianAPT, reason: "test"),
            currentVersion: .init(version: SemanticVersion("1.2.0"), displayString: "1.2.0", source: "test"),
            architecture: .x86_64
        )
        let service = UpdateCheckService(
            configuration: olderConfig,
            fetcher: StubFetcher { _ in manifestBytes }
        )
        let status = await service.check(trigger: .manual, environment: [:], isDebugBuild: false)
        if case .updateAvailable(let result) = status {
            #expect(result.isUpdateAvailable)
            #expect(result.latestVersion == "1.3.0")
            #expect(result.instructions.primaryCommand == "sudo apt update && sudo apt upgrade")
        } else {
            Issue.record("Expected .updateAvailable, got \(status)")
        }

        // Up-to-date check
        let sameConfig = UpdateCheckConfiguration(
            detection: .init(channel: .debianAPT, reason: "test"),
            currentVersion: .init(version: SemanticVersion("1.3.0"), displayString: "1.3.0", source: "test"),
            architecture: .x86_64
        )
        let sameService = UpdateCheckService(
            configuration: sameConfig,
            fetcher: StubFetcher { _ in manifestBytes }
        )
        let sameStatus = await sameService.check(trigger: .manual, environment: [:], isDebugBuild: false)
        if case .upToDate(let result) = sameStatus {
            #expect(!result.isUpdateAvailable)
        } else {
            Issue.record("Expected .upToDate, got \(sameStatus)")
        }

        // Offline / network failure maps cleanly to .failed without throwing
        let offlineService = UpdateCheckService(
            configuration: olderConfig,
            fetcher: StubFetcher { _ in throw UpdateFetchError.offline("network down") }
        )
        let failedStatus = await offlineService.check(trigger: .manual, environment: [:], isDebugBuild: false)
        if case .failed(let message) = failedStatus {
            #expect(message.contains("internet connection"))
        } else {
            Issue.record("Expected .failed, got \(failedStatus)")
        }

        // Default manifest URL points to Cloudflare R2 and falls back to GitHub Releases on primary failure
        #expect(UpdateManifest.defaultURL.absoluteString == "https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/latest.json")
        #expect(UpdateCheckConfiguration.defaultManifestURL == UpdateManifest.defaultURL)

        let fallbackService = UpdateCheckService(
            configuration: olderConfig,
            fetcher: StubFetcher { url in
                if url == UpdateManifest.defaultURL {
                    throw UpdateFetchError.httpStatus(404)
                }
                #expect(url == UpdateManifest.fallbackGitHubURL)
                return manifestBytes
            }
        )
        let fallbackStatus = await fallbackService.check(trigger: .manual, environment: [:], isDebugBuild: false)
        if case .updateAvailable(let result) = fallbackStatus {
            #expect(result.latestVersion == "1.3.0")
        } else {
            Issue.record("Expected fallback to GitHub Releases to succeed, got \(fallbackStatus)")
        }
    }

    @Test("FileUpdateManifestFetcher reads file:// manifests off the cooperative pool")
    func fileManifestFetcher() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-update-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let manifestURL = tmpDir.appendingPathComponent("latest.json")
        let manifest = UpdateManifest(
            version: "2.0.0",
            tag: "v2.0.0",
            releaseURL: "https://github.com/codebutler/AfterTalk/releases/tag/v2.0.0"
        )
        try manifest.encodedJSON().write(to: manifestURL)

        let config = UpdateCheckConfiguration(
            manifestURL: manifestURL,
            detection: .init(channel: .archAUR, reason: "test"),
            currentVersion: .init(version: SemanticVersion("1.9.0"), displayString: "1.9.0", source: "test")
        )
        let service = UpdateCheckService(configuration: config)
        let status = await service.check(trigger: .manual, environment: [:], isDebugBuild: false)
        if case .updateAvailable(let result) = status {
            #expect(result.latestVersion == "2.0.0")
            #expect(result.instructions.commands == ["sudo pacman -Syu"])
        } else {
            Issue.record("Expected .updateAvailable from file:// manifest, got \(status)")
        }
    }

    #if !os(WASI)
    @Test("NIOUpdateManifestFetcher follows HTTP 302 redirects and fetches latest.json over loopback")
    func nioLoopbackRedirectFetch() async throws {
        let payload = try UpdateManifest(
            version: "1.5.0",
            tag: "v1.5.0",
            releaseURL: "https://github.com/codebutler/AfterTalk/releases/tag/v1.5.0",
            releaseNotes: "• Loopback NIO redirect test"
        ).encodedJSON()

        final class RedirectTestHandler: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = HTTPServerRequestPart
            typealias OutboundOut = HTTPServerResponsePart
            let payload: Data
            var uri: String = "/"

            init(payload: Data) { self.payload = payload }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                switch unwrapInboundIn(data) {
                case .head(let req):
                    uri = req.uri
                case .body:
                    break
                case .end:
                    let channel = context.channel
                    if uri == "/releases/latest/download/latest.json" {
                        var headers = HTTPHeaders()
                        headers.add(name: "Location", value: "/objects/v1.5.0/latest.json")
                        headers.add(name: "Content-Length", value: "0")
                        headers.add(name: "Connection", value: "close")
                        let head = HTTPResponseHead(version: .http1_1, status: .found, headers: headers)
                        context.write(wrapOutboundOut(.head(head)), promise: nil)
                        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                            channel.close(promise: nil)
                        }
                    } else {
                        var headers = HTTPHeaders()
                        headers.add(name: "Content-Type", value: "application/json")
                        headers.add(name: "Content-Length", value: "\(payload.count)")
                        headers.add(name: "Connection", value: "close")
                        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
                        context.write(wrapOutboundOut(.head(head)), promise: nil)
                        var buf = channel.allocator.buffer(capacity: payload.count)
                        buf.writeBytes(payload)
                        context.write(wrapOutboundOut(.body(.byteBuffer(buf))), promise: nil)
                        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                            channel.close(promise: nil)
                        }
                    }
                }
            }
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let serverChannel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(RedirectTestHandler(payload: payload))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        let port = try #require(serverChannel.localAddress?.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/releases/latest/download/latest.json"))

        let fetched = try await NIOUpdateManifestFetcher().fetch(url, timeoutSeconds: 5)
        try? await serverChannel.close().get()
        try? await group.shutdownGracefully()

        let parsed = try UpdateManifest.parse(fetched)
        #expect(parsed.version == "1.5.0")
        #expect(parsed.tag == "v1.5.0")
    }
    #endif

    // MARK: - Release Automation Script Verification

    @Test("scripts/generate-update-manifest.py produces a valid latest.json and Sparkle appcast.xml")
    func releaseGeneratorScriptRoundTrip() async throws {
        // Resolve repository root from #filePath (Tests/AfterTalkClientTests/UpdateSystemTests.swift)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot.appendingPathComponent("scripts/generate-update-manifest.py")
        guard FileManager.default.fileExists(atPath: scriptURL.path) else { return }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-gen-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Seed synthetic release assets
        try Data("dmg-bytes".utf8).write(to: tmpDir.appendingPathComponent("AfterTalk-1.3.0-macOS.dmg"))
        try Data("deb-bytes".utf8).write(to: tmpDir.appendingPathComponent("aftertalk_1.3.0_amd64.deb"))
        try Data("appimage-bytes".utf8).write(to: tmpDir.appendingPathComponent("AfterTalk-1.3.0-linux-x86_64.AppImage"))
        try Data("zsync-bytes".utf8).write(to: tmpDir.appendingPathComponent("AfterTalk-1.3.0-linux-x86_64.AppImage.zsync"))

        try Data("tarball-bytes".utf8).write(to: tmpDir.appendingPathComponent("AfterTalk-1.3.0-linux-x86_64.tar.gz"))
        try Data("cli-bytes".utf8).write(to: tmpDir.appendingPathComponent("AfterTalk-CLI-1.3.0-linux-x86_64.tar.gz"))

        let manifestOut = tmpDir.appendingPathComponent("latest.json")
        let appcastOut = tmpDir.appendingPathComponent("appcast.xml")

        // Run python3 off Swift's cooperative pool
        let exitCode: Int32 = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = [
                    "python3",
                    scriptURL.path,
                    "--tag", "v1.3.0",
                    "--version", "1.3.0",
                    "--build-number", "42",
                    "--assets-dir", tmpDir.path,
                    "--output-manifest", manifestOut.path,
                    "--output-appcast", appcastOut.path,
                    "--sparkle-signature", "TEST_EDDSA_SIGNATURE_BASE64==",
                    "--published-at", "2026-12-27T14:00:00Z",
                ]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        #expect(exitCode == 0)

        let manifestData = try Data(contentsOf: manifestOut)
        let manifest = try UpdateManifest.parse(manifestData)
        #expect(manifest.version == "1.3.0")
        #expect(manifest.tag == "v1.3.0")
        #expect(manifest.downloads[UpdateAssetKey.macOSDMG]?.size == 9)
        #expect(manifest.downloads[UpdateAssetKey.debianDesktop(.x86_64)]?.fileName == "aftertalk_1.3.0_amd64.deb")
        #expect(manifest.downloads[UpdateAssetKey.appImage(.x86_64)]?.fileName == "AfterTalk-1.3.0-linux-x86_64.AppImage")
        #expect(manifest.downloads[UpdateAssetKey.appImageZsync(.x86_64)]?.fileName == "AfterTalk-1.3.0-linux-x86_64.AppImage.zsync")
        #expect(manifest.downloads[UpdateAssetKey.tarball(.x86_64)]?.fileName == "AfterTalk-1.3.0-linux-x86_64.tar.gz")
        #expect(manifest.downloads["linux-cli-tarball-x86_64"]?.fileName == "AfterTalk-CLI-1.3.0-linux-x86_64.tar.gz")
        #expect(manifest.downloads[UpdateAssetKey.appcast]?.fileName == "appcast.xml")

        let appcastText = try String(contentsOf: appcastOut, encoding: .utf8)
        #expect(appcastText.contains("sparkle:edSignature=\"TEST_EDDSA_SIGNATURE_BASE64==\""))
        #expect(appcastText.contains("AfterTalk-1.3.0-macOS.dmg"))
        #expect(appcastText.contains("<sparkle:version>42</sparkle:version>"))
        #expect(appcastText.contains("<sparkle:shortVersionString>1.3.0</sparkle:shortVersionString>"))
    }
}
