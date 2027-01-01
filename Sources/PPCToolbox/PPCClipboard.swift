// PPCClipboard.swift
// PPCToolbox
//
// Bidirectional Classic Macintosh clipboard exchange over Program Linking (EtherTalk PPC/ADSP
// and Mac OS 9 `eppc://` TCP 3031) using Standard Additions Clipboard Commands (`'Jons'`/`'gClp'`,
// `'Jons'`/`'pClp'`, `'Jons'`/`'iClp'`) with automatic Core Suite `pClipboard` (`'pcli'`)
// fallback for System 7.5–8.1 hosts.
//
// Authoritative specifications & binary verification:
// - Apple `StandardAdditions.sdef` (`Clipboard Commands` suite `'syso'`):
//   - `the clipboard`: event class `'Jons'` (`0x4A6F6E73`), event ID `'gClp'` (`0x67436C70`),
//     optional parameter `'rtyp'` (`typeType`).
//   - `set the clipboard to`: event class `'Jons'`, event ID `'pClp'` (`0x70436C70`),
//     direct parameter `'----'`.
//   - `clipboard info`: event class `'Jons'`, event ID `'iClp'` (`0x69436C70`),
//     optional parameter `'for '` (`typeType`).
// - Universal Interfaces 3.4.2 `AERegistry.h:452` (`pClipboard = 'pcli'`) and Mac OS 9.2.2
//   `AppleScript.bin @ 0xb7e4a` / System 7.6.1 `Finder_Scripting_Extension.bin @ 0x22b9`
//   (Core Suite `getd`/`setd` on property `'pcli'`).
// - Classic Mac OS `PACK 8` (`docs/reverse-engineering/04-ppc-eppc.md` §3): reply-gating requires
//   `'inte' = 'nevi'` and `'timo'`/`'repq'` attributes, already handled by `PPCSession` and `EPPCClient`.

import Foundation
public import Utilities

// MARK: - Clipboard Flavor Info

/// Metadata for a single Scrap Manager flavor reported by Standard Additions `clipboard info`
/// (`'Jons'` / `'iClp'`).
public struct PPCClipboardFlavorInfo: Equatable, Sendable, Codable {
    /// Four-character Mac `OSType` code (e.g. `"TEXT"`, `"PICT"`, `"styl"`).
    public let typeCode: String
    /// Big-endian 32-bit `OSType` numeric value.
    public let rawType: UInt32
    /// Unpadded flavor payload length in bytes on the remote Classic Mac.
    public let byteSize: Int32

    /// Creates a clipboard flavor info entry.
    public init(type: AEFourCC, byteSize: Int32) {
        self.typeCode = type.description
        self.rawType = type.rawValue
        self.byteSize = byteSize
    }

    /// Corresponding ``AEFourCC`` code.
    public var fourCC: AEFourCC {
        AEFourCC(rawValue: rawType)
    }
}

// MARK: - Unified PPC / EPPC Apple Event Sender Protocol

/// Common abstraction implemented by both ``PPCSession`` (EtherTalk ADSP) and ``EPPCClient``
/// (Mac OS 9 `eppc://` TCP 3031) so higher-level Apple Event workflows such as clipboard sync
/// run identically over every transport without duplicating protocol logic.
public protocol PPCAppleEventSender: Sendable {
    /// Send an ``AppleEvent`` and optionally await its `'aevt'`/`'ansr'` reply.
    func sendAppleEvent(
        _ event: AppleEvent,
        expectReply: Bool,
        throwOnReplyError: Bool,
        replyTimeout: Duration
    ) async throws -> AppleEvent?
}

extension PPCSession: PPCAppleEventSender {}
extension EPPCClient: PPCAppleEventSender {}

// MARK: - Clipboard Descriptor Codec

/// Stateless encoder/decoder bridging ``MacClipboardContent`` (host UTF-8/LF + PNG) and
/// Classic Mac OS Apple Event clipboard descriptors (`'TEXT'` MacRoman/CR, `'PICT'` v2, `'list'`).
public enum PPCClipboardCodec {
    /// Encodes a host ``MacClipboardContent`` into an ``AEDesc`` ready for Standard Additions
    /// `set the clipboard to` (`'Jons'`/`'pClp'`) or Core Suite `setd` on `'pcli'`.
    ///
    /// - Parameters:
    ///   - content: Host clipboard snapshot containing text, PNG image, or raw Scrap flavors.
    ///   - preferImage: When both `text` and `pngImage` are populated, chooses `'PICT'` if `true`
    ///     or `'TEXT'` if `false` (default prefers `'PICT'` when no text is present, and `'TEXT'`
    ///     when text is present unless `preferImage` is requested).
    /// - Returns: Encoded ``AEDesc`` (`.text(...)`, `.pict(...)`, or `.raw(...)`).
    public static func encodeDescriptor(
        from content: MacClipboardContent,
        preferImage: Bool = false
    ) throws -> AEDesc {
        if preferImage, let png = content.pngImage {
            let pict = try MacClipboardCodec.hostPNGToClassicPICT(png)
            return .pict(pict)
        }
        if let text = content.text {
            // Convert LF/CRLF -> Classic Mac CR before AEDescCodec encodes MacRoman ('TEXT').
            let crText = MacClipboardCodec.normalizeLineEndingsToCR(text)
            // Text copied from elsewhere arrives with "?" for what the Mac can't show, rather than not at all.
            return .text(MacRomanCodec.decode(MacRomanCodec.encodeWithReplacement(crText)) ?? crText)
        }
        if let png = content.pngImage {
            let pict = try MacClipboardCodec.hostPNGToClassicPICT(png)
            return .pict(pict)
        }
        if let firstRaw = content.rawFlavors.first {
            return .raw(type: AEFourCC(rawValue: firstRaw.type), data: firstRaw.data)
        }
        return .text("")
    }

    /// Decodes an Apple Event reply descriptor (`'----'`) returned by `'Jons'`/`'gClp'` or
    /// `'core'`/`'getd'` into a host-normalized ``MacClipboardContent``.
    ///
    /// Handles `'TEXT'` (MacRoman + CR → UTF-8 + LF), `'utxt'` (UTF-16 BE → UTF-8 + LF),
    /// `'utf8'` (UTF-8 + CR → LF), `'PICT'` (QuickDraw PICT → PNG, or the JPEG file that it holds), and `'reco'`/`'list'`
    /// containers carrying multiple clipboard flavors.
    public static func decodeDescriptor(_ descriptor: AEDesc) -> MacClipboardContent {
        var text: String?
        var pngImage: Data?
        var jpegImage: Data?
        var imageWidth: Int?
        var imageHeight: Int?
        var rawFlavors: [MacScrapFlavor] = []

        func ingest(_ desc: AEDesc) {
            switch desc {
            case .text(let macText):
                if text == nil {
                    text = MacClipboardCodec.normalizeLineEndingsToLF(macText)
                }
                let rawBytes = MacRomanCodec.encodeWithReplacement(macText)
                rawFlavors.append(MacScrapFlavor(type: MacScrapFlavor.typeTEXT, data: rawBytes))

            case .unicodeText(let str):
                if text == nil {
                    text = MacClipboardCodec.normalizeLineEndingsToLF(str)
                }
                if let utf16 = str.data(using: .utf16BigEndian) {
                    rawFlavors.append(MacScrapFlavor(type: MacScrapFlavor.typeUtxt, data: utf16))
                }

            case .utf8Text(let str):
                if text == nil {
                    text = MacClipboardCodec.normalizeLineEndingsToLF(str)
                }
                rawFlavors.append(MacScrapFlavor(type: MacScrapFlavor.typeUtf8, data: Data(str.utf8)))

            case .raw(let type, let data):
                rawFlavors.append(MacScrapFlavor(type: type.rawValue, data: data))
                if type == AEConstants.typePICT {
                    guard pngImage == nil, jpegImage == nil else { return }
                    if let converted = MacClipboardCodec.classicPICTToHostPNG(data) {
                        (pngImage, imageWidth, imageHeight) = converted
                    } else if let converted = MacClipboardCodec.classicPICTToHostJPEG(data) {
                        (jpegImage, imageWidth, imageHeight) = converted
                    }
                } else if text == nil, let converted = desc.textValue {
                    text = MacClipboardCodec.normalizeLineEndingsToLF(converted)
                } else if type == AEConstants.typeChar, text == nil {
                    text = MacClipboardCodec.classicTextToHostUTF8(data)
                }

            case .record(let fields):
                for field in fields {
                    ingest(field.value)
                }

            case .list(let items):
                for item in items {
                    ingest(item)
                }

            case .null:
                break

            default:
                // Fall back to string representation for scalar clipboard replies (e.g. integers).
                if text == nil {
                    text = desc.displayString
                }
            }
        }

        ingest(descriptor)
        return MacClipboardContent(
            text: text,
            pngImage: pngImage,
            jpegImage: jpegImage,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            rawFlavors: rawFlavors
        )
    }

    /// Parses the `'list'` reply returned by Standard Additions `clipboard info` (`'Jons'`/`'iClp'`).
    ///
    /// Standard Additions encodes each clipboard flavor as a 2-element `'list'`:
    /// `[AEDesc.type(<OSType>), AEDesc.int32(<byteSize>)]` (verified in `StandardAdditions.sdef`).
    public static func decodeClipboardInfo(_ descriptor: AEDesc) -> [PPCClipboardFlavorInfo] {
        guard case .list(let entries) = descriptor else { return [] }
        var result: [PPCClipboardFlavorInfo] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard case .list(let pair) = entry, pair.count >= 2 else { continue }
            let flavorType: AEFourCC
            switch pair[0] {
            case .type(let t), .enumerated(let t), .keyword(let t):
                flavorType = t
            default:
                continue
            }
            let size: Int32
            switch pair[1] {
            case .int32(let n): size = n
            case .uint32(let n): size = Int32(clamping: n)
            case .int16(let n): size = Int32(n)
            case .uint16(let n): size = Int32(n)
            default: size = 0
            }
            result.append(PPCClipboardFlavorInfo(type: flavorType, byteSize: size))
        }
        return result
    }
}

// MARK: - High-Level Clipboard Operations on PPC & EPPC Sessions

extension PPCAppleEventSender {
    /// Queries available Scrap Manager flavors and sizes on the remote Classic Mac using
    /// Standard Additions `clipboard info` (`'Jons'` / `'iClp'`).
    public func clipboardInfo(
        for flavorType: AEFourCC? = nil,
        timeout: Duration = .seconds(15)
    ) async throws -> [PPCClipboardFlavorInfo] {
        let reply = try await sendAppleEvent(
            .clipboardInfo(for: flavorType, returnID: 0),
            expectReply: true,
            throwOnReplyError: true,
            replyTimeout: timeout
        )
        guard let direct = reply?.directObject else { return [] }
        return PPCClipboardCodec.decodeClipboardInfo(direct)
    }

    /// Pulls the remote Classic Mac's clipboard over Program Linking.
    ///
    /// Protocol strategy:
    /// 1. If `requestedType` is specified (e.g. `'TEXT'` or `'PICT'`), sends Standard Additions
    ///    `'Jons'`/`'gClp'` with `'rtyp' = requestedType`.
    /// 2. If `requestedType == nil` (auto), probes `'Jons'`/`'iClp'` (`clipboard info`) first so
    ///    both `'TEXT'` and `'PICT'` flavors are fetched cleanly when available; if `clipboard info`
    ///    returns empty or is unsupported, sends plain `'Jons'`/`'gClp'` without `'rtyp'`.
    /// 3. If the remote Mac responds with `errAEEventNotHandled` (`-1708`, e.g., System 7.5–8.1
    ///    without Standard Additions), automatically falls back to Core Suite `'core'`/`'getd'` on
    ///    property `pClipboard` (`'pcli'`).
    public func getClipboard(
        requestedType: AEFourCC? = nil,
        timeout: Duration = .seconds(15)
    ) async throws -> MacClipboardContent {
        // Explicit flavor requested: issue direct 'Jons'/'gClp' with 'rtyp' (fallback to core/getd pcli).
        if let requestedType {
            do {
                let reply = try await sendAppleEvent(
                    .getClipboard(as: requestedType, returnID: 0),
                    expectReply: true,
                    throwOnReplyError: true,
                    replyTimeout: timeout
                )
                guard let direct = reply?.directObject else { return MacClipboardContent() }
                return PPCClipboardCodec.decodeDescriptor(direct)
            } catch PPCError.appleEventError(let code, _) where code == AEConstants.errAEEventNotHandled {
                let fallback = try await sendAppleEvent(
                    .getClipboardProperty(requestedType: requestedType, returnID: 0),
                    expectReply: true,
                    throwOnReplyError: true,
                    replyTimeout: timeout
                )
                guard let direct = fallback?.directObject else { return MacClipboardContent() }
                return PPCClipboardCodec.decodeDescriptor(direct)
            }
        }

        // Auto mode: inspect clipboard info first so we pull both TEXT and PICT when present.
        do {
            let info = try await clipboardInfo(timeout: timeout)
            let hasText = info.contains(where: { $0.fourCC == AEConstants.typeChar })
            let hasPICT = info.contains(where: { $0.fourCC == AEConstants.typePICT })

            if hasText || hasPICT {
                var mergedText: String?
                var mergedPNG: Data?
                var mergedJPEG: Data?
                var mergedWidth: Int?
                var mergedHeight: Int?
                var mergedFlavors: [MacScrapFlavor] = []

                if hasText {
                    if let textReply = try await sendAppleEvent(
                        .getClipboard(as: AEConstants.typeChar, returnID: 0),
                        expectReply: true,
                        throwOnReplyError: true,
                        replyTimeout: timeout
                    )?.directObject {
                        let decoded = PPCClipboardCodec.decodeDescriptor(textReply)
                        mergedText = decoded.text
                        mergedFlavors.append(contentsOf: decoded.rawFlavors)
                    }
                }
                if hasPICT {
                    if let pictReply = try await sendAppleEvent(
                        .getClipboard(as: AEConstants.typePICT, returnID: 0),
                        expectReply: true,
                        throwOnReplyError: true,
                        replyTimeout: timeout
                    )?.directObject {
                        let decoded = PPCClipboardCodec.decodeDescriptor(pictReply)
                        mergedPNG = decoded.pngImage
                        mergedJPEG = decoded.jpegImage
                        mergedWidth = decoded.imageWidth
                        mergedHeight = decoded.imageHeight
                        mergedFlavors.append(contentsOf: decoded.rawFlavors)
                    }
                }
                return MacClipboardContent(
                    text: mergedText,
                    pngImage: mergedPNG,
                    jpegImage: mergedJPEG,
                    imageWidth: mergedWidth,
                    imageHeight: mergedHeight,
                    rawFlavors: mergedFlavors
                )
            }

            // Clipboard info returned no TEXT/PICT (or empty list): fetch default flavor directly.
            let reply = try await sendAppleEvent(
                .getClipboard(as: nil, returnID: 0),
                expectReply: true,
                throwOnReplyError: true,
                replyTimeout: timeout
            )
            guard let direct = reply?.directObject else { return MacClipboardContent() }
            return PPCClipboardCodec.decodeDescriptor(direct)
        } catch PPCError.appleEventError(let code, _) where code == AEConstants.errAEEventNotHandled {
            // System 7.5–8.1 fallback without Standard Additions: Core Suite getd on pClipboard ('pcli').
            let fallback = try await sendAppleEvent(
                .getClipboardProperty(requestedType: nil, returnID: 0),
                expectReply: true,
                throwOnReplyError: true,
                replyTimeout: timeout
            )
            guard let direct = fallback?.directObject else { return MacClipboardContent() }
            return PPCClipboardCodec.decodeDescriptor(direct)
        }
    }

    /// Pushes host clipboard content (`UTF-8` text and/or `PNG` image) to the remote Classic Mac
    /// over Program Linking using Standard Additions `set the clipboard to` (`'Jons'` / `'pClp'`),
    /// falling back to Core Suite `'core'`/`'setd'` on `pClipboard` (`'pcli'`) if the remote host
    /// returns `errAEEventNotHandled` (`-1708`).
    public func setClipboard(
        _ content: MacClipboardContent,
        preferImage: Bool = false,
        timeout: Duration = .seconds(15)
    ) async throws {
        let descriptor = try PPCClipboardCodec.encodeDescriptor(from: content, preferImage: preferImage)
        do {
            _ = try await sendAppleEvent(
                .setClipboard(to: descriptor, returnID: 0),
                expectReply: true,
                throwOnReplyError: true,
                replyTimeout: timeout
            )
        } catch PPCError.appleEventError(let code, _) where code == AEConstants.errAEEventNotHandled {
            _ = try await sendAppleEvent(
                .setClipboardProperty(to: descriptor, returnID: 0),
                expectReply: true,
                throwOnReplyError: true,
                replyTimeout: timeout
            )
        }
    }

    /// Convenience wrapper pushing plain UTF-8 text (`\n` → `\r`, UTF-8 → MacRoman `'TEXT'`).
    public func setClipboardText(_ text: String, timeout: Duration = .seconds(15)) async throws {
        try await setClipboard(MacClipboardContent(text: text), timeout: timeout)
    }
}
