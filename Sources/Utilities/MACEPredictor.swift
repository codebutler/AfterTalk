// MACEPredictor.swift
// Utilities
//
// One channel of Macintosh Audio Compression and Expansion (MACE) 3:1 and 6:1.

/// Decoder state of one MACE channel. It carries over from packet to packet.
///
/// The sound resource decoder and the Network Assistant audio stream both use it. The stream's
/// encoder tries each code on a copy of the state, and keeps the copy that came closest.
///
/// Reference: Apple MACE 3:1 / 6:1 algorithm (*Inside Macintosh: Sound*, Chapter 2 "MACE";
/// public reference behavior in FFmpeg `libavcodec/mace.c`;
/// `docs/reverse-engineering/10-utilities-dcmp-media.md`).
public struct MACEPredictor: Sendable, Equatable {
    /// Adaptive quantization table index (`0...0x7FF`; `(index & 0x7F0) >> 4` selects row `0...127`).
    private var index: Int = 0
    /// Adaptive pole-filter scaling factor (used by MACE 6:1).
    private var factor: Int = 0
    /// Two-samples-ago history value for MACE 6:1 1-to-2 interpolation.
    private var prev2: Int = 0
    /// Previous reconstructed sample for MACE 6:1 interpolation and sign adaptation.
    public private(set) var previous: Int = 0
    /// Integrated recursive feedback level.
    private var level: Int = 0

    /// Start from silence.
    public init() {}

    /// MACE 3-bit code index adaptation delta table (`MACEtab1`, symmetric around midpoint).
    private static let maceTab1: [Int] = [-13, 8, 76, 222, 222, 76, 8, -13]
    /// MACE 2-bit code index adaptation delta table (`MACEtab3`, symmetric around midpoint).
    private static let maceTab3: [Int] = [-18, 140, 140, -18]

    /// 128-row MACE 3-bit dequantization step table (`MACEtab2`, 4 positive magnitudes per row;
    /// each 16-row octave doubles the previous octave, saturated at `Int16.max`).
    private static let maceTab2: [[Int]] = {
        let base: [[Int]] = [
            [37, 116, 206, 330], [39, 121, 216, 346], [41, 127, 225, 361], [42, 132, 235, 377],
            [44, 137, 245, 392], [46, 144, 255, 409], [48, 150, 265, 425], [50, 156, 276, 442],
            [52, 163, 287, 460], [54, 169, 298, 478], [56, 176, 310, 497], [59, 183, 323, 517],
            [61, 190, 336, 538], [64, 198, 350, 560], [67, 206, 364, 583], [70, 215, 379, 607],
        ]
        var rows = base
        rows.reserveCapacity(128)
        for r in 16..<128 {
            let prev = rows[r - 16]
            rows.append(prev.map { min(32767, $0 * 2) })
        }
        return rows
    }()

    /// 128-row MACE 2-bit dequantization step table (`MACEtab4`, 2 positive magnitudes per row).
    private static let maceTab4: [[Int]] = {
        let base: [[Int]] = [
            [64, 216], [67, 226], [70, 237], [73, 248],
            [77, 260], [80, 273], [84, 286], [88, 300],
            [93, 315], [97, 331], [102, 347], [107, 365],
            [113, 384], [118, 403], [124, 424], [131, 446],
        ]
        var rows = base
        rows.reserveCapacity(128)
        for r in 16..<128 {
            let prev = rows[r - 16]
            rows.append(prev.map { min(32767, $0 * 2) })
        }
        return rows
    }()

    /// Clips an accumulated MACE sample matching Apple's original binary decoder quirk
    /// (clamping `< -32768` to `-32767` rather than `-32768`).
    private static func clip(_ n: Int) -> Int {
        if n > 32767 { return 32767 }
        if n < -32768 { return -32767 }
        return n
    }

    /// Replicates the high byte into the low byte (`QT_8S_2_16S`) so 8-bit MACE output spans
    /// the full signed 16-bit PCM range cleanly.
    private static func qt8To16(_ x: Int) -> Int16 {
        let clamped = max(-32768, min(32767, x))
        let u = UInt16(bitPattern: Int16(clamped))
        let replicated = (u & 0xFF00) | ((u >> 8) & 0x00FF)
        return Int16(bitPattern: replicated)
    }

    /// Looks up the signed quantization delta for `val` using table symmetry and adapts
    /// `index` with a leaky decay term (`index >> 5`).
    private mutating func dequantize(_ val: Int, is2Bit: Bool) -> Int {
        let row = (index & 0x7F0) >> 4
        let stride = is2Bit ? 2 : 4
        let table = is2Bit ? Self.maceTab4 : Self.maceTab2
        let stepTable = is2Bit ? Self.maceTab3 : Self.maceTab1

        // Lower half of codes maps to positive magnitudes; upper half mirrors negatively via (-1 - mag).
        let current: Int
        if val < stride {
            current = table[row][val]
        } else {
            current = -1 - table[row][2 * stride - val - 1]
        }

        index += stepTable[val] - (index >> 5)
        if index < 0 { index = 0 }
        if index > 0x7FF { index = 0x7FF }
        return current
    }

    /// Decodes a single MACE 3:1 code into one 16-bit PCM sample using a fixed 7/8 leaky integrator.
    public mutating func decode3(_ val: Int, is2Bit: Bool) -> Int16 {
        var current = dequantize(val, is2Bit: is2Bit)
        current = Self.clip(current + level)
        // First-order leaky integrator: level = current * 7/8.
        level = current - (current >> 3)
        return Self.qt8To16(current)
    }

    /// Decodes a single MACE 6:1 code into two interpolated 16-bit PCM samples using adaptive
    /// sign-correlation gain (`factor`) and 3-tap quadratic/linear interpolation.
    public mutating func decode6(_ val: Int, is2Bit: Bool) -> (Int16, Int16) {
        var current = dequantize(val, is2Bit: is2Bit)
        // Increase adaptation factor when successive deltas share sign; decrease on sign flip.
        if (previous ^ current) >= 0 {
            factor = min(factor + 506, 32767)
        } else {
            if factor - 314 < -32768 {
                factor = -32767
            } else {
                factor -= 314
            }
        }
        current = Self.clip(current + level)
        level = (current * factor) >> 15
        current >>= 1

        // Synthesize two output samples from (prev2, previous, current).
        let out0 = Self.qt8To16(previous + prev2 - ((prev2 - current) >> 2))
        let out1 = Self.qt8To16(previous + current + ((prev2 - current) >> 2))
        prev2 = previous
        previous = current
        return (out0, out1)
    }
}
