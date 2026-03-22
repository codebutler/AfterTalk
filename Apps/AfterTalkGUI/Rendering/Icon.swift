// Icon.swift
// AfterTalkGUI
//
// Declarative icon component — renders AFP file/folder icons using
// cached textures or DrawList fallbacks.

import SwiftImGui
import CImGui
import AFPProtocol

/// Displays a file or folder icon at the current cursor position.
///
/// Uses real AFP Desktop Database icons when available (via the
/// texture cache), system icon textures as a second choice, and
/// simple DrawList shape fallbacks as a last resort.
///
/// ```swift
/// Icon(for: item, size: 32, cache: session.iconCache)
/// ```
struct Icon: UIComponent {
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

    func render() {
        MainActor.assumeIsolated {
            _ = IconRenderer.drawIcon(for: item, size: size, cache: cache, transform: transform)
        }
    }
}
