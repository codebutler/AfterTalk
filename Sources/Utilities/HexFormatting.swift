// HexFormatting.swift
// Utilities
//
// printf-free number formatting: zero-padded hex and fixed decimals.
//
// `String(format:)` formats through NSString, which on platforms without
// Darwin's Foundation pulls in the ICU-backed FoundationInternationalization.
// These helpers are plain Swift, so every platform shares one code path.

extension BinaryInteger {
    /// Hexadecimal, zero-padded to at least `digits` digits (`%0<digits>X`).
    ///
    /// Negative values print as their two's complement in the type's width,
    /// as printf does for a value of that width.
    public func hex(_ digits: Int = 2, uppercase: Bool = true) -> String {
        let bits = UInt64(truncatingIfNeeded: self) & (bitWidth >= 64 ? .max : (1 << UInt64(bitWidth)) - 1)
        let text = String(bits, radix: 16, uppercase: uppercase)
        return text.count >= digits ? text : String(repeating: "0", count: digits - text.count) + text
    }
}

extension Sequence where Element == UInt8 {
    /// Every byte as two hex digits, joined by `separator` ("0A 1B").
    public func hex(separator: String = "", uppercase: Bool = true) -> String {
        map { $0.hex(2, uppercase: uppercase) }.joined(separator: separator)
    }
}

extension BinaryFloatingPoint {
    /// Fixed-point decimal with `places` fraction digits, rounded as printf's
    /// `%.<places>f` rounds: by the exact binary value, ties to even.
    public func fixed(_ places: Int) -> String {
        let value = Double(self)
        guard value.isFinite else { return value.isNaN ? "nan" : (value < 0 ? "-inf" : "inf") }
        let places = max(0, min(places, 15))
        var scale = 1.0
        for _ in 0..<places { scale *= 10 }  // exact for 10^0 ... 10^15
        let magnitude = abs(value)
        let product = magnitude * scale
        guard product < 9.0e18 else { return String(value) }
        // product + error is exactly magnitude * scale (fused multiply-add).
        let error = (-product).addingProduct(magnitude, scale)
        var units = product.rounded(.down)
        let fraction = product - units
        if fraction > 0.5 || (fraction == 0.5 && (error > 0 || (error == 0 && units.truncatingRemainder(dividingBy: 2) == 1))) {
            units += 1
        }
        let whole = UInt64(units) / UInt64(scale)
        let decimals = UInt64(units) % UInt64(scale)
        var text = (value.sign == .minus ? "-" : "") + String(whole)
        if places > 0 {
            let digits = String(decimals)
            text += "." + String(repeating: "0", count: places - digits.count) + digits
        }
        return text
    }
}
