// TextViewerDialog.swift
// AfterTalkGUI
//
// Enhanced content viewer — displays text files (with MacRoman / UTF-8 encoding
// switcher and full-file loading) and inline image previews (PNG, JPEG, GIF, BMP, TIFF).

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct TextViewerDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if session.showTextViewer {
            let title = session.textViewerFileName.isEmpty ? "Viewer" : session.textViewerFileName
            SetNextWindowSize(ImVec2(540, 420))
                .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
            Window("\(title)###textviewer_\(session.id)",
                   open: session.$showTextViewer,
                   flags: ImGuiWindowFlags(ImGuiWindowFlags_NoCollapse.rawValue)) { [self] in
                if session.textViewerIsLoading {
                    Spacing()
                    TextDisabled("Loading \(title)...")
                    ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
                } else if session.textViewerImageTextureID != ImTextureID_Invalid {
                    renderImageView()
                } else {
                    renderTextView()
                }
            }
        } else if session.textViewerImageTextureID != ImTextureID_Invalid {
            let _ = { session.closeContentViewer() }()
        }
    }

    @UIBuilder private func renderImageView() -> Void {
        let w = Int(session.textViewerImageSize.x)
        let h = Int(session.textViewerImageSize.y)
        HStack(spacing: 12) {
            Text("\(w) x \(h) px")
            TextDisabled("(\(Formatters.formatSize(session.textViewerTotalSize)))")
        }
        Separator()

        Child("##imagecontent", size: ImVec2(-1, max(80, UI.contentRegionAvail.y - 16)),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
            ContentRegion { avail in
                let imgW = max(1, session.textViewerImageSize.x)
                let imgH = max(1, session.textViewerImageSize.y)
                let maxW = max(32, avail.x - 16)
                let maxH = max(32, avail.y - 16)
                let scale = min(1.0, min(maxW / imgW, maxH / imgH))
                let drawW = imgW * scale
                let drawH = imgH * scale
                let padX = max(8, (avail.x - drawW) / 2)
                let padY = max(8, (avail.y - drawH) / 2)
                SetCursorPos(ImVec2(padX, padY))
                Image(textureID: session.textViewerImageTextureID, size: ImVec2(drawW, drawH))
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    @UIBuilder private func renderTextView() -> Void {
        HStack(spacing: 8) {
            Text("Encoding:")
            let prevEnc = session.textViewerEncoding
            Combo("##encoding", currentItem: session.$textViewerEncoding,
                  items: ["Auto", "MacRoman", "UTF-8"])
                .itemWidth(110)
            let _ = {
                if session.textViewerEncoding != prevEnc {
                    session.decodeTextViewerContent()
                }
            }()

            TextDisabled(Formatters.formatSize(session.textViewerTotalSize))

            if session.textViewerIsTruncated, let item = session.textViewerItem {
                SmallButton("Load Full File") { [self] in
                    session.openContentViewer(for: item, fullFile: true)
                }
            }
        }
        Separator()

        Child("##textcontent", size: ImVec2(-1, max(80, UI.contentRegionAvail.y - 16)),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            TextWrapped(session.textViewerContent)
            if session.textViewerIsTruncated {
                Spacing()
                TextDisabled("... showing first \(Formatters.formatSize(Int64(session.textViewerRawData.count))) of \(Formatters.formatSize(session.textViewerTotalSize)) ...")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }
}
