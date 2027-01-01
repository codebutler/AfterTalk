// OptOutMarker.swift
// Utilities
//
// "No, thanks" to telemetry and crash reports, kept where the app and `aft` both look.

#if os(WASI)
// Full Foundation would add its language data to the web builds.
public import FoundationEssentials
#else
public import Foundation
#endif

/// An empty file that says that the user of this computer turned something off.
///
/// The desktop app and `aft` keep separate preferences (`UserDefaults` is one store per program), so a
/// switch in the app would not reach the servers that the same person runs with `aft`. Both read these
/// files in `~/.config/aftertalk`.
public struct OptOutMarker: Sendable {
    private let url: URL

    /// The marker with this file name in `directory`.
    public init(name: String, directory: URL) {
        url = directory.appendingPathComponent(name)
    }

    /// The marker in `~/.config/aftertalk` for the program's own preferences (`isStandard`), none for
    /// others. The web demo has no other programs to tell.
    public static func shared(name: String, isStandard: Bool) -> OptOutMarker? {
        #if os(WASI)
        return nil
        #else
        guard isStandard else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return OptOutMarker(name: name, directory: home.appendingPathComponent(".config/aftertalk", isDirectory: true))
        #endif
    }

    /// Send no usage counts.
    public static let telemetryName = "no-telemetry"
    /// Send no crash reports.
    public static let crashReportsName = "no-crash-reports"

    /// Whether the user turned it off. Setting it writes or removes the file; the preferences of the
    /// program itself still hold the answer if that fails.
    public var isSet: Bool {
        get { FileManager.default.fileExists(atPath: url.path) }
        nonmutating set {
            guard newValue != isSet else { return }
            if newValue {
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? Data().write(to: url)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
