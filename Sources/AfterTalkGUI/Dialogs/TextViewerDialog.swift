// TextViewerDialog.swift
// AfterTalkGUI
//
// Enhanced Classic Mac content viewer — displays:
// - QuickDraw PICT v1/v2 files and standard raster images (PNG, JPEG, GIF, BMP, TIFF)
//   with dimensions, Fit / 100% zoom toggle, and Export PNG
// - SimpleText / TeachText styled documents ('TEXT' + 'styl' resource) with Styled / Plain toggle
// - Plain text files with MacRoman / UTF-8 encoding switcher and full-file loading

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import Utilities

@MainActor
struct TextViewerDialog: Screen {
    let session: BrowserSession
    var appState: AppState? = nil

    @UIBuilder var body: Void {
        if session.showTextViewer {
            let title = session.textViewerFileName.isEmpty ? "Viewer" : session.textViewerFileName
            let vpWidth = ImGui.GetMainViewport()?.pointee.Size.x ?? 1440
            let viewerPos = PlatformBridge.initialWindowPosition(for: .textViewer, viewportWidth: vpWidth)
            Window("\(title)###textviewer_\(session.id)",
                   open: session.$showTextViewer,
                   size: ImVec2(580, 440),
                   sizeCondition: .firstUseEver,
                   position: viewerPos,
                   positionCondition: .firstUseEver) { [self] in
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
        let formatPrefix = session.textViewerImageFormatLabel.isEmpty ? "" : "\(session.textViewerImageFormatLabel) · "
        Text("\(formatPrefix)\(w) x \(h) px")
            .alignTextToFramePadding()
        SameLine(spacing: 10)
        Caption("(\(Formatters.formatSize(session.textViewerTotalSize)))")
            .alignTextToFramePadding()
        SameLine(spacing: 14)
        Checkbox("Fit to Window", value: session.$textViewerImageFitToWindow)

        if !session.textViewerImageRGBA.isEmpty {
            SameLine(spacing: 10)
            Button("Export PNG...", size: ImVec2(110, 0)) { [self] in
                let session = self.session
                let stem = (session.textViewerFileName as NSString).deletingPathExtension
                let defaultName = "\(stem.isEmpty ? "picture" : stem).png"
                PlatformBridge.chooseSaveURLAsync(title: "Export Image as PNG", defaultName: defaultName) { url in
                    if let url {
                        session.exportContentViewerImagePNG(to: url)
                    }
                }
            }
        }

        Separator()

        let paneHeight = max(80, UI.usableContentRegionAvail.y)
        let scrollFlags: ImGuiWindowFlags = session.textViewerImageFitToWindow
            ? 0
            : ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)

        Child("##imagecontent", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
              windowFlags: scrollFlags) { [self] in
            ContentRegion { avail in
                let imgW = max(1, session.textViewerImageSize.x)
                let imgH = max(1, session.textViewerImageSize.y)
                let scale: Float
                if session.textViewerImageFitToWindow {
                    let maxW = max(32, avail.x - 16)
                    let maxH = max(32, avail.y - 16)
                    scale = min(1.0, min(maxW / imgW, maxH / imgH))
                } else {
                    scale = 1.0
                }
                let drawW = imgW * scale
                let drawH = imgH * scale
                let padX = max(8, (avail.x - drawW) / 2)
                let padY = max(8, (avail.y - drawH) / 2)
                SetCursorPos(ImVec2(padX, padY))
                Image(textureID: session.textViewerImageTextureID, size: ImVec2(drawW, drawH))
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    @UIBuilder private func renderTextView() -> Void {
        let styledDoc = session.textViewerStyledDocument

        if let doc = styledDoc {
            Checkbox("Styled View", value: session.$textViewerShowStyled)
            SameLine(spacing: 12)
            let fontsList = doc.uniqueFontNames.prefix(3).joined(separator: ", ")
            let fontSuffix = fontsList.isEmpty ? "" : " · \(fontsList)"
            Caption("SimpleText (\(doc.runs.count) runs\(fontSuffix))")
                .alignTextToFramePadding()
        } else {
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
        }

        if session.textViewerIsTruncated, let item = session.textViewerItem {
            SameLine(spacing: 10)
            Button("Load Full File", size: ImVec2(106, 0)) { [self] in
                session.openContentViewer(for: item, fullFile: true)
            }
        }

        if !session.textViewerContent.isEmpty {
            SameLine(spacing: 10)
            Button("Copy All", size: ImVec2(76, 0)) { [self] in
                PlatformBridge.copyToClipboard(session.textViewerContent)
            }
        }

        Separator()

        let paneHeight = max(80, UI.usableContentRegionAvail.y)
        Child("##textcontent", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
            if let doc = styledDoc, session.textViewerShowStyled {
                ContentRegion { avail in
                    StyledTextView(document: doc, availableWidth: avail.x)
                }
            } else if session.textViewerContent.isEmpty {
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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }
}
