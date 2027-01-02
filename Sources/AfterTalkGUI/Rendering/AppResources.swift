// AppResources.swift
// AfterTalkGUI
//
// Locates bundled fonts and icons.
//
// The GUI builds three ways:
// 1. As a SwiftPM executable target for development, where resources live in
//    a sibling `AfterTalk_AfterTalkGUI.resources` bundle reachable via
//    `Bundle.module`.
// 2. As a system-packaged Linux binary (`/usr/bin/AfterTalkGUI`), where
//    `AfterTalk_AfterTalkGUI.resources` is installed under
//    `/usr/share/aftertalk/` (or `$XDG_DATA_DIRS/aftertalk/`), or as an unpacked
//    `.tar.gz`, where it sits in `../share/aftertalk/` relative to `bin/`.
// 3. As the shipping macOS Xcode application target, where resources are copied
//    into the `.app` bundle's Resources directory and `Bundle.module` does not
//    exist.
// Everything goes through `AppResources.bundle` so callers never care which
// layout is active.

import Foundation
import AfterTalkClient

/// Finds the bundled fonts and icons in each way that the app is built.
enum AppResources {
    #if os(Linux) && SWIFT_PACKAGE
    static let bundle: Bundle = locateLinuxResourceBundle()

    /// Resolves the SwiftPM resource bundle on Linux without trapping when
    /// `AfterTalkGUI` is installed into `/usr/bin` and its resources live in
    /// `/usr/share/aftertalk/AfterTalk_AfterTalkGUI.resources`.
    private static func locateLinuxResourceBundle() -> Bundle {
        // Swift 6.2 (native build system) emits `.resources`; Swift 6.4+ (`swiftbuild`) emits `.bundle`.
        let bundleNames = [
            "AfterTalk_AfterTalkGUI.resources",
            "AfterTalk_AfterTalkGUI.bundle",
        ]

        // 1. Prefer the bundle alongside the running binary (local `swift build` / `swift run`).
        for bundleName in bundleNames {
            let siblingURL = Bundle.main.bundleURL.appendingPathComponent(bundleName, isDirectory: true)
            if let sibling = Bundle(url: siblingURL) {
                return sibling
            }
        }

        // 2. The matching `<prefix>/share/aftertalk` next to `<prefix>/bin`, so an unpacked
        //    `.tar.gz` runs from any folder, including through a symlink to the binary.
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let sharedData = AfterTalkBuildInfo.sharedDataDirectory(forExecutable: executable.path)
            for bundleName in bundleNames {
                if let packaged = Bundle(url: sharedData.appendingPathComponent(bundleName, isDirectory: true)) {
                    return packaged
                }
            }
        }

        // 3. Search XDG_DATA_DIRS (freedesktop Base Directory Spec default: /usr/local/share:/usr/share).
        let xdgDataDirs = ProcessInfo.processInfo.environment["XDG_DATA_DIRS"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/local/share:/usr/share"
        for dir in xdgDataDirs.split(separator: ":").map(String.init) where !dir.isEmpty {
            for bundleName in bundleNames {
                let packagedURL = URL(fileURLWithPath: dir, isDirectory: true)
                    .appendingPathComponent("aftertalk", isDirectory: true)
                    .appendingPathComponent(bundleName, isDirectory: true)
                if let packaged = Bundle(url: packagedURL) {
                    return packaged
                }
            }
        }

        // 4. Fallback to SwiftPM's generated accessor.
        return Bundle.module
    }
    #elseif SWIFT_PACKAGE
    static let bundle = Bundle.module
    #else
    static let bundle = Bundle.main
    #endif
}
