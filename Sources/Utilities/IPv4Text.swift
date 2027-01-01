// IPv4Text.swift
// Utilities

/// The one way to read and write an IPv4 address as text, such as `192.168.1.10`.
///
/// It accepts exactly four decimal numbers from 0 to 255 of one to three ASCII digits. Leading zeros
/// stay decimal (`010` is ten), unlike in `inet_aton`, which reads them as octal. White space is not
/// accepted, so trim the text first where a person typed it.
public enum IPv4Text {
    /// The address in host byte order, or nil if `text` is not an IPv4 address.
    public static func parse(_ text: some StringProtocol) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var address: UInt32 = 0
        for part in parts {
            // `UInt8` alone would also accept a sign, as in "+1".
            guard (1...3).contains(part.utf8.count), part.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let number = UInt8(part) else { return nil }
            address = address << 8 | UInt32(number)
        }
        return address
    }

    /// The four numbers of the address in network byte order, or nil if `text` is not an IPv4 address.
    public static func octets(_ text: some StringProtocol) -> [UInt8]? {
        parse(text)?.bigEndianBytes
    }

    /// The text for an address in host byte order.
    public static func format(_ address: UInt32) -> String {
        "\(address >> 24).\(address >> 16 & 0xFF).\(address >> 8 & 0xFF).\(address & 0xFF)"
    }
}
