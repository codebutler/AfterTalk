// MacIconParser.swift
// Utilities
//
// Parser for Classic Mac icon formats

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
#if canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

/// Parser for Classic Mac icon formats
///
/// Supported formats:
/// - ics# (16x16, 1-bit with mask, 64 bytes)
/// - ics4 (16x16, 4-bit color, 128 bytes)
/// - ics8 (16x16, 8-bit color, 256 bytes)
/// - ICN# (32x32, 1-bit with mask, 256 bytes)
/// - icl4 (32x32, 4-bit color, 512 bytes)
/// - icl8 (32x32, 8-bit color, 1024 bytes)
public enum MacIconParser {

    /// Parsed icon data
    public struct MacIcon: Sendable {
        public let width: Int
        public let height: Int
        public let rgba: Data  // RGBA pixel data (width * height * 4 bytes)

        public init(width: Int, height: Int, rgba: Data) {
            self.width = width
            self.height = height
            self.rgba = rgba
        }

        /// Convert to PNG data
        #if canImport(CoreGraphics)
        public func toPNG() -> Data? {
            guard width > 0, height > 0 else { return nil }
            let (pixelCount, ov1) = width.multipliedReportingOverflow(by: height)
            guard !ov1 else { return nil }
            let (requiredBytes, ov2) = pixelCount.multipliedReportingOverflow(by: 4)
            guard !ov2, rgba.count >= requiredBytes else { return nil }

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            // Straight (non-premultiplied) alpha avoids premultiplied RGB channel artifacts
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)

            guard let provider = CGDataProvider(data: rgba as CFData),
                  let cgImage = unsafe CGImage(
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo,
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  ) else { return nil }

            let mutableData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                "public.png" as CFString,
                1,
                nil
            ) else { return nil }

            CGImageDestinationAddImage(destination, cgImage, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }

            return mutableData as Data
        }
        #else
        /// Encodes this 32-bit RGBA icon as a standard 8-bit RGBA PNG (ISO/IEC 15948 / RFC 2083)
        /// using pure-Swift uncompressed RFC 1950/1951 zlib stored blocks so PNG export works on
        /// Linux and WASI without CoreGraphics or external C dependencies.
        public func toPNG() -> Data? {
            MacIconParser.encodePNG(rgba: rgba, width: width, height: height)
        }
        #endif
    }

    /// Encodes a straight-alpha 8-bit RGBA8888 pixel buffer as a standard PNG image
    /// (ISO/IEC 15948 / RFC 2083) in pure Swift using RFC 1950 zlib + RFC 1951 §3.2.4
    /// uncompressed stored blocks (`BTYPE=00`).
    ///
    /// Available on all platforms (macOS, Linux, and WASI) with zero C or CoreGraphics
    /// dependencies, allowing WASI PNG export and cross-platform encoder/decoder round-trip
    /// testing.
    ///
    /// - Parameters:
    ///   - rgba: Contiguous RGBA8888 pixel data (at least `width * height * 4` bytes).
    ///   - width: Image width in pixels (`> 0`).
    ///   - height: Image height in pixels (`> 0`).
    /// - Returns: Valid PNG file bytes (`\x89PNG\r\n\x1a\n` ... `IEND`), or `nil` if dimensions
    ///   are invalid or `rgba` is too small.
    public static func encodePNG(rgba: Data, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, ov1) = width.multipliedReportingOverflow(by: height)
        guard !ov1 else { return nil }
        let (requiredBytes, ov2) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !ov2, rgba.count >= requiredBytes else { return nil }

        // PNG 8-byte signature (ISO/IEC 15948 §5.2)
        var out = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        func appendBE32(_ data: inout Data, _ value: UInt32) {
            data.append(UInt8((value >> 24) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8(value & 0xFF))
        }

        func appendChunk(_ type: [UInt8], _ payload: Data) {
            appendBE32(&out, UInt32(payload.count))
            out.append(contentsOf: type)
            out.append(payload)
            appendBE32(&out, CRC32.pngChunk(type: type, data: payload))
        }

        // IHDR: 13-byte image header (ISO/IEC 15948 §11.2.2)
        var ihdr = Data(capacity: 13)
        appendBE32(&ihdr, UInt32(width))
        appendBE32(&ihdr, UInt32(height))
        ihdr.append(8) // bit depth = 8
        ihdr.append(6) // color type = 6 (truecolor + alpha / RGBA)
        ihdr.append(0) // compression method = 0 (deflate)
        ihdr.append(0) // filter method = 0 (adaptive)
        ihdr.append(0) // interlace method = 0 (none)
        appendChunk([0x49, 0x48, 0x44, 0x52], ihdr) // "IHDR"

        // Filtered scanlines: filter type 0 (None) + width * 4 RGBA bytes per row (ISO/IEC 15948 §9.2)
        let rowBytes = width * 4
        var scanlines = [UInt8]()
        scanlines.reserveCapacity(height * (1 + rowBytes))
        let rgbaBase = rgba.startIndex
        for y in 0..<height {
            scanlines.append(0)
            let start = rgbaBase + y * rowBytes
            scanlines.append(contentsOf: rgba[start..<(start + rowBytes)])
        }

        // RFC 1950 zlib stream wrapping RFC 1951 §3.2.4 uncompressed stored blocks (BTYPE=00)
        var zlib = Data(capacity: scanlines.count + (scanlines.count / 65535 + 1) * 5 + 6)
        zlib.append(0x78) // CMF: CM=8 (deflate), CINFO=7 (32K window)
        zlib.append(0x01) // FLG: FCHECK satisfies (0x78*256 + 0x01) % 31 == 0

        var offset = 0
        while offset < scanlines.count {
            let blockLen = min(65535, scanlines.count - offset)
            let isFinal: UInt8 = (offset + blockLen >= scanlines.count) ? 0x01 : 0x00
            zlib.append(isFinal) // BFINAL + BTYPE=00 (stored)
            let len16 = UInt16(blockLen)
            let nlen16 = ~len16
            zlib.append(UInt8(len16 & 0xFF))
            zlib.append(UInt8(len16 >> 8))
            zlib.append(UInt8(nlen16 & 0xFF))
            zlib.append(UInt8(nlen16 >> 8))
            zlib.append(contentsOf: scanlines[offset..<(offset + blockLen)])
            offset += blockLen
        }

        // RFC 1950 §8.2 Adler-32 checksum (big-endian)
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        for b in scanlines {
            s1 = (s1 + UInt32(b)) % 65521
            s2 = (s2 + s1) % 65521
        }
        appendBE32(&zlib, (s2 << 16) | s1)
        appendChunk([0x49, 0x44, 0x41, 0x54], zlib) // "IDAT"

        // IEND: empty trailer chunk (ISO/IEC 15948 §11.2.5)
        appendChunk([0x49, 0x45, 0x4E, 0x44], Data()) // "IEND"
        return out
    }

    /// Result of extracting an icon from a Classic Mac resource fork, including the
    /// matched icon resource type (`icl8`/`icl4`/`ICN#`/`ics8`/`ics4`/`ics#`) and ID.
    ///
    /// References:
    /// - *Inside Macintosh: More Macintosh Toolbox*, Chapter 5 "Icon Utilities" (pp. 5-5 to 5-9)
    /// - *Inside Macintosh: Macintosh Toolbox Essentials*, Chapter 7 "Finder Interface" (pp. 7-18 to 7-26, 7-49 to 7-53)
    public struct ExtractedMacIcon: Sendable {
        public let icon: MacIcon
        public let resourceType: String
        public let resourceID: Int16

        public init(icon: MacIcon, resourceType: String, resourceID: Int16) {
            self.icon = icon
            self.resourceType = resourceType
            self.resourceID = resourceID
        }
    }

    /// Custom icon resource ID (`kCustomIconResource`, set via Finder Get Info)
    public static let customIconResourceID: Int16 = -16455

    /// Conventional application icon family resource ID when no `BNDL`/`FREF` mapping is present.
    public static let defaultApplicationIconResourceID: Int16 = 128

    /// Icon type codes
    public static let smallIcon1Bit = "ics#"   // 16x16 1-bit with mask
    public static let smallIcon4Bit = "ics4"   // 16x16 4-bit color
    public static let smallIcon8Bit = "ics8"   // 16x16 8-bit color
    public static let largeIcon1Bit = "ICN#"   // 32x32 1-bit with mask
    public static let largeIcon4Bit = "icl4"   // 32x32 4-bit color
    public static let largeIcon8Bit = "icl8"   // 32x32 8-bit color

    /// All supported Classic Mac icon family resource types (32×32 and 16×16).
    public static let allIconTypeCodes: [String] = [
        largeIcon8Bit, largeIcon4Bit, largeIcon1Bit,
        smallIcon8Bit, smallIcon4Bit, smallIcon1Bit,
    ]

    /// Resolves icon family resource IDs declared by `BNDL` and `FREF` resources.
    ///
    /// Follows *Inside Macintosh: Macintosh Toolbox Essentials*, Chapter 7 "Finder Interface":
    /// - `BNDL` layout (Figure 7-11, p. 7-52): 4-byte owner signature, 2-byte owner ID,
    ///   2-byte `typeCount - 1`, then repeated `(resType: 4B, mappingCount - 1: 2B,
    ///   (localID: Int16, resourceID: Int16) × mappingCount)` tables for `'ICN#'` and `'FREF'`.
    /// - `FREF` layout (Figure 7-10, p. 7-50): 4-byte `fileType` (`'APPL'`, `'TEXT'`, etc.)
    ///   followed by 2-byte `localIconID` indexing into the `BNDL`'s `'ICN#'` table.
    ///
    /// - Parameters:
    ///   - resources: Parsed resource entries from a Classic Mac resource fork.
    ///   - fileType: Optional 4-character file type to match first (defaults to `"APPL"`).
    /// - Returns: Ordered, deduplicated icon family resource IDs referenced by `BNDL`/`FREF`.
    public static func bundleIconResourceIDs(
        from resources: [ResourceFork.Resource],
        fileType: String? = nil
    ) -> [Int16] {
        let bndlType = FourCharCode("BNDL")
        let frefType = FourCharCode("FREF")
        let icnHashType = FourCharCode(largeIcon1Bit)

        let bndlResources = resources
            .filter { $0.type == bndlType }
            .sorted { lhs, rhs in
                if lhs.id == defaultApplicationIconResourceID && rhs.id != defaultApplicationIconResourceID { return true }
                if rhs.id == defaultApplicationIconResourceID && lhs.id != defaultApplicationIconResourceID { return false }
                return lhs.id < rhs.id
            }
        guard !bndlResources.isEmpty else { return [] }

        let frefByID: [Int16: ResourceFork.Resource] = Dictionary(
            resources.filter { $0.type == frefType }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let desiredType: FourCharCode? = {
            guard let ft = fileType, !ft.isEmpty else { return nil }
            return FourCharCode(ft)
        }()
        let applType = FourCharCode("APPL")

        var primaryIDs = OrderedIDs()
        var applIDs = OrderedIDs()
        var secondaryIDs = OrderedIDs()

        // A resource map can list the same data under thousands of IDs. Real files have one or two bundles, so
        // stop once more table entries were read than a whole resource fork can hold.
        var remainingBytes = maxBundleBytes
        for bndl in bndlResources {
            let data = bndl.data
            remainingBytes -= max(data.count, 64)
            guard remainingBytes >= 0 else { break }
            // BNDL header: signature (4) + ownerID (2) + typeCountMinusOne (2) = 8 bytes
            guard data.count >= 8 else { continue }
            let rawTypeCount = data.readUInt16(at: 6)
            if rawTypeCount == 0xFFFF { continue }
            let typeCount = Int(rawTypeCount) + 1

            var offset = 8
            var iconMap: [(localID: Int16, resourceID: Int16)] = []
            var frefMap: [(localID: Int16, resourceID: Int16)] = []

            for _ in 0..<typeCount {
                guard offset + 6 <= data.count,
                      let typeBytes = data.safeSubdata(offset: offset, length: 4),
                      let entryType = FourCharCode(parsing: typeBytes) else {
                    break
                }
                let rawMapCount = data.readUInt16(at: offset + 4)
                offset += 6
                let mapCount = (rawMapCount == 0xFFFF) ? 0 : (Int(rawMapCount) + 1)
                guard offset + mapCount * 4 <= data.count else { break }

                for _ in 0..<mapCount {
                    let localID = Int16(bitPattern: data.readUInt16(at: offset))
                    let resID = Int16(bitPattern: data.readUInt16(at: offset + 2))
                    offset += 4
                    if entryType == icnHashType {
                        iconMap.append((localID, resID))
                    } else if entryType == frefType {
                        frefMap.append((localID, resID))
                    }
                }
            }

            guard !iconMap.isEmpty else { continue }
            let iconByLocalID = Dictionary(iconMap, uniquingKeysWith: { first, _ in first })

            // Resolve FREF entries referenced by this BNDL (or all FREFs if none explicitly listed)
            let candidateFREFs: [ResourceFork.Resource]
            if !frefMap.isEmpty {
                candidateFREFs = frefMap.compactMap { frefByID[$0.resourceID] }
            } else {
                candidateFREFs = Array(frefByID.values).sorted { $0.id < $1.id }
            }

            for fref in candidateFREFs {
                // FREF layout: fileType (4) + localIconID (2) + optional Pascal filename
                guard fref.data.count >= 6,
                      let ftBytes = fref.data.safeSubdata(offset: 0, length: 4),
                      let frefFileType = FourCharCode(parsing: ftBytes) else {
                    continue
                }
                let localIconID = Int16(bitPattern: fref.data.readUInt16(at: 4))
                guard let resolvedIconID = iconByLocalID[localIconID] else { continue }

                if let desiredType, frefFileType == desiredType {
                    primaryIDs.append(resolvedIconID)
                } else if frefFileType == applType {
                    applIDs.append(resolvedIconID)
                } else {
                    secondaryIDs.append(resolvedIconID)
                }
            }

            // Append all remaining BNDL-mapped icon IDs ordered by local ID
            for (_, resID) in iconMap.sorted(by: { $0.localID < $1.localID }) {
                secondaryIDs.append(resID)
            }
        }

        var ordered = primaryIDs
        for id in applIDs.ids + secondaryIDs.ids { ordered.append(id) }
        return ordered.ids
    }

    /// How many bytes of `BNDL` resources ``bundleIconResourceIDs(from:fileType:)`` reads, counting data that several
    /// resources share every time.
    private static let maxBundleBytes = 1 << 20

    /// Resource IDs without repeats, in the order they were added.
    private struct OrderedIDs {
        private(set) var ids: [Int16] = []
        private var seen: Set<Int16> = []

        mutating func append(_ id: Int16) {
            if seen.insert(id).inserted { ids.append(id) }
        }
    }

    /// Computes ordered candidate icon family resource IDs for a resource fork:
    /// 1. Finder custom icon (`-16455`)
    /// 2. `BNDL`/`FREF`-mapped icon family IDs (matching `fileType`, then `'APPL'`, then others)
    /// 3. Standard application icon ID (`128`)
    /// 4. Any remaining icon family IDs present in the resource fork (non-negative ascending, then negative).
    private static func candidateIconResourceIDs(
        from resources: [ResourceFork.Resource],
        fileType: String?
    ) -> [Int16] {
        let iconTypeSet = Set(allIconTypeCodes.map { FourCharCode($0) })
        let presentIconIDs = Set(resources.filter { iconTypeSet.contains($0.type) }.map(\.id))
        guard !presentIconIDs.isEmpty else { return [] }

        var ordered: [Int16] = []
        var seen: Set<Int16> = []
        func appendIfPresent(_ id: Int16) {
            if presentIconIDs.contains(id), seen.insert(id).inserted {
                ordered.append(id)
            }
        }

        // 1. Finder Get Info custom icon (-16455) always takes precedence
        appendIfPresent(customIconResourceID)

        // 2. BNDL / FREF application or document icon family IDs
        for id in bundleIconResourceIDs(from: resources, fileType: fileType) {
            appendIfPresent(id)
        }

        // 3. Conventional application icon family ID (128)
        appendIfPresent(defaultApplicationIconResourceID)

        // 4. Fallback: all remaining icon IDs (positive/zero IDs ascending first, then negative IDs)
        let remaining = presentIconIDs.filter { !seen.contains($0) }.sorted { lhs, rhs in
            let lhsNonNeg = lhs >= 0
            let rhsNonNeg = rhs >= 0
            if lhsNonNeg != rhsNonNeg { return lhsNonNeg }
            return lhs < rhs
        }
        ordered.append(contentsOf: remaining)
        return ordered
    }

    /// Extract the best available icon from already-parsed resources with full `BNDL`/`FREF`
    /// resolution, custom-icon precedence (`-16455`), companion mask application, and fallback
    /// across all present icon family IDs and sizes (`icl8`/`icl4`/`ICN#`/`ics8`/`ics4`/`ics#`).
    ///
    /// - Parameters:
    ///   - resources: Parsed resources from ``ResourceFork/parse(_:)``.
    ///   - preferSmall: When `true`, prefers 16×16 (`ics8`/`ics4`/`ics#`) before 32×32 (`icl8`/`icl4`/`ICN#`);
    ///     when `false`, prefers 32×32 before falling back to 16×16.
    ///   - fileType: Optional 4-character file type used to select the matching `FREF` entry in `BNDL`.
    /// - Returns: The decoded ``ExtractedMacIcon`` (icon + matched resource type & ID), or `nil`.
    public static func extractIconWithMetadata(
        from resources: [ResourceFork.Resource],
        preferSmall: Bool = true,
        fileType: String? = nil
    ) -> ExtractedMacIcon? {
        let candidateIDs = candidateIconResourceIDs(from: resources, fileType: fileType)
        guard !candidateIDs.isEmpty else { return nil }

        let preferredTypes: [String] = preferSmall
            ? [smallIcon8Bit, smallIcon4Bit, smallIcon1Bit, largeIcon8Bit, largeIcon4Bit, largeIcon1Bit]
            : [largeIcon8Bit, largeIcon4Bit, largeIcon1Bit, smallIcon8Bit, smallIcon4Bit, smallIcon1Bit]

        // Index icon resources by (type, id) once for O(1) lookup of icon + companion mask
        var byTypeAndID: [FourCharCode: [Int16: Data]] = [:]
        let iconTypeSet = Set(allIconTypeCodes.map { FourCharCode($0) })
        for res in resources where iconTypeSet.contains(res.type) {
            if byTypeAndID[res.type]?[res.id] == nil {
                byTypeAndID[res.type, default: [:]][res.id] = res.data
            }
        }

        let smallMaskType = FourCharCode(smallIcon1Bit)
        let largeMaskType = FourCharCode(largeIcon1Bit)

        for candidateID in candidateIDs {
            for typeStr in preferredTypes {
                let code = FourCharCode(typeStr)
                guard let iconData = byTypeAndID[code]?[candidateID] else { continue }
                let maskData: Data?
                switch typeStr {
                case smallIcon4Bit, smallIcon8Bit:
                    maskData = byTypeAndID[smallMaskType]?[candidateID]
                case largeIcon4Bit, largeIcon8Bit:
                    maskData = byTypeAndID[largeMaskType]?[candidateID]
                default:
                    maskData = nil
                }
                if let icon = parseIcon(data: iconData, type: typeStr, maskData: maskData) {
                    return ExtractedMacIcon(icon: icon, resourceType: typeStr, resourceID: candidateID)
                }
            }
        }

        return nil
    }

    /// Extract the best available icon from a resource fork with metadata (resource type & ID).
    ///
    /// Resolves custom icons (`-16455`), `BNDL`/`FREF` application/document icons, ID `128`,
    /// and any remaining icon family IDs; automatically decompresses compressed icon resources
    /// (`dcmp 0–3`) and applies companion `ics#`/`ICN#` transparency masks.
    public static func extractIconWithMetadata(
        from resourceFork: Data,
        preferSmall: Bool = true,
        fileType: String? = nil
    ) -> ExtractedMacIcon? {
        guard let resources = ResourceFork.parse(resourceFork) else { return nil }
        return extractIconWithMetadata(from: resources, preferSmall: preferSmall, fileType: fileType)
    }

    /// Extract the best available icon from a resource fork (parses resource fork once and applies companion masks).
    /// Prefers custom icon (`-16455`), then `BNDL`/`FREF` icon IDs, then ID `128`, then any present icon ID;
    /// prefers small icons (16×16) and higher color depth by default.
    public static func extractIcon(from resourceFork: Data) -> MacIcon? {
        extractIconWithMetadata(from: resourceFork, preferSmall: true, fileType: nil)?.icon
    }

    /// Extract a specific icon type from a resource fork (applies companion `ics#`/`ICN#` mask if present).
    /// Checks custom icon ID (`-16455`), `BNDL`/`FREF` icon IDs, ID `128`, and any remaining ID for `type`.
    public static func extractIcon(from resourceFork: Data, type: String, fileType: String? = nil) -> MacIcon? {
        guard let resources = ResourceFork.parse(resourceFork) else { return nil }
        let targetCode = FourCharCode(type)
        let candidateIDs = candidateIconResourceIDs(from: resources, fileType: fileType)

        let maskCode: FourCharCode?
        switch type {
        case smallIcon4Bit, smallIcon8Bit: maskCode = FourCharCode(smallIcon1Bit)
        case largeIcon4Bit, largeIcon8Bit: maskCode = FourCharCode(largeIcon1Bit)
        default: maskCode = nil
        }

        for candidateID in candidateIDs {
            guard let iconData = resources.first(where: { $0.type == targetCode && $0.id == candidateID })?.data else {
                continue
            }
            let maskData = maskCode.flatMap { mc in
                resources.first(where: { $0.type == mc && $0.id == candidateID })?.data
            }
            if let icon = parseIcon(data: iconData, type: type, maskData: maskData) {
                return icon
            }
        }
        return nil
    }

    /// Parse raw icon data of a given type (transparently decompressing `0xA89F6572` `dcmp 0–3` payloads).
    public static func parseIcon(data: Data, type: String) -> MacIcon? {
        parseIcon(data: data, type: type, maskData: nil)
    }

    /// Parse raw icon data with an optional mask from the companion B&W icon.
    ///
    /// Color icons (`ics4`, `ics8`, `icl4`, `icl8`) do not store their own transparency mask;
    /// the 1-bit mask comes from the second half of the companion `ics#` (16×16) or `ICN#` (32×32).
    /// If either `data` or `maskData` begins with the Classic Mac compressed resource magic
    /// `0xA89F6572` (System 7.6.1 `PTCH 0` `0x00DA`), it is decompressed via ``ResourceDecompression``
    /// prior to pixel decoding.
    ///
    /// - Parameters:
    ///   - data: The icon resource payload (raw or `dcmp`-compressed).
    ///   - type: The 4-character icon resource type (e.g., `"ics8"`, `"icl4"`, `"ICN#"`).
    ///   - maskData: Optional mask resource payload from `ics#` (16×16) or `ICN#` (32×32).
    /// - Returns: Parsed icon with transparency applied, or `nil` if parsing fails.
    public static func parseIcon(data: Data, type: String, maskData: Data?) -> MacIcon? {
        let effectiveData: Data
        if ResourceDecompression.isCompressed(data) {
            guard let decompressed = ResourceDecompression.decompress(data) else {
                return nil
            }
            effectiveData = decompressed
        } else {
            effectiveData = data
        }

        let effectiveMask: Data?
        if let m = maskData {
            if ResourceDecompression.isCompressed(m) {
                effectiveMask = ResourceDecompression.decompress(m)
            } else {
                effectiveMask = m
            }
        } else {
            effectiveMask = nil
        }

        switch type {
        case smallIcon1Bit:
            return parseIcsHash(effectiveData)
        case smallIcon4Bit:
            return parseIcs4(effectiveData, mask: effectiveMask)
        case smallIcon8Bit:
            return parseIcs8(effectiveData, mask: effectiveMask)
        case largeIcon1Bit:
            return parseIcnHash(effectiveData)
        case largeIcon4Bit:
            return parseIcl4(effectiveData, mask: effectiveMask)
        case largeIcon8Bit:
            return parseIcl8(effectiveData, mask: effectiveMask)
        default:
            return nil
        }
    }

    // MARK: - 1-Bit Icon Parsers

    /// Parse ics# (16x16, 1-bit with mask)
    private static func parseIcsHash(_ data: Data) -> MacIcon? {
        // 64 bytes: 32 bytes icon + 32 bytes mask
        guard data.count >= 64 else { return nil }
        let base = data.startIndex

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * 2) + (x / 8)
                let bitIndex = 7 - (x % 8)

                let iconByte = data[base + byteIndex]
                let maskByte = data[base + 32 + byteIndex]

                let iconBit = (iconByte >> bitIndex) & 1
                let maskBit = (maskByte >> bitIndex) & 1

                let pixelIndex = (y * width + x) * 4

                if maskBit == 1 {
                    // Opaque pixel
                    let color: UInt8 = iconBit == 1 ? 0 : 255  // Black or white
                    rgba[pixelIndex] = color
                    rgba[pixelIndex + 1] = color
                    rgba[pixelIndex + 2] = color
                    rgba[pixelIndex + 3] = 255
                } else {
                    // Transparent pixel
                    rgba[pixelIndex] = 0
                    rgba[pixelIndex + 1] = 0
                    rgba[pixelIndex + 2] = 0
                    rgba[pixelIndex + 3] = 0
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    /// Parse ICN# (32x32, 1-bit with mask)
    private static func parseIcnHash(_ data: Data) -> MacIcon? {
        // 256 bytes: 128 bytes icon + 128 bytes mask
        guard data.count >= 256 else { return nil }
        let base = data.startIndex

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * 4) + (x / 8)
                let bitIndex = 7 - (x % 8)

                let iconByte = data[base + byteIndex]
                let maskByte = data[base + 128 + byteIndex]

                let iconBit = (iconByte >> bitIndex) & 1
                let maskBit = (maskByte >> bitIndex) & 1

                let pixelIndex = (y * width + x) * 4

                if maskBit == 1 {
                    let color: UInt8 = iconBit == 1 ? 0 : 255
                    rgba[pixelIndex] = color
                    rgba[pixelIndex + 1] = color
                    rgba[pixelIndex + 2] = color
                    rgba[pixelIndex + 3] = 255
                } else {
                    rgba[pixelIndex] = 0
                    rgba[pixelIndex + 1] = 0
                    rgba[pixelIndex + 2] = 0
                    rgba[pixelIndex + 3] = 0
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    // MARK: - 4-Bit Icon Parsers

    /// Parse ics4 (16x16, 4-bit color)
    /// - Parameters:
    ///   - data: The ics4 icon data (128 bytes)
    ///   - mask: Optional mask from ics# (64 bytes, mask is in second half at offset 32)
    private static func parseIcs4(_ data: Data, mask: Data?) -> MacIcon? {
        // 128 bytes = 16 * 16 * 4bits / 8
        guard data.count >= 128 else { return nil }
        let base = data.startIndex

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 32 in ics# (second half of 64-byte resource)
        let validMask = (mask != nil && mask!.count >= 64) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * width + x) / 2
                let isHighNibble = (x % 2) == 0

                let byte = data[base + byteIndex]
                let colorIndex = isHighNibble ? (byte >> 4) : (byte & 0x0F)

                let color = palette4Bit[Int(colorIndex)]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available
                if let m = validMask {
                    let maskByteIndex = 32 + (y * 2) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
                    rgba[pixelIndex + 3] = 255
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    /// Parse icl4 (32x32, 4-bit color)
    /// - Parameters:
    ///   - data: The icl4 icon data (512 bytes)
    ///   - mask: Optional mask from ICN# (256 bytes, mask is in second half at offset 128)
    private static func parseIcl4(_ data: Data, mask: Data?) -> MacIcon? {
        // 512 bytes = 32 * 32 * 4bits / 8
        guard data.count >= 512 else { return nil }
        let base = data.startIndex

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 128 in ICN# (second half of 256-byte resource)
        let validMask = (mask != nil && mask!.count >= 256) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * width + x) / 2
                let isHighNibble = (x % 2) == 0

                let byte = data[base + byteIndex]
                let colorIndex = isHighNibble ? (byte >> 4) : (byte & 0x0F)

                let color = palette4Bit[Int(colorIndex)]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available
                if let m = validMask {
                    let maskByteIndex = 128 + (y * 4) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
                    rgba[pixelIndex + 3] = 255
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    // MARK: - 8-Bit Icon Parsers

    /// Parse ics8 (16x16, 8-bit color)
    /// - Parameters:
    ///   - data: The ics8 icon data (256 bytes)
    ///   - mask: Optional mask from ics# (64 bytes, mask is in second half at offset 32)
    private static func parseIcs8(_ data: Data, mask: Data?) -> MacIcon? {
        // 256 bytes = 16 * 16
        guard data.count >= 256 else { return nil }
        let base = data.startIndex

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 32 in ics# (second half of 64-byte resource)
        let validMask = (mask != nil && mask!.count >= 64) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let colorIndex = Int(data[base + y * width + x])
                let color = palette8Bit[colorIndex]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available, otherwise use palette alpha (all entries opaque in clut 8)
                if let m = validMask {
                    let maskByteIndex = 32 + (y * 2) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
                    rgba[pixelIndex + 3] = color.a
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    /// Parse icl8 (32x32, 8-bit color)
    /// - Parameters:
    ///   - data: The icl8 icon data (1024 bytes)
    ///   - mask: Optional mask from ICN# (256 bytes, mask is in second half at offset 128)
    private static func parseIcl8(_ data: Data, mask: Data?) -> MacIcon? {
        // 1024 bytes = 32 * 32
        guard data.count >= 1024 else { return nil }
        let base = data.startIndex

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 128 in ICN# (second half of 256-byte resource)
        let validMask = (mask != nil && mask!.count >= 256) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let colorIndex = Int(data[base + y * width + x])
                let color = palette8Bit[colorIndex]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available, otherwise use palette alpha (all entries opaque in clut 8)
                if let m = validMask {
                    let maskByteIndex = 128 + (y * 4) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
                    rgba[pixelIndex + 3] = color.a
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    // MARK: - Color Palettes

    private struct RGBA {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8

        init(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }
    }

    /// Standard Mac OS 4-bit (16-color) system palette (`clut 4`).
    ///
    /// Verified entry-for-entry against authentic Macintosh Quadra ROM `clut 4` (`quadra.rom`,
    /// SHA-256 `05ad753f...`, data at `0x737D0`), taking the top 8 bits (`>> 8`) of each 16-bit
    /// Color QuickDraw `RGBColor` component.
    private static let palette4Bit: [RGBA] = [
        RGBA(255, 255, 255),  //  0: White        (0xFFFF, 0xFFFF, 0xFFFF)
        RGBA(252, 243,   5),  //  1: Yellow       (0xFC00, 0xF37D, 0x052F)
        RGBA(255, 100,   2),  //  2: Orange       (0xFFFF, 0x648A, 0x028C)
        RGBA(221,   8,   6),  //  3: Red          (0xDD6B, 0x08C2, 0x06A2)
        RGBA(242,   8, 132),  //  4: Magenta      (0xF2D7, 0x0856, 0x84EC)
        RGBA( 70,   0, 165),  //  5: Purple       (0x46E3, 0x0000, 0xA53E)
        RGBA(  0,   0, 212),  //  6: Blue         (0x0000, 0x0000, 0xD400)
        RGBA(  2, 171, 234),  //  7: Cyan         (0x0241, 0xAB54, 0xEAFF)
        RGBA( 31, 183,  20),  //  8: Bright Green (0x1F21, 0xB793, 0x1431)
        RGBA(  0, 100,  17),  //  9: Dark Green   (0x0000, 0x64AF, 0x11B0)
        RGBA( 86,  44,   5),  // 10: Brown        (0x5600, 0x2C9D, 0x0524)
        RGBA(144, 113,  58),  // 11: Tan          (0x90D7, 0x7160, 0x3A34)
        RGBA(192, 192, 192),  // 12: Light Gray   (0xC000, 0xC000, 0xC000)
        RGBA(128, 128, 128),  // 13: Medium Gray  (0x8000, 0x8000, 0x8000)
        RGBA( 64,  64,  64),  // 14: Dark Gray    (0x4000, 0x4000, 0x4000)
        RGBA(  0,   0,   0),  // 15: Black        (0x0000, 0x0000, 0x0000)
    ]

    /// Standard Mac OS 8-bit (256 color) palette
    /// This is the System 7/8/9 standard clut (ID 8)
    /// Based on the formula from belkadan.com/blog/2018/01/Color-Palette-8/
    /// Index 0 = white, color cube indices 0-214, then primary shades 215-254, black at 255
    private static let palette8Bit: [RGBA] = {
        var palette = [RGBA](repeating: RGBA(0, 0, 0), count: 256)

        // Indices 0-214: 6x6x6 color cube (215 colors)
        // Formula: r = (5 - (i/36))/5, g = (5 - (i/6%6))/5, b = (5 - (i%6))/5
        // This gives index 0 = white (1,1,1), index 214 = near-black
        for i in 0..<215 {
            let r = UInt8((5 - (i / 36)) * 51)
            let g = UInt8((5 - ((i / 6) % 6)) * 51)
            let b = UInt8((5 - (i % 6)) * 51)
            palette[i] = RGBA(r, g, b)
        }

        // Indices 215-254: Primary color shades (red, green, blue, gray)
        // 10 shades each using values 1-15 excluding multiples of 3 (reversed)
        // Values: 238, 221, 187, 170, 136, 119, 85, 68, 34, 17
        let shadeValues: [UInt8] = [238, 221, 187, 170, 136, 119, 85, 68, 34, 17]

        // 215-224: Red shades
        for i in 0..<10 {
            palette[215 + i] = RGBA(shadeValues[i], 0, 0)
        }
        // 225-234: Green shades
        for i in 0..<10 {
            palette[225 + i] = RGBA(0, shadeValues[i], 0)
        }
        // 235-244: Blue shades
        for i in 0..<10 {
            palette[235 + i] = RGBA(0, 0, shadeValues[i])
        }
        // 245-254: Gray shades
        for i in 0..<10 {
            let gray = shadeValues[i]
            palette[245 + i] = RGBA(gray, gray, gray)
        }
        // 255: Black
        palette[255] = RGBA(0, 0, 0)

        return palette
    }()
}
