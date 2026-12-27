// IconRenderer.swift
// AfterTalkGUI
//
// File and folder icon texture resolution — uses real AFP Desktop Database icons
// when available, falls back to embedded system icon textures.

import SwiftImGui
import CImGui
import AFPProtocol

/// Icon transform bitmask matching Mac OS Icon Utilities constants (Icons.h).
/// Transforms are composable via OptionSet — base transforms (open/disabled)
/// are applied first, then selected (darkening) on top.
struct IconTransform: OptionSet, Hashable, Sendable {
    let rawValue: UInt16

    static let none     = IconTransform([])
    static let disabled = IconTransform(rawValue: 0x0001)
    static let offline  = IconTransform(rawValue: 0x0002)
    static let open     = IconTransform(rawValue: 0x0100)
    static let selected = IconTransform(rawValue: 0x4000)
}

@MainActor
enum IconRenderer {
    /// Resolve the texture ID and tint color for an item's icon.
    static func resolveTexture(
        for item: AFPFileInfo,
        size: Float = 16,
        cache: IconTextureCache? = nil,
        transform: IconTransform = []
    ) -> (textureID: ImTextureID, tint: ImVec4) {
        let tint = transform.contains(.selected)
            ? ImVec4(0.45, 0.45, 0.45, 1.0)
            : ImVec4(1, 1, 1, 1)
        let textureTransform = transform.subtracting(.selected)

        if let cache = cache, let cached = cache.getIcon(for: item, transform: textureTransform) {
            return (cached.textureID, tint)
        }

        let large = size >= 24
        let texID = SystemIconTextures.shared.textureFor(item: item, large: large, transform: textureTransform)
        return (texID, tint)
    }
}

// Helper to create ImU32 color values
func IM_COL32(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> ImU32 {
    return ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(a) << 24)
}
