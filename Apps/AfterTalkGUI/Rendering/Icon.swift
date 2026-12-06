// Icon.swift
// AfterTalkGUI
//
// Declarative icon component — renders AFP file/folder icons using
// cached textures or system icon fallbacks.

import SwiftImGui
import CImGui
import AFPProtocol

/// Displays a file or folder icon at the current cursor position.
@MainActor
struct Icon: Screen {
    let item: AFPFileInfo
    let size: Float
    let cache: IconTextureCache?
    let transform: IconTransform

    init(for item: AFPFileInfo, size: Float = 16, cache: IconTextureCache? = nil, transform: IconTransform = []) {
        self.item = item
        self.size = size
        self.cache = cache
        self.transform = transform
    }

    @UIBuilder var body: Void {
        let resolved = IconRenderer.resolveTexture(for: item, size: size, cache: cache, transform: transform)
        Image(textureID: resolved.textureID, size: ImVec2(size, size), tintColor: resolved.tint)
    }
}
