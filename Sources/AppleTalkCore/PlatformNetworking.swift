#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Errors that can occur during platform-specific networking operations.
public enum PlatformNetworkingError: Error, CustomStringConvertible {
    case failedToQueryInterfaces
    case interfaceNotFound(String)
    case invalidMACLength(Int)
    case invalidMACFormat
    case unsupportedPlatform

    public var description: String {
        switch self {
        case .failedToQueryInterfaces:
            return "Failed to query network interfaces"
        case .interfaceNotFound(let name):
            return "Interface not found: \(name)"
        case .invalidMACLength(let length):
            return "Invalid MAC address length: \(length)"
        case .invalidMACFormat:
            return "Invalid MAC address format"
        case .unsupportedPlatform:
            return "Unsupported platform"
        }
    }
}
