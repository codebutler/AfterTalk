// KittyGraphics.swift
// AfterTalkCLI
//
// Kitty terminal graphics protocol support for inline image display

import Dispatch
public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Kitty Terminal Graphics Protocol support
/// https://sw.kovidgoyal.net/kitty/graphics-protocol/
public enum KittyGraphics {

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var _supportedCache: Bool?

    /// Async wrapper over ``isSupported()`` that runs the fallback 100 ms `poll(2)` / `read(STDIN_FILENO)`
    /// terminal capability probe off Swift's cooperative thread pool.
    public static func isSupportedAsync() async -> Bool {
        if let cached = cacheLock.withLock({ _supportedCache }) {
            return cached
        }

        if isatty(STDOUT_FILENO) == 0 {
            cacheLock.withLock { _supportedCache = false }
            return false
        }
        if isSupportedByEnvironment() {
            cacheLock.withLock { _supportedCache = true }
            return true
        }
        let result: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: queryTerminalSupport())
            }
        }
        cacheLock.withLock { _supportedCache = result }
        return result
    }

    /// Check if the current terminal supports Kitty graphics protocol
    ///
    /// Detection methods (in order):
    /// 1. Environment variables for known compatible terminals
    /// 2. Query the terminal using the graphics protocol (most reliable)
    public static func isSupported() -> Bool {
        cacheLock.lock()
        if let cached = _supportedCache {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let result: Bool
        if isatty(STDOUT_FILENO) == 0 {
            result = false
        } else if isSupportedByEnvironment() {
            result = true
        } else {
            result = queryTerminalSupport()
        }

        cacheLock.lock()
        _supportedCache = result
        cacheLock.unlock()
        return result
    }

    /// Check environment variables for known compatible terminals
    private static func isSupportedByEnvironment() -> Bool {
        let env = ProcessInfo.processInfo.environment

        // Kitty
        if env["KITTY_WINDOW_ID"] != nil {
            return true
        }

        // Ghostty
        if env["GHOSTTY_RESOURCES_DIR"] != nil {
            return true
        }

        // Check TERM_PROGRAM for compatible terminals
        if let termProgram = env["TERM_PROGRAM"]?.lowercased() {
            let compatible = ["kitty", "wezterm", "ghostty"]
            if compatible.contains(where: { termProgram.contains($0) }) {
                return true
            }
        }

        // Check TERM for terminal type hints
        if let term = env["TERM"]?.lowercased() {
            let compatible = ["kitty", "ghostty"]
            if compatible.contains(where: { term.contains($0) }) {
                return true
            }
        }

        return false
    }

    /// Query the terminal for graphics support using the Kitty protocol
    ///
    /// Sends a small query image and checks for a valid response.
    /// This is the most reliable detection method but requires terminal I/O.
    private static func queryTerminalSupport() -> Bool {
        // Only query if we're connected to a TTY
        guard isatty(STDOUT_FILENO) != 0, isatty(STDIN_FILENO) != 0 else {
            return false
        }

        // Save terminal settings
        var oldTermios = termios()
        tcgetattr(STDIN_FILENO, &oldTermios)

        // Set non-canonical no-echo mode for reading response
        var newTermios = oldTermios
        #if os(Linux)
        newTermios.c_lflag &= ~UInt32(ICANON | ECHO)
        #else
        newTermios.c_lflag &= ~UInt(ICANON | ECHO)
        #endif
        tcsetattr(STDIN_FILENO, TCSANOW, &newTermios)

        defer {
            // Restore terminal settings
            var settings = oldTermios
            tcsetattr(STDIN_FILENO, TCSANOW, &settings)
        }

        // Send a graphics query: transmit a 1x1 pixel and query
        let query = "\u{1b}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1b}\\"
        _ = query.withCString { ptr in
            write(STDOUT_FILENO, ptr, strlen(ptr))
        }

        // Use poll(2) with a 100ms timeout (cross-platform; avoids platform-specific VMIN/VTIME indices!)
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let pollResult = poll(&pfd, 1, 100)
        guard pollResult > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
            return false
        }

        var response = [UInt8](repeating: 0, count: 64)
        let bytesRead = read(STDIN_FILENO, &response, response.count)

        guard bytesRead > 0 else {
            return false
        }

        // Check if response contains our ID and indicates success
        // A valid response contains "i=31" and typically "OK" or no error
        let responseStr = String(bytes: response.prefix(bytesRead), encoding: .utf8) ?? ""

        // Response should contain our image ID and be a valid graphics response
        return responseStr.contains("_G") && responseStr.contains("i=31")
    }

    /// Encode PNG data for inline display using Kitty graphics protocol
    /// Returns escape sequence that displays the image inline at cursor position
    ///
    /// - Parameters:
    ///   - png: PNG image data
    ///   - width: Display width in cells (nil = auto)
    ///   - height: Display height in cells (nil = auto)
    /// - Returns: Escape sequence string to print, or nil if encoding fails
    public static func encodeInline(png: Data, width: Int? = nil, height: Int? = nil) -> String? {
        guard !png.isEmpty else { return nil }

        let base64 = png.base64EncodedString()

        // Build control data
        // a=T means "transmit and display"
        // f=100 means PNG format
        var control = "a=T,f=100"

        // Add size constraints if specified
        if let w = width {
            control += ",c=\(w)"  // columns
        }
        if let h = height {
            control += ",r=\(h)"  // rows
        }

        // Kitty protocol uses APC (Application Program Command) escape sequence
        // ESC _ G <control>;<base64 data> ESC \
        // We use chunked transmission for large images

        let chunkSize = 4096  // Base64 characters per chunk
        var result = ""

        if base64.count <= chunkSize {
            // Single chunk - simple case
            result = "\u{1b}_G\(control);\(base64)\u{1b}\\"
        } else {
            // Multi-chunk transmission
            // First chunk: m=1 means "more chunks follow"
            var offset = base64.startIndex
            var isFirst = true

            while offset < base64.endIndex {
                let end = base64.index(offset, offsetBy: chunkSize, limitedBy: base64.endIndex) ?? base64.endIndex
                let chunk = String(base64[offset..<end])

                let isLast = end >= base64.endIndex

                if isFirst {
                    // First chunk with control data
                    let moreFlag = isLast ? "" : ",m=1"
                    result += "\u{1b}_G\(control)\(moreFlag);\(chunk)\u{1b}\\"
                    isFirst = false
                } else if isLast {
                    // Last chunk: m=0 (default, no more data)
                    result += "\u{1b}_Gm=0;\(chunk)\u{1b}\\"
                } else {
                    // Middle chunk: m=1 (more data follows)
                    result += "\u{1b}_Gm=1;\(chunk)\u{1b}\\"
                }

                offset = end
            }
        }

        return result
    }

    /// Encode PNG for icon display (2 columns wide, 1 row tall)
    public static func encodeIconInline(png: Data) -> String? {
        return encodeInline(png: png, width: 2, height: 1)
    }

    /// Encode PNG for large icon display (4 columns wide, 2 rows tall)
    /// Terminal cells are ~2x taller than wide, so 4x2 cells ≈ square aspect ratio
    public static func encodeLargeIconInline(png: Data) -> String? {
        return encodeInline(png: png, width: 4, height: 2)
    }

    // MARK: - Raw RGBA Encoding (bypasses PNG conversion)

    /// Encode raw RGBA data for inline display using Kitty graphics protocol
    /// This is much faster than PNG encoding as it avoids CoreGraphics overhead
    ///
    /// - Parameters:
    ///   - rgba: Raw RGBA pixel data (width * height * 4 bytes)
    ///   - imageWidth: Width of the image in pixels
    ///   - imageHeight: Height of the image in pixels
    ///   - displayWidth: Display width in cells (nil = auto)
    ///   - displayHeight: Display height in cells (nil = auto)
    /// - Returns: Escape sequence string to print, or nil if encoding fails
    public static func encodeRGBAInline(
        rgba: Data,
        imageWidth: Int,
        imageHeight: Int,
        displayWidth: Int? = nil,
        displayHeight: Int? = nil
    ) -> String? {
        guard !rgba.isEmpty else { return nil }
        guard rgba.count == imageWidth * imageHeight * 4 else { return nil }

        let base64 = rgba.base64EncodedString()

        // Build control data
        // a=T means "transmit and display"
        // f=32 means RGBA format (32 bits per pixel)
        // s=width, v=height are pixel dimensions
        var control = "a=T,f=32,s=\(imageWidth),v=\(imageHeight)"

        // Add display size constraints if specified
        if let w = displayWidth {
            control += ",c=\(w)"  // columns
        }
        if let h = displayHeight {
            control += ",r=\(h)"  // rows
        }

        let chunkSize = 4096
        var result = ""

        if base64.count <= chunkSize {
            result = "\u{1b}_G\(control);\(base64)\u{1b}\\"
        } else {
            var offset = base64.startIndex
            var isFirst = true

            while offset < base64.endIndex {
                let end = base64.index(offset, offsetBy: chunkSize, limitedBy: base64.endIndex) ?? base64.endIndex
                let chunk = String(base64[offset..<end])
                let isLast = end >= base64.endIndex

                if isFirst {
                    let moreFlag = isLast ? "" : ",m=1"
                    result += "\u{1b}_G\(control)\(moreFlag);\(chunk)\u{1b}\\"
                    isFirst = false
                } else if isLast {
                    result += "\u{1b}_Gm=0;\(chunk)\u{1b}\\"
                } else {
                    result += "\u{1b}_Gm=1;\(chunk)\u{1b}\\"
                }

                offset = end
            }
        }

        return result
    }

    /// Encode raw RGBA for icon display (2 columns wide, 1 row tall)
    public static func encodeRGBAIconInline(rgba: Data, width: Int, height: Int) -> String? {
        return encodeRGBAInline(rgba: rgba, imageWidth: width, imageHeight: height, displayWidth: 2, displayHeight: 1)
    }

    /// Encode raw RGBA for large icon display (4 columns wide, 2 rows tall)
    /// Terminal cells are ~2x taller than wide, so 4x2 cells ≈ square aspect ratio
    public static func encodeRGBALargeIconInline(rgba: Data, width: Int, height: Int) -> String? {
        return encodeRGBAInline(rgba: rgba, imageWidth: width, imageHeight: height, displayWidth: 4, displayHeight: 2)
    }
}
