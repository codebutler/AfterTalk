import Foundation
import AppleTalkCore

/// CLI wrapper around library's AddressParser for backward compatibility
enum AppleTalkAddressParser {
    static func parse(_ text: String) throws -> AppleTalkAddress {
        do {
            return try AddressParser.parseAddress(text)
        } catch let error as DiscoveryError {
            throw AppleTalkDiscoveryError.notAvailable(error.localizedDescription)
        }
    }
}
