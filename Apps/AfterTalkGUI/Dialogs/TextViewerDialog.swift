// TextViewerDialog.swift
// AfterTalkGUI
//
// Enhanced content viewer — displays text files (with MacRoman / UTF-8 encoding
// switcher and full-file loading) and inline image previews (PNG, JPEG, GIF, BMP, TIFF).

import AppKit
import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct TextViewerDialog: Screen {
    let session: BrowserSession
    var appState: AppState? = nil

    @UIBuilder var body: Void {
        if session.showTextViewer {
            let title = session.textViewerFileName.isEmpty ? "Viewer" : session.textViewerFileName
            SetNextWindowSize(ImVec2(540, 420))
                .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
            Window("\(title)###textviewer_\(session.id)",
                   open: session.$showTextViewer) { [self] in
                OnWindowFocused { [self] in
                    appState?._focusedWindow = .textViewer(session)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.closeContentViewer()
                }

                if session.textViewerIsLoading {
                    Spacing()
                    Caption("Loading \(title)...")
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
            Caption("(\(Formatters.formatSize(session.textViewerTotalSize)))")
        }
        Separator()

        let paneHeight = max(80, UI.contentRegionAvail.y - PlatinumForm.resizableBottomGutter)
        Child("##imagecontent", size: ImVec2(-1, paneHeight),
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
        Text("Encoding:").alignTextToFramePadding()
        SameLine(spacing: 8)
        let prevEnc = session.textViewerEncoding
        Combo("##encoding", currentItem: session.$textViewerEncoding,
              items: ["Auto", "MacRoman", "UTF-8"])
            .itemWidth(110)
        let _ = {
            if session.textViewerEncoding != prevEnc {
                session.decodeTextViewerContent()
            }
        }()

        SameLine(spacing: 10)
        Caption(Formatters.formatSize(session.textViewerTotalSize)).alignTextToFramePadding()

        if session.textViewerIsTruncated, let item = session.textViewerItem {
            SameLine(spacing: 10)
            Button("Load Full File", size: ImVec2(106, 0)) { [self] in
                session.openContentViewer(for: item, fullFile: true)
            }
        }

        if !session.textViewerContent.isEmpty {
            SameLine(spacing: 10)
            Button("Copy All", size: ImVec2(76, 0)) { [self] in
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(session.textViewerContent, forType: .string)
            }
        }

        Separator()

        let paneHeight = max(80, UI.contentRegionAvail.y - PlatinumForm.resizableBottomGutter)
        Child("##textcontent", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
            if session.textViewerContent.isEmpty {
                Caption("Empty file.")
            } else {
                MonospaceScope {
                    TextWrapped(session.textViewerContent)
                }
            }
            if session.textViewerIsTruncated {
                Spacing()
                Caption("Showing first \(Formatters.formatSize(Int64(session.textViewerRawData.count))) of \(Formatters.formatSize(session.textViewerTotalSize)).")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }
}
