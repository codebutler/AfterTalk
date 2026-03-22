// IconRenderer.swift
// AfterTalkGUI
//
// File and folder icon rendering — uses real AFP Desktop Database icons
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
    /// Draw icon for a file, using cached texture if available, system icon fallback.
    /// The transform bitmask controls visual appearance (open, selected, disabled).
    @discardableResult
    static func drawIcon(for item: AFPFileInfo, size: Float = 16, cache: IconTextureCache? = nil, transform: IconTransform = []) -> ImVec2 {
        // Pixel-level transforms (open/disabled) are baked into the texture;
        // selected darkening is applied via ImGui tint color for efficiency.
        let tint = transform.contains(.selected)
            ? ImVec4(0.45, 0.45, 0.45, 1.0)
            : ImVec4(1, 1, 1, 1)
        let textureTransform = transform.subtracting(.selected)

        // Try real icon from Desktop Database cache
        if let cache = cache, let cached = cache.getIcon(for: item, transform: textureTransform) {
            return drawTextureIcon(cached.textureID, size: size, tint: tint)
        }

        // Fallback: embedded system icons
        let large = size >= 24
        let texID = SystemIconTextures.shared.textureFor(item: item, large: large, transform: textureTransform)
        return drawTextureIcon(texID, size: size, tint: tint)
    }

    /// Render a texture icon at the given size with optional tint
    @discardableResult
    static func drawTextureIcon(_ textureID: ImTextureID, size: Float, tint: ImVec4 = ImVec4(1, 1, 1, 1)) -> ImVec2 {
        Image(textureID: textureID, size: ImVec2(size, size), tintColor: tint).render()
        return ImVec2(size, size)
    }
}

// Helper to create ImU32 color values
func IM_COL32(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> ImU32 {
    return ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(a) << 24)
}
