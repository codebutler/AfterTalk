// IconTextureCache.swift
// AfterTalkGUI
//
// Caches AFP file icons as Metal textures for ImGui rendering.
// Uses AFPIconFetcher (shared with CLI) for icon data retrieval.

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacFormats
import Utilities

/// Cached icon texture for ImGui rendering
struct CachedIcon {
    let textureID: ImTextureID
    let width: Int
    let height: Int
    let rgba: [UInt8]  // Original pixel data (for creating transform variants)
}

/// Fetches and caches icon textures from AFP servers with negative caching and VRAM caps.
@MainActor
final class IconTextureCache {
    private static let maxCachedIcons = 256
    private static let maxTransformTextures = 512

    private var cache: [String: CachedIcon] = [:]
    private var cacheOrder: [String] = []
    private var transformCache: [String: ImTextureID] = [:]  // Keyed by "\(cacheKey)_\(transform.rawValue)"
    private var transformOrder: [String] = []
    private var pending: Set<String> = []
    private var failedKeys: Set<String> = []  // Negative cache to avoid re-fetching missing icons every frame
    private var fetchTasks: [String: Task<Void, Never>] = [:]
    private var dtRefNum: UInt16?
    private var dtOpenTask: Task<UInt16?, Never>?
    private var isClosed: Bool = false

    private let client: AFPClient
    private let volumeID: UInt16

    /// The folder an item is in: in an expanded list, not the folder the window shows.
    private let folderID: @MainActor (AFPFileInfo) -> UInt32?

    init(client: AFPClient, volumeID: UInt16, folderID: @escaping @MainActor (AFPFileInfo) -> UInt32?) {
        self.client = client
        self.volumeID = volumeID
        self.folderID = folderID
    }

    deinit {
        for (_, icon) in cache {
            CImGui_DestroyTexture(icon.textureID)
        }
        for (_, texID) in transformCache {
            CImGui_DestroyTexture(texID)
        }
    }

    /// Close Desktop Database handle and cancel any in-flight icon fetches.
    func close() async {
        isClosed = true
        for (_, task) in fetchTasks {
            task.cancel()
        }
        fetchTasks.removeAll()
        pending.removeAll()
        dtOpenTask?.cancel()
        dtOpenTask = nil

        if let ref = dtRefNum {
            dtRefNum = nil
            try? await client.closeDT(dtRefNum: ref)
        }
    }

    /// Get a cached icon texture, or nil if not yet loaded.
    /// Triggers async fetch if not cached and not already pending or known missing.
    func getIcon(for item: AFPFileInfo, transform: IconTransform = []) -> CachedIcon? {
        guard !isClosed else { return nil }
        let key = cacheKey(for: item)
        guard let cached = cache[key] else {
            guard !pending.contains(key), !failedKeys.contains(key) else { return nil }

            // Directories without custom icon flag → use system icon
            if item.isDirectory {
                guard let fi = item.finderInfo, fi.finderFlags.contains(.hasCustomIcon) else { return nil }
            } else {
                // Files without FinderInfo → use system icon
                guard item.finderInfo != nil else { return nil }
            }

            guard let dirID = folderID(item) else { return nil }
            pending.insert(key)
            fetchTasks[key] = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.fetchAndCache(key: key, item: item, directoryID: dirID)
                self.pending.remove(key)
                self.fetchTasks.removeValue(forKey: key)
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
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(cached.width), Int32(cached.height))
        }
        if texID != ImTextureID_Invalid {
            insertTransformTexture(key: transformKey, texID: texID)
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

    private func ensureDTRefNum() async -> UInt16? {
        if let dtRefNum { return dtRefNum }
        if let existingTask = dtOpenTask {
            return await existingTask.value
        }
        let task = Task<UInt16?, Never> { [client, volumeID] in
            try? await client.openDT(volumeID: volumeID)
        }
        dtOpenTask = task
        let result = await task.value
        if !isClosed {
            dtRefNum = result
        } else if let ref = result {
            try? await client.closeDT(dtRefNum: ref)
            return nil
        }
        dtOpenTask = nil
        return dtRefNum
    }

    private func fetchAndCache(key: String, item: AFPFileInfo, directoryID: UInt32) async {
        guard !Task.isCancelled, !isClosed else { return }

        // Open Desktop Database once (coalesced across concurrent fetches)
        let dtRef = await ensureDTRefNum()
        guard !Task.isCancelled, !isClosed else { return }

        // Use shared AFPIconFetcher for all icon retrieval
        let icon = await AFPIconFetcher.fetchIcon(
            client: client,
            volumeID: volumeID,
            directoryID: directoryID,
            item: item,
            dtRefNum: dtRef
        )

        guard !Task.isCancelled, !isClosed else { return }

        guard let icon = icon,
              icon.width > 0, icon.height > 0,
              icon.rgba.count == icon.width * icon.height * 4 else {
            failedKeys.insert(key)
            return
        }

        // Convert RGBA to GPU texture
        let rgbaData = [UInt8](icon.rgba)
        let texID = rgbaData.withUnsafeBufferPointer { ptr -> ImTextureID in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(icon.width), Int32(icon.height))
        }

        guard texID != ImTextureID_Invalid else {
            failedKeys.insert(key)
            return
        }
        insertIcon(key: key, icon: CachedIcon(textureID: texID, width: icon.width, height: icon.height, rgba: rgbaData))
    }

    private func insertIcon(key: String, icon: CachedIcon) {
        if let old = cache.removeValue(forKey: key) {
            cacheOrder.removeAll { $0 == key }
            destroyTextureDeferred(old.textureID)
        }
        cache[key] = icon
        cacheOrder.append(key)

        while cacheOrder.count > Self.maxCachedIcons {
            let evictKey = cacheOrder.removeFirst()
            if let evicted = cache.removeValue(forKey: evictKey) {
                destroyTextureDeferred(evicted.textureID)
            }
            let prefix = "\(evictKey)_"
            let toRemove = transformOrder.filter { $0.hasPrefix(prefix) }
            for tk in toRemove {
                if let tex = transformCache.removeValue(forKey: tk) {
                    destroyTextureDeferred(tex)
                }
            }
            transformOrder.removeAll { $0.hasPrefix(prefix) }
        }
    }

    private func insertTransformTexture(key: String, texID: ImTextureID) {
        if let old = transformCache.removeValue(forKey: key) {
            transformOrder.removeAll { $0 == key }
            destroyTextureDeferred(old)
        }
        transformCache[key] = texID
        transformOrder.append(key)

        while transformOrder.count > Self.maxTransformTextures {
            let evictKey = transformOrder.removeFirst()
            if let evicted = transformCache.removeValue(forKey: evictKey) {
                destroyTextureDeferred(evicted)
            }
        }
    }

    /// Defer Metal texture destruction to the start of the next frame so a texture
    /// already referenced by this frame's ImDrawList is never freed before submission.
    private func destroyTextureDeferred(_ texID: ImTextureID) {
        DeferredActionQueue.shared.enqueue {
            CImGui_DestroyTexture(texID)
        }
    }
}
