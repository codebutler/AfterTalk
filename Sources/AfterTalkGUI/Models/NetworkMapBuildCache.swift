// NetworkMapBuildCache.swift
// AfterTalkGUI
//
// Keeps the last Network Map so that drawing a frame does not build it again

import AfterTalkClient

/// The last built Network Map and its layouts. The map window and the inspector draw from the same
/// one, and both ask for it on every frame.
struct NetworkMapBuildCache {
    private var input: NetworkMapInput?
    private var layouts: [NetworkMapOrientation: NetworkMapLayout] = [:]
    private(set) var snapshot = NetworkMapSnapshot.build(from: NetworkMapInput(hubName: ""))

    /// Build the map again if `newInput` differs from the last one.
    /// - Returns: `true` when a new map was built.
    @discardableResult
    mutating func update(for newInput: NetworkMapInput) -> Bool {
        guard newInput != input else { return false }
        input = newInput
        snapshot = NetworkMapSnapshot.build(from: newInput)
        layouts.removeAll()
        return true
    }

    /// Layout of `snapshot`, computed once for each orientation.
    mutating func layout(_ orientation: NetworkMapOrientation) -> NetworkMapLayout {
        if let cached = layouts[orientation] { return cached }
        let layout = NetworkMapLayoutEngine.layout(snapshot: snapshot, orientation: orientation)
        layouts[orientation] = layout
        return layout
    }
}
