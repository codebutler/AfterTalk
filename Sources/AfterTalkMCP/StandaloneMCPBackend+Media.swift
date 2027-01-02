// StandaloneMCPBackend+Media.swift
// AfterTalkMCP
//
// Reads MacPaint, HyperCard and PICT documents (`mac_decode_media`).

#if !os(WASI)
import Foundation
public import MCP
import ClassicMacArchives
import ClassicMacFormats

extension StandaloneMCPBackend {
    public func decodeMedia(
        target: FileTarget,
        format: String,
        cardIndex: Int,
        includeScripts: Bool,
        includeImage: Bool,
        includePartOverlays: Bool
    ) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        let file = try await extractClassicMacFile(target: target)
        switch try Self.mediaFormat(of: file, requested: format) {
        case "macpaint", "pntg":
            return try Self.decodeMacPaint(file, includeImage: includeImage)
        case "hypercard", "stak":
            return try Self.decodeHyperCard(
                file,
                cardIndex: cardIndex,
                includeScripts: includeScripts,
                includeImage: includeImage,
                includePartOverlays: includePartOverlays
            )
        case "pict":
            return try Self.decodePICT(file, includeImage: includeImage)
        default:
            throw AfterTalkMCPError.invalidArgument("Unsupported format '\(format)'. Use 'auto', 'macpaint', 'hypercard', or 'pict'.")
        }
    }

    /// The format that the client asked for. For "auto" it comes from the file's type, its name or its first bytes.
    private static func mediaFormat(of file: ClassicMacFile, requested: String) throws -> String {
        let requested = requested.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard requested == "auto" || requested.isEmpty else { return requested }

        let data = file.dataFork
        let typeStr = file.fileType.value != 0 ? file.fileType.stringValue : ""
        let ext = QuickLookClassifier.lowercaseExtension(of: file.filename)
        if typeStr == "STAK" || ext == "stak" || ext == "hc" || ext == "stack" || HyperCardStackDecoder.looksLikeHyperCardStack(data) {
            return "hypercard"
        } else if typeStr == "PNTG" || ext == "pntg" || ext == "mpnt" || ext == "mac" || MacPaintDecoder.looksLikeMacPaint(data) {
            return "macpaint"
        } else if typeStr == "PICT" || ext == "pict" || ext == "pct" || MacPICTDecoder.looksLikePICT(data) {
            return "pict"
        }
        throw AfterTalkMCPError.operationFailed("Could not auto-detect MacPaint ('PNTG'), HyperCard ('STAK'), or QuickDraw ('PICT') format in '\(file.filename)'.")
    }

    private static func decodeMacPaint(
        _ file: ClassicMacFile,
        includeImage: Bool
    ) throws -> (payload: Value, mediaContent: [Tool.Content]) {
        guard let mp = MacPaintDecoder.decode(file.dataFork) else {
            throw AfterTalkMCPError.operationFailed("Failed to decode '\(file.filename)' as a MacPaint ('PNTG') document.")
        }
        var media: [Tool.Content] = []
        if includeImage, let png = mp.toPNG() {
            media.append(.image(png, mimeType: "image/png"))
        }
        let payload: Value = .object([
            "format": .string("macpaint"),
            "name": .string(file.filename),
            "width": .int(mp.width),
            "height": .int(mp.height),
            "version": .int(Int(mp.version)),
            "had_macbinary_header": .bool(mp.hadMacBinaryHeader),
            "has_custom_patterns": .bool(mp.hasCustomPatterns),
            "pattern_count": .int(mp.patterns.count),
            "decoded_scanlines": .int(mp.decodedScanlines),
        ])
        return (payload, media)
    }

    private static func decodeHyperCard(
        _ file: ClassicMacFile,
        cardIndex: Int,
        includeScripts: Bool,
        includeImage: Bool,
        includePartOverlays: Bool
    ) throws -> (payload: Value, mediaContent: [Tool.Content]) {
        guard let stack = HyperCardStackDecoder.decode(file.dataFork) else {
            throw AfterTalkMCPError.operationFailed("Failed to decode '\(file.filename)' as a HyperCard ('STAK') stack.")
        }
        let zeroBasedCard = max(0, cardIndex - 1)
        if !stack.cards.isEmpty && zeroBasedCard >= stack.cards.count {
            throw AfterTalkMCPError.invalidArgument("'card_index' \(cardIndex) is out of range (stack has \(stack.cards.count) card(s)).")
        }
        var media: [Tool.Content] = []
        if includeImage && !stack.cards.isEmpty,
           let png = stack.renderCardPNG(cardIndex: zeroBasedCard, includePartOverlays: includePartOverlays) {
            media.append(.image(png, mimeType: "image/png"))
        }

        let allScripts = stack.allScripts()
        var obj: [String: Value] = [
            "format": .string("hypercard"),
            "name": .string(file.filename),
            "hypercard_version": .string(stack.isHyperCard2 ? "2.x" : "1.x"),
            "format_version": .int(Int(stack.formatVersion)),
            "created_by_version": .string(stack.createdByVersion),
            "modified_by_version": .string(stack.modifiedByVersion),
            "card_width": .int(stack.cardWidth),
            "card_height": .int(stack.cardHeight),
            "card_count": .int(stack.cards.count),
            "background_count": .int(stack.backgrounds.count),
            "bitmap_count": .int(stack.bitmaps.count),
            "script_count": .int(allScripts.count),
            "rendered_card_index": .int(stack.cards.isEmpty ? 0 : (zeroBasedCard + 1)),
            "user_level": .int(Int(stack.userLevel)),
            "password_protected": .bool(stack.isPasswordProtected),
            "cards": .array(stack.cards.enumerated().map { Self.describe($1, number: $0 + 1, in: stack) }),
            "block_counts": .object(stack.blockCounts.mapValues { .int($0) }),
        ]
        if includeScripts {
            obj["scripts"] = .array(allScripts.map { entry in
                .object([
                    "owner_kind": .string(entry.ownerKind),
                    "owner_id": .int(Int(entry.ownerID)),
                    "owner_name": .string(entry.ownerName),
                    "display_title": .string(entry.displayTitle),
                    "card_number": entry.cardIndex.map { .int($0 + 1) } ?? .null,
                    "script": .string(entry.script),
                ])
            })
        }
        return (.object(obj), media)
    }

    /// A card with the fields and buttons that it and its background have.
    private static func describe(_ card: HyperCardCard, number: Int, in stack: HyperCardStack) -> Value {
        let bg = stack.background(for: card)
        let allParts = (bg?.parts ?? []) + card.parts
        let fields: [Value] = allParts.filter { $0.kind == .field }.map { part in
            .object([
                "id": .int(Int(part.id)),
                "scope": .string(part.isBackgroundPart ? "background" : "card"),
                "name": .string(part.name),
                "style": .string(part.style.label),
                "visible": .bool(part.isVisible),
                "rect": .array([.int(part.rect.left), .int(part.rect.top), .int(part.rect.right), .int(part.rect.bottom)]),
                "text": .string(stack.resolvedText(for: part, on: card, background: bg)),
            ])
        }
        let buttons: [Value] = allParts.filter { $0.kind == .button }.map { part in
            .object([
                "id": .int(Int(part.id)),
                "scope": .string(part.isBackgroundPart ? "background" : "card"),
                "name": .string(part.name),
                "style": .string(part.style.label),
                "visible": .bool(part.isVisible),
                "hilite": .bool(part.hilite),
                "rect": .array([.int(part.rect.left), .int(part.rect.top), .int(part.rect.right), .int(part.rect.bottom)]),
            ])
        }
        return .object([
            "card_number": .int(number),
            "id": .int(Int(card.id)),
            "name": .string(card.name),
            "background_id": .int(Int(card.backgroundID)),
            "bitmap_id": .int(Int(card.bitmapID)),
            "marked": .bool(card.isMarked),
            "fields": .array(fields),
            "buttons": .array(buttons),
        ])
    }

    private static func decodePICT(
        _ file: ClassicMacFile,
        includeImage: Bool
    ) throws -> (payload: Value, mediaContent: [Tool.Content]) {
        let data = file.dataFork
        guard let pict = MacPICTDecoder.decode(data, hasFileHeader: nil) else {
            throw AfterTalkMCPError.operationFailed("Failed to decode '\(file.filename)' as a QuickDraw PICT image.")
        }
        var media: [Tool.Content] = []
        if includeImage {
            // A JPEG inside the picture is handed on as it is, after the drawings beside it if there are any.
            // Of other QuickTime formats there is no image.
            if let converted = MacClipboardCodec.classicPICTToHostPNG(data) {
                media.append(.image(converted.png, mimeType: "image/png"))
                for file in pict.embeddedImages.prefix(8) where file.starts(with: [0xFF, 0xD8]) {
                    media.append(.image(file, mimeType: "image/jpeg"))
                }
            } else if let converted = MacClipboardCodec.classicPICTToHostJPEG(data) {
                media.append(.image(converted.jpeg, mimeType: "image/jpeg"))
            }
        }
        let payload: Value = .object([
            "format": .string("pict"),
            "embedded_format": pict.embeddedImageFormat.map { .string($0) } ?? .null,
            "name": .string(file.filename),
            "version": .int(pict.version),
            "width": .int(pict.width),
            "height": .int(pict.height),
            "extracted_text": .array(pict.extractedText.map { .string($0) }),
        ])
        return (payload, media)
    }
}
#endif
