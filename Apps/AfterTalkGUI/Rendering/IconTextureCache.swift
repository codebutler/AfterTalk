// IconTextureCache.swift
// AfterTalkGUI
//
// Caches AFP file icons as Metal textures for ImGui rendering.
// Uses AFPIconFetcher (shared with CLI) for icon data retrieval.

import Foundation
import CImGui
import AFPProtocol
import Utilities

/// Cached icon texture for ImGui rendering
struct CachedIcon {
    let textureID: ImTextureID
    let width: Int
    let height: Int
    let rgba: [UInt8]  // Original pixel data (for creating transform variants)
}

/// Fetches and caches icon textures from AFP servers
@MainActor
final class IconTextureCache {
    private var cache: [String: CachedIcon] = [:]
    private var transformCache: [String: ImTextureID] = [:]  // Keyed by "\(cacheKey)_\(transform.rawValue)"
    private var pending: Set<String> = []
    private var dtRefNum: UInt16?
    private let client: AFPClient
    private let volumeID: UInt16

    /// Current directory ID (updated by BrowserSession on navigation)
    var currentDirectoryID: UInt32 = 2

    init(client: AFPClient, volumeID: UInt16) {
        self.client = client
        self.volumeID = volumeID
    }

    deinit {
        for (_, icon) in cache {
            ImGui_ImplMetal_Bridge_DestroyTexture(icon.textureID)
        }
        for (_, texID) in transformCache {
            ImGui_ImplMetal_Bridge_DestroyTexture(texID)
        }
    }

    /// Get a cached icon texture, or nil if not yet loaded.
    /// Triggers async fetch if not cached and not already pending.
    func getIcon(for item: AFPFileInfo, transform: IconTransform = []) -> CachedIcon? {
        let key = cacheKey(for: item)
        guard let cached = cache[key] else {
            guard !pending.contains(key) else { return nil }

            // Directories without custom icon flag → use system icon
            if item.isDirectory {
                guard let fi = item.finderInfo, fi.finderFlags.contains(.hasCustomIcon) else { return nil }
            } else {
                // Files without FinderInfo → use system icon
                guard item.finderInfo != nil else { return nil }
            }

            pending.insert(key)
            Task { @MainActor in
                await fetchAndCache(key: key, item: item)
                pending.remove(key)
            }
            return nil
        }

        if transform.isEmpty { return cached }

        // Return or create the transformed variant
        let transformKey = "\(key)_\(transform.rawValue)"
        if let cachedTexID = transformCache[transformKey] {
            return CachedIcon(textureID: cachedTexID, width: cached.width, height: cached.height, rgba: cached.rgba)
        }
        let transformed = SystemIconTextures.applyTransform(
            cached.rgba, width: cached.width, height: cached.height, transform: transform
        )
        let texID = transformed.withUnsafeBufferPointer { ptr in
            ImGui_ImplMetal_Bridge_CreateTextureRGBA(ptr.baseAddress, Int32(cached.width), Int32(cached.height))
        }
        if texID != ImTextureID_Invalid {
            transformCache[transformKey] = texID
            return CachedIcon(textureID: texID, width: cached.width, height: cached.height, rgba: cached.rgba)
        }
        return cached
    }

    /// Get RGBA pixel data for hit testing (checks cache first, falls back to system icons)
    func getHitTestRGBA(for item: AFPFileInfo) -> (rgba: [UInt8], width: Int, height: Int)? {
        let key = cacheKey(for: item)
        if let cached = cache[key] {
            return (cached.rgba, cached.width, cached.height)
        }
        return SystemIconTextures.shared.getRGBA(for: item, large: true)
    }

    private func cacheKey(for item: AFPFileInfo) -> String {
        if let fi = item.finderInfo, fi.finderFlags.contains(.hasCustomIcon) {
            return "custom/\(item.nodeID)"
        }
        if item.isDirectory { return "folder" }
        guard let fi = item.finderInfo else { return "unknown" }
        return "\(fi.fileType.stringValue)/\(fi.creator.stringValue)"
    }

    private func fetchAndCache(key: String, item: AFPFileInfo) async {
        // Open Desktop Database if needed (for non-custom file icon lookups)
        if dtRefNum == nil {
            dtRefNum = try? await client.openDT(volumeID: volumeID)
        }

        // Use shared AFPIconFetcher for all icon retrieval
        let icon = await AFPIconFetcher.fetchIcon(
            client: client,
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            item: item,
            dtRefNum: dtRefNum
        )

        guard let icon = icon else { return }

        // Convert RGBA to Metal texture
        let rgbaData = [UInt8](icon.rgba)
        let texID = rgbaData.withUnsafeBufferPointer { ptr -> ImTextureID in
            ImGui_ImplMetal_Bridge_CreateTextureRGBA(ptr.baseAddress, Int32(icon.width), Int32(icon.height))
        }

        guard texID != ImTextureID_Invalid else { return }
        cache[key] = CachedIcon(textureID: texID, width: icon.width, height: icon.height, rgba: rgbaData)
    }
}
