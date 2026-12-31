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
        // An icon that is scrolled out of view is not loaded: a large folder has more of them than the
        // cache holds, and each would be fetched again as soon as another took its place.
        let isVisible = UI.isRectVisible(ImVec2(size, size))
        let resolved = IconRenderer.resolveTexture(
            for: item, size: size, cache: isVisible ? cache : nil, transform: transform
        )
        Image(textureID: resolved.textureID, size: ImVec2(size, size), tintColor: resolved.tint)
    }
}
