// SecretBytes.swift
// Utilities
//
// Comparing and wiping passwords, keys and authentication codes.

/// Compare two byte strings without revealing, by the time taken, how much of them matches.
///
/// The length is not secret: strings of different lengths are unequal at once.
public func constantTimeEqual(_ lhs: some Collection<UInt8>, _ rhs: some Collection<UInt8>) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var difference: UInt8 = 0
    for (a, b) in zip(lhs, rhs) { difference |= a ^ b }
    return difference == 0
}

extension Array where Element == UInt8 {
    /// Overwrite every byte with 0 (key material, passwords) before the
    /// array is dropped. Best effort: copies already made elsewhere remain.
    public mutating func zeroFill() {
        for index in indices { self[index] = 0 }
    }
}
