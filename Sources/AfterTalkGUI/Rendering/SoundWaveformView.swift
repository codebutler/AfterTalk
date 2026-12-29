// SoundWaveformView.swift
// AfterTalkGUI
//
// Reusable Mac OS 9 Platinum recessed beveled waveform Canvas used by
// ResourceViewerDialog and QuickLookDialog for Classic Mac 'snd ' playback.

import SwiftImGui
import CImGui

/// Classic Mac OS 9 Platinum recessed beveled waveform well with live playback playhead.
@MainActor
struct SoundWaveformView: UIComponent {
    let peaks: [(min: Float, max: Float)]
    let width: Float
    let height: Float
    let isPlaying: Bool
    let progress: Float

    init(
        peaks: [(min: Float, max: Float)],
        width: Float,
        height: Float = 96,
        isPlaying: Bool,
        progress: Float
    ) {
        self.peaks = peaks
        self.width = width
        self.height = height
        self.isPlaying = isPlaying
        self.progress = progress
    }

    @UIBuilder var body: Void {
        let waveW = max(160, width)
        let waveH = max(48, height)
        let highlightCol = UI.platinumHighlightU32()
        let wellBgCol = UI.platinumDocumentBgU32
        let bevelShadowCol = UI.platinumRecessedBevelShadowU32
        let bevelHighlightCol = UI.platinumRecessedBevelHighlightU32
        let innerFrameCol = UI.platinumRecessedBorderU32
        let baselineCol = UI.platinumHairlineRuleU32
        let playheadCol = UI.colorU32(UI.platinumErrorTextColor)

        Canvas(width: waveW, height: waveH) { dl, rect in
            let p0 = ImVec2(rect.minX, rect.minY)
            let p1 = ImVec2(rect.maxX, rect.maxY)

            // Authentic Mac OS 9 Platinum recessed beveled well (adapts to Light & Dark Platinum)
            dl.pointee.AddRectFilled(p0, p1, wellBgCol, 0, 0)
            dl.pointee.AddLine(ImVec2(rect.minX, rect.minY), ImVec2(rect.maxX - 1, rect.minY), bevelShadowCol, 1.0)
            dl.pointee.AddLine(ImVec2(rect.minX, rect.minY), ImVec2(rect.minX, rect.maxY - 1), bevelShadowCol, 1.0)
            dl.pointee.AddLine(ImVec2(rect.minX, rect.maxY - 1), ImVec2(rect.maxX, rect.maxY - 1), bevelHighlightCol, 1.0)
            dl.pointee.AddLine(ImVec2(rect.maxX - 1, rect.minY), ImVec2(rect.maxX - 1, rect.maxY), bevelHighlightCol, 1.0)
            dl.pointee.AddRect(
                ImVec2(rect.minX + 1, rect.minY + 1),
                ImVec2(rect.maxX - 1, rect.maxY - 1),
                innerFrameCol, 0, 0, 1.0
            )

            // Center zero-amplitude baseline
            let midY = rect.minY + rect.size.y * 0.5
            dl.pointee.AddLine(
                ImVec2(rect.minX + 4, midY),
                ImVec2(rect.maxX - 4, midY),
                baselineCol, 1.0
            )

            // Waveform vertical bars
            if !peaks.isEmpty {
                let innerLeft = rect.minX + 6
                let innerW = max(1, rect.size.x - 12)
                let halfH = max(4, (rect.size.y - 12) * 0.5)
                let step = innerW / Float(peaks.count)
                let barW = max(1.0, step - 0.5)

                for (i, peak) in peaks.enumerated() {
                    let x = innerLeft + Float(i) * step
                    let topY = midY - max(-1, min(1, peak.max)) * halfH
                    let botY = midY - max(-1, min(1, peak.min)) * halfH
                    let yMin = min(topY, botY)
                    let yMax = max(max(topY, botY), yMin + 1.0)
                    dl.pointee.AddRectFilled(
                        ImVec2(x, yMin),
                        ImVec2(x + barW, yMax),
                        highlightCol, 0, 0
                    )
                }
            }

            // Live playback playhead indicator
            if isPlaying {
                let headX = rect.minX + 6 + max(0, min(1, progress)) * max(1, rect.size.x - 12)
                dl.pointee.AddLine(
                    ImVec2(headX, rect.minY + 2),
                    ImVec2(headX, rect.maxY - 2),
                    playheadCol, 2.0
                )
            }
        }
    }

    func render() {
        body
    }
}
