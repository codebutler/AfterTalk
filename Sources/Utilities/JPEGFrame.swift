#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Reads the size of a JPEG image from its frame header, without decoding it (ITU-T T.81, Annex B).
public enum JPEGFrame {
    /// The width and height in pixels, or `nil` if `jpeg` has no readable frame header.
    ///
    /// A file is a list of segments, each with a marker (`0xFF` and a code) and, apart from a few markers, a
    /// big-endian length that counts itself (T.81, B.1.1.3 and B.1.1.4). The frame header, SOFn, comes before the
    /// first scan and holds the precision, the number of lines and the samples per line (B.2.2).
    public static func size(of jpeg: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](jpeg)
        guard bytes.starts(with: [0xFF, 0xD8]) else { return nil }
        var at = 2
        while at + 3 < bytes.count, bytes[at] == 0xFF {
            let marker = bytes[at + 1]
            // Any number of 0xFF may stand before a marker (B.1.1.2).
            if marker == 0xFF { at += 1; continue }
            // TEM and RSTn stand alone (table B.1).
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { at += 2; continue }
            // The image data (SOS) or the end (EOI) without a frame header before it.
            if marker == 0xDA || marker == 0xD9 { return nil }
            let length = Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
            guard length >= 2 else { return nil }
            // SOF0 to SOF15; 0xC4 is DHT, 0xC8 is JPG and 0xCC is DAC (table B.1).
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                guard length >= 8, at + 8 < bytes.count else { return nil }
                let height = Int(bytes[at + 5]) << 8 | Int(bytes[at + 6])
                let width = Int(bytes[at + 7]) << 8 | Int(bytes[at + 8])
                // A height of 0 is given later, by a DNL segment (B.2.5).
                return width > 0 && height > 0 ? (width, height) : nil
            }
            at += 2 + length
        }
        return nil
    }
}
