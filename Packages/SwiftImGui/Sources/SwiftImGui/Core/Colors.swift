import CImGui

/// Packs a color for the draw-list functions.
public func IM_COL32(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 0xFF) -> ImU32 {
    ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(a) << 24)
}

extension UI {
    /// Mixes `tint` into `base` (`factor` 0 is all `base`, 1 is all `tint`) as an opaque packed color.
    public static func blendedU32(
        base: (Float, Float, Float),
        tint: (Float, Float, Float),
        factor: Float
    ) -> ImU32 {
        let t = min(max(factor, 0), 1)
        func channel(_ from: Float, _ to: Float) -> UInt8 {
            UInt8(min(255, max(0, ((from * (1 - t) + to * t) * 255).rounded())))
        }
        return IM_COL32(channel(base.0, tint.0), channel(base.1, tint.1), channel(base.2, tint.2))
    }
}
