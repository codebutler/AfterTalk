// QuarantineMark.swift
// Utilities
//
// Tells macOS that a file came from another computer.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
#if os(macOS)
import CoreServices
#endif

extension URL {
    /// Marks a file that came from a server or a peer, as browsers and AirDrop do. macOS then checks a program
    /// before it is opened the first time (`LSQuarantine.h`, `com.apple.quarantine`).
    ///
    /// Does nothing on other systems, and nothing on a disk that can't store the mark: that is no reason to
    /// refuse a download.
    public func markAsDownloaded() {
        #if os(macOS)
        var url = self
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "AfterTalk",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        try? url.setResourceValues(values)
        #endif
    }

    /// Whether the file has the mark of a download, also from another program. Always `false` on other systems.
    public var isMarkedAsDownloaded: Bool {
        #if os(macOS)
        return (try? resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil
        #else
        return false
        #endif
    }
}
