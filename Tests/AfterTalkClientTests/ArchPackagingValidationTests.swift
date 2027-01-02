// ArchPackagingValidationTests.swift
// AfterTalkClientTests
//
// Validates Arch Linux / Omarchy packaging files (`packaging/arch/PKGBUILD`,
// `PKGBUILD-bin`, `aftertalk.install`, `aftertalk.desktop`, and hicolor PNG icons).

import Foundation
#if !os(WASI)
import Dispatch
#endif
import Testing

@Suite("Arch Linux & Omarchy Packaging Validation")
struct ArchPackagingValidationTests {
    /// Resolves `packaging/arch/` relative to this test source file.
    private static var archDirURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AfterTalkClientTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("packaging/arch", isDirectory: true)
    }

    @Test("aftertalk.desktop contains all required freedesktop keys for Omarchy and standard Linux launchers")
    func desktopEntryKeys() throws {
        let desktopURL = Self.archDirURL.appendingPathComponent("aftertalk.desktop")
        let contents = try String(contentsOf: desktopURL, encoding: .utf8)

        var sawDesktopEntryHeader = false
        var inDesktopEntry = false
        var keys: [String: String] = [:]

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inDesktopEntry = (line == "[Desktop Entry]")
                if inDesktopEntry { sawDesktopEntryHeader = true }
                continue
            }
            if inDesktopEntry, let eqIdx = line.firstIndex(of: "=") {
                let k = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
                let v = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                keys[k] = v
            }
        }

        #expect(sawDesktopEntryHeader)
        #expect(keys["Type"] == "Application")
        #expect(keys["Name"] == "AfterTalk")
        #expect(keys["Exec"] == "AfterTalkGUI")
        #expect(keys["Icon"] == "aftertalk")
        #expect(keys["Categories"] == "Network;FileTransfer;Utility;")
        #expect(keys["StartupWMClass"] == "AfterTalkGUI")
        #expect(keys["Terminal"] == "false")
    }

    @Test("Hicolor PNG app icons exist with valid PNG headers and exact pixel dimensions")
    func hicolorPNGIcons() throws {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let expectedSizes = [16, 32, 128, 256, 512]

        for size in expectedSizes {
            let iconURL = Self.archDirURL
                .appendingPathComponent("icons/hicolor/\(size)x\(size)/apps/aftertalk.png")
            let data = try Data(contentsOf: iconURL)
            #expect(data.count >= 24, "Icon too small: \(iconURL.path)")
            #expect(Array(data.prefix(8)) == pngSignature, "Invalid PNG magic: \(iconURL.path)")
            #expect(String(bytes: data[12..<16], encoding: .ascii) == "IHDR")

            let width = (UInt32(data[16]) << 24) | (UInt32(data[17]) << 16) | (UInt32(data[18]) << 8) | UInt32(data[19])
            let height = (UInt32(data[20]) << 24) | (UInt32(data[21]) << 16) | (UInt32(data[22]) << 8) | UInt32(data[23])
            #expect(width == UInt32(size) && height == UInt32(size), "Unexpected dimensions \(width)x\(height) for \(iconURL.path)")
        }
    }

    @Test("PKGBUILD, PKGBUILD-bin, and aftertalk.install pass bash -n syntax validation and declare required metadata")
    func pkgbuildAndInstallScriptValidation() async throws {
        let pkgbuild = try String(contentsOf: Self.archDirURL.appendingPathComponent("PKGBUILD"), encoding: .utf8)
        let pkgbuildBin = try String(contentsOf: Self.archDirURL.appendingPathComponent("PKGBUILD-bin"), encoding: .utf8)
        let installScript = try String(contentsOf: Self.archDirURL.appendingPathComponent("aftertalk.install"), encoding: .utf8)

        for content in [pkgbuild, pkgbuildBin] {
            #expect(content.contains("arch=('x86_64' 'aarch64')"))
            #expect(content.contains("'sdl3'"))
            #expect(content.contains("'libgl'"))
            #expect(content.contains("'libpng'"))
            #expect(content.contains("'fuse3'"))
            #expect(content.contains("ghostscript:"))
            #expect(content.contains("cups:"))
            #expect(content.contains("install=aftertalk.install"))
        }

        // The package names no Swift runtime in `depends`, so every build has it inside.
        for line in pkgbuild.split(separator: "\n") where line.contains("swift build") {
            #expect(line.contains("--static-swift-stdlib"), "\(line)")
        }

        #expect(pkgbuildBin.contains("source_x86_64="))
        #expect(pkgbuildBin.contains("source_aarch64="))

        #expect(installScript.contains("post_install()"))
        #expect(installScript.contains("post_upgrade()"))
        #expect(installScript.contains("cap_net_raw,cap_net_bind_service=p"))
        #expect(installScript.contains("/usr/bin/aft"))
        #expect(installScript.contains("/usr/bin/AfterTalkGUI"))
        #expect(installScript.contains("|| true"))

        #if !os(WASI)
        let bashPath = "/bin/bash"
        if FileManager.default.isExecutableFile(atPath: bashPath) {
            for filename in ["PKGBUILD", "PKGBUILD-bin", "aftertalk.install", "validate-packaging.sh"] {
                let fileURL = Self.archDirURL.appendingPathComponent(filename)
                // Run blocking `Process.waitUntilExit()` off Swift's cooperative thread pool.
                let (status, errText): (Int32, String) = try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let process = Process()
                            process.executableURL = URL(fileURLWithPath: bashPath)
                            process.arguments = ["-n", fileURL.path]
                            let errPipe = Pipe()
                            process.standardError = errPipe
                            try process.run()
                            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                            process.waitUntilExit()
                            let text = String(data: errData, encoding: .utf8) ?? ""
                            continuation.resume(returning: (process.terminationStatus, text))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                #expect(status == 0, "bash -n failed for \(filename): \(errText)")
            }
        }
        #endif
    }
}
