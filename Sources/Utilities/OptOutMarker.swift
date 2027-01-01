// OptOutMarker.swift
// Utilities
//
// "No, thanks" to telemetry and crash reports, kept where the app and `aft` both look.

#if !os(WASI)
public import Foundation

/// An empty file that says that the user of this computer turned something off.
///
/// The desktop app and `aft` keep separate preferences (`UserDefaults` is one store per program), so a
/// switch in the app would not reach the servers that the same person runs with `aft`. Both read these
/// files in `~/.config/aftertalk`.
public struct OptOutMarker: Sendable {
    private let url: URL

    /// The marker with this file name in `directory`.
    public init(name: String, directory: URL = Self.sharedDirectory) {
        url = directory.appendingPathComponent(name)
    }

    /// Send no usage counts.
    public static let telemetryName = "no-telemetry"
    /// Send no crash reports.
    public static let crashReportsName = "no-crash-reports"

    /// `~/.config/aftertalk`, on macOS and Linux.
    public static var sharedDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/aftertalk", isDirectory: true)
    }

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
#endif
