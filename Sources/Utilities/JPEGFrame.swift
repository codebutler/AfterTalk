#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Reads the size and orientation of a JPEG image from its headers, without decoding it (ITU-T T.81, Annex B).
public enum JPEGFrame {
    /// The width and height in pixels, or `nil` if `jpeg` has no readable frame header.
    ///
    /// The frame header, SOFn, holds the precision, the number of lines and the samples per line (T.81, B.2.2).
    public static func size(of jpeg: Data) -> (width: Int, height: Int)? {
        // SOF0 to SOF15; 0xC4 is DHT, 0xC8 is JPG and 0xCC is DAC (table B.1).
        guard let header = firstSegment(of: jpeg, where: { marker, _ in
            (0xC0...0xCF).contains(marker) && ![0xC4, 0xC8, 0xCC].contains(marker)
        }), header.count >= 5 else { return nil }
        let height = Int(header.readUInt16(at: 1)), width = Int(header.readUInt16(at: 3))
        // A height of 0 is given later, by a DNL segment (B.2.5).
        return width > 0 && height > 0 ? (width, height) : nil
    }

    /// How the picture has to be turned or mirrored to be upright, 1 to 8, where 1 is not at all and also the
    /// answer if the file doesn't say. `nil` if `jpeg` is only the start of a file and ends before it is clear.
    ///
    /// The APP1 segment of a photo holds "Exif", two zero bytes and a TIFF header: the byte order, 42 and the
    /// offset of a directory with entries of 12 bytes (EXIF 2.3, Sections 4.5.2 and 4.6.2). Tag 274 is the
    /// orientation, one SHORT at the start of the entry's value (Section 4.6.4).
    public static func orientation(of jpeg: Data) -> Int? {
        guard let exif = firstSegment(of: jpeg, where: { $0 == 0xE1 && $1.starts(with: Array("Exif\0\0".utf8)) }) else { return nil }
        let tiff = exif.dropFirst(6)
        let isLittleEndian = tiff.starts(with: [0x49, 0x49])
        guard isLittleEndian || tiff.starts(with: [0x4D, 0x4D]) else { return 1 }
        func short(_ at: Int) -> Int {
            let value = tiff.readUInt16(at: at)
            return Int(isLittleEndian ? value.byteSwapped : value)
        }
        let directory = isLittleEndian ? short(4) | short(6) << 16 : short(4) << 16 | short(6)
        for entry in 0..<short(directory) {
            let at = directory + 2 + 12 * entry
            guard at + 12 <= tiff.count else { return 1 }
            if short(at) == 274 { return (1...8).contains(short(at + 8)) ? short(at + 8) : 1 }
        }
        return 1
    }

    /// What follows the length in the first segment before the image data that `isWanted`, by its marker and
    /// contents. Empty if there is none, `nil` if `jpeg` ends before that is clear.
    ///
    /// A file is a list of segments, each with a marker (`0xFF` and a code) and, apart from a few markers, a
    /// big-endian length that counts itself (T.81, B.1.1.3 and B.1.1.4).
    private static func firstSegment(of jpeg: Data, where isWanted: (UInt8, Data) -> Bool) -> Data? {
        guard jpeg.starts(with: [0xFF, 0xD8]) else { return Data() }
        var at = 2
        while at + 3 < jpeg.count {
            guard jpeg.byte(at: at) == 0xFF, let marker = jpeg.byte(at: at + 1) else { return Data() }
            // Any number of 0xFF may stand before a marker (B.1.1.2).
            if marker == 0xFF { at += 1; continue }
            // TEM and RSTn stand alone (table B.1).
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { at += 2; continue }
            // The image data (SOS) or the end (EOI).
            if marker == 0xDA || marker == 0xD9 { return Data() }
            let length = Int(jpeg.readUInt16(at: at + 2))
            guard length >= 2 else { return Data() }
            let contents = jpeg.dropFirst(at + 4).prefix(length - 2)
            guard contents.count == length - 2 else { return nil }
            if isWanted(marker, contents) { return contents }
            at += 2 + length
        }
        return nil
    }
}
