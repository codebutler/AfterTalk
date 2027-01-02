// ChatPicture.swift
// AfterTalkChat
//
// A picture in a conversation: made smaller when it comes in, and drawn again for each kind of Mac, so that an old
// one never has to open a file that somebody else made.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif
import ClassicMacFormats
import Utilities

/// A picture that somebody sent. It holds only the dots: what else was in the file, such as where a photo was taken, is
/// gone.
public struct ChatPicture: Sendable, Equatable {
    /// What a room keeps of a picture.
    public static let maxWidth = 640, maxHeight = 480
    /// Files with more are not opened.
    public static let maxFileSize = 32 << 20
    /// How many dots a PNG file can have: 4,096 by 4,096, or as many in another shape.
    private static let maxPixels = 1 << 24

    /// Width and height in dots.
    public struct Size: Sendable, Hashable {
        public let width: Int
        public let height: Int

        public init(width: Int, height: Int) { (self.width, self.height) = (width, height) }

        /// The largest size of the same shape within a limit. Never larger than this one.
        func fitted(width maxWidth: Int, height maxHeight: Int) -> Size {
            if width <= maxWidth, height <= maxHeight { return self }
            let isWide = width * maxHeight > height * maxWidth
            return isWide
                ? Size(width: maxWidth, height: max(1, height * maxWidth / width))
                : Size(width: max(1, width * maxHeight / height), height: maxHeight)
        }
    }

    public let size: Size
    /// Red, green and blue of each dot, row by row.
    public let rgb: [UInt8]

    /// - Parameter rgba: Dots with transparency, which becomes white paper.
    /// - Returns: `nil` if the numbers don't fit together.
    public init?(rgba: [UInt8], width: Int, height: Int) {
        guard width > 0, height > 0, width <= 1 << 15, height <= 1 << 15, rgba.count >= width * height * 4 else { return nil }
        let size = Size(width: width, height: height).fitted(width: Self.maxWidth, height: Self.maxHeight)
        self.size = size
        rgb = Self.scaled(rgba, channels: 4, from: Size(width: width, height: height), to: size)
    }

    /// Opens a picture file of someone at this computer: PNG and PICT, and on macOS whatever the system can read.
    public init?(file: Data) {
        guard file.count <= Self.maxFileSize else { return nil }
        if MacPNGDecoder.looksLikePNG(file) {
            // The screenshot of a wide display is taken too, but not more dots than in other files.
            guard let png = try? MacPNGDecoder.decode(file, maxDimension: 1 << 15, maxPixels: Self.maxPixels) else { return nil }
            self.init(rgba: png.rgba, width: png.width, height: png.height)
        } else if MacPICTDecoder.looksLikePICT(file) {
            guard let picture = MacPICTDecoder.decode(file) else { return nil }
            if let inner = picture.embeddedImageData {
                // Only the file inside has the dots.
                guard !MacPICTDecoder.looksLikePICT(inner) else { return nil }
                self.init(file: inner)
            } else {
                self.init(rgba: picture.rgba, width: picture.width, height: picture.height)
            }
        } else {
            #if canImport(ImageIO) && canImport(CoreGraphics)
            self.init(systemFile: file)
            #else
            return nil
            #endif
        }
    }

    #if !os(WASI)
    /// Opens the picture file at `path` of this computer.
    public init(path: String) throws(ChatServerError) {
        // Asked first, so that a huge file is not read.
        guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int, size <= Self.maxFileSize,
              let data = FileManager.default.contents(atPath: path), let picture = Self(file: data) else { throw .invalidPicture }
        self = picture
    }
    #endif

    #if canImport(ImageIO) && canImport(CoreGraphics)
    private init?(systemFile file: Data) {
        // As large as it is kept, so that a file of a few bytes can't ask for gigabytes.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2 * max(Self.maxWidth, Self.maxHeight),
        ]
        guard let source = CGImageSourceCreateWithData(file as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)
        let isDrawn = unsafe rgba.withUnsafeMutableBytes { bytes in
            guard let context = unsafe CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        self.init(rgba: rgba, width: width, height: height)
    }
    #endif

    public var rgba: [UInt8] {
        var all: [UInt8] = []
        all.reserveCapacity(rgb.count / 3 * 4)
        for i in stride(from: 0, to: rgb.count, by: 3) { all += [rgb[i], rgb[i + 1], rgb[i + 2], 0xFF] }
        return all
    }

    /// What programs show that can't show the picture. Only characters that a classic Mac has.
    public static func text(for size: Size) -> String { "[Picture, \(size.width) x \(size.height)]" }

    /// Each dot is the average of those that it stands for.
    private static func scaled(_ dots: [UInt8], channels: Int, from: Size, to: Size) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(to.width * to.height * 3)
        for y in 0..<to.height {
            let rows = y * from.height / to.height..<max(y * from.height / to.height + 1, (y + 1) * from.height / to.height)
            for x in 0..<to.width {
                let columns = x * from.width / to.width..<max(x * from.width / to.width + 1, (x + 1) * from.width / to.width)
                var red = 0, green = 0, blue = 0
                for row in rows {
                    for column in columns {
                        let i = (row * from.width + column) * channels
                        let alpha = channels == 4 ? Int(dots[i + 3]) : 0xFF
                        let paper = (0xFF - alpha) * 0xFF
                        red += Int(dots[i]) * alpha + paper
                        green += Int(dots[i + 1]) * alpha + paper
                        blue += Int(dots[i + 2]) * alpha + paper
                    }
                }
                let count = rows.count * columns.count * 0xFF
                result += [UInt8(red / count), UInt8(green / count), UInt8(blue / count)]
            }
        }
        return result
    }

    // MARK: - For classic Macs

    /// How many bits a dot has on a Mac's screen.
    enum Depth: UInt8 { case blackAndWhite = 1, colors = 8 }

    /// The dots as QuickDraw takes them: each row a whole number of words, and a set bit is black (Inside Macintosh,
    /// Volume I, p. I-143) or a byte is an entry of the system's color table.
    struct MacDots: Sendable, Equatable {
        /// The picture fits in a conversation of AfterTalk Chat, and in its memory.
        static let maxWidth = 200, maxHeight = 150
        /// What a Mac may send.
        static let maxSentWidth = 320, maxSentHeight = 240

        let size: Size
        let depth: Depth
        let bytes: Data

        static func rowBytes(_ width: Int, _ depth: Depth) -> Int { (width * Int(depth.rawValue) + 15) / 16 * 2 }
        var rowBytes: Int { Self.rowBytes(size.width, depth) }
    }

    /// The size on a Mac's screen.
    static func macSize(of size: Size) -> Size { size.fitted(width: MacDots.maxWidth, height: MacDots.maxHeight) }

    /// Drawn in at most this size.
    func macDots(_ depth: Depth, width: Int = MacDots.maxWidth, height: Int = MacDots.maxHeight) -> MacDots {
        let size = size.fitted(width: width, height: height), rowBytes = MacDots.rowBytes(size.width, depth)
        let small = Self.scaled(rgb, channels: 3, from: self.size, to: size)
        var bytes = [UInt8](repeating: 0, count: rowBytes * size.height)
        switch depth {
        case .colors:
            var rgba: [UInt8] = []
            for i in stride(from: 0, to: small.count, by: 3) { rgba += [small[i], small[i + 1], small[i + 2], 0xFF] }
            let indices = MacSystemPalette.indices(rgba: rgba, width: size.width, height: size.height, dither: true)
            for y in 0..<size.height {
                for x in 0..<size.width { bytes[y * rowBytes + x] = indices[y * size.width + x] }
            }
        case .blackAndWhite:
            // Floyd and Steinberg's error diffusion, in sixteenths. The brightness is that of ITU-R BT.601.
            var errors = [Int](repeating: 0, count: size.width + 2), next = errors
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let i = (y * size.width + x) * 3
                    let gray = (299 * Int(small[i]) + 587 * Int(small[i + 1]) + 114 * Int(small[i + 2])) / 1000 + errors[x + 1] / 16
                    let isBlack = gray < 128
                    if isBlack { bytes[y * rowBytes + x / 8] |= 0x80 >> UInt8(x % 8) }
                    let error = isBlack ? gray : gray - 0xFF
                    errors[x + 2] += error * 7
                    next[x] += error * 3
                    next[x + 1] += error * 5
                    next[x + 2] += error
                }
                (errors, next) = (next, [Int](repeating: 0, count: size.width + 2))
            }
        }
        return MacDots(size: size, depth: depth, bytes: Data(bytes))
    }

    /// A picture that a Mac drew.
    init?(_ dots: MacDots) {
        let size = dots.size, rowBytes = dots.rowBytes, bytes = [UInt8](dots.bytes)
        guard size.width > 0, size.height > 0, bytes.count == rowBytes * size.height else { return nil }
        var rgba: [UInt8] = []
        rgba.reserveCapacity(size.width * size.height * 4)
        for y in 0..<size.height {
            for x in 0..<size.width {
                switch dots.depth {
                case .blackAndWhite:
                    let isBlack = bytes[y * rowBytes + x / 8] & 0x80 >> UInt8(x % 8) != 0
                    let shade: UInt8 = isBlack ? 0 : 0xFF
                    rgba += [shade, shade, shade, 0xFF]
                case .colors:
                    let color = MacSystemPalette.entries[Int(bytes[y * rowBytes + x])]
                    rgba += [color.r, color.g, color.b, 0xFF]
                }
            }
        }
        self.init(rgba: rgba, width: size.width, height: size.height)
    }
}

/// The pictures of a room, each under the number of its event.
struct ChatAlbum: Sendable {
    /// The oldest ones go first when there are more. A picture takes up to a megabyte.
    static let most = 50, maxBytes = 32 << 20

    /// A picture, and what was drawn from it for Macs.
    struct Entry: Sendable {
        let picture: ChatPicture
        /// Drawn when the first Mac asks.
        var drawn: [ChatPicture.Depth: ChatPicture.MacDots] = [:]
    }

    private var entries: [UInt32: Entry] = [:]

    var pictures: [UInt32: ChatPicture] { entries.mapValues(\.picture) }

    subscript(number: UInt32) -> ChatPicture? { entries[number]?.picture }

    mutating func add(_ picture: ChatPicture, as number: UInt32) {
        entries[number] = Entry(picture: picture)
        var bytes = entries.values.reduce(0) { $0 + $1.picture.rgb.count }
        for old in entries.keys.sorted() where old != number && (entries.count > Self.most || bytes > Self.maxBytes) {
            bytes -= entries.removeValue(forKey: old)?.picture.rgb.count ?? 0
        }
    }

    mutating func remove(_ number: UInt32) { entries[number] = nil }

    mutating func dots(_ number: UInt32, _ depth: ChatPicture.Depth) -> ChatPicture.MacDots? {
        guard let entry = entries[number] else { return nil }
        if let dots = entry.drawn[depth] { return dots }
        let dots = entry.picture.macDots(depth)
        entries[number]?.drawn[depth] = dots
        return dots
    }
}
