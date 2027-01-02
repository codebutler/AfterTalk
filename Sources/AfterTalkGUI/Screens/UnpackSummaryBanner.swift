// UnpackSummaryBanner.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum completion alert modal shown after a local or
// remote multi-layer Classic Mac archive unpack finishes.

import Foundation
import SwiftImGui
import CImGui

/// Says that an archive was unpacked, with any warnings.
@MainActor
struct UnpackSummaryBanner: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if let notice = session.unpackSummary {
            AlertWindow(
                title: "Unpack Complete",
                windowID: "###unpack_complete_\(session.id)",
                alert: Alert(
                    icon: notice.warnings.isEmpty ? .picture(SystemIconTextures.shared.folder32) : .caution,
                    message: "Unpacked \(notice.sourceName)",
                    detail: Self.detail(for: notice),
                    dismiss: { [self] in session.unpackSummary = nil }
                )
            )
        }
    }

    static func detail(for notice: UnpackSummaryNotice) -> String {
        let summary = summarySentence(for: notice)
        guard !notice.warnings.isEmpty else { return summary }
        let visibleWarnings = notice.warnings.prefix(3)
        let extraCount = notice.warnings.count - visibleWarnings.count
        let suffix = extraCount > 0 ? " (and \(extraCount) more)" : ""
        let notesPrefix = notice.warnings.count == 1 ? "Note: " : "Notes: "
        return summary + "\n\n" + notesPrefix + visibleWarnings.joined(separator: "; ") + suffix
    }

    static func summarySentence(for notice: UnpackSummaryNotice) -> String {
        let filePart: String? = {
            guard notice.filesWritten > 0 else { return nil }
            return notice.filesWritten == 1 ? "1 file" : "\(notice.filesWritten) files"
        }()
        let dirPart: String? = {
            guard notice.directoriesCreated > 0 else { return nil }
            return notice.directoriesCreated == 1 ? "1 folder" : "\(notice.directoriesCreated) folders"
        }()
        let sizePart = Formatters.formatSize(notice.totalBytes)

        let counts: String
        switch (filePart, dirPart) {
        case let (f?, d?):
            counts = "Extracted \(f) and \(d) (\(sizePart))"
        case let (f?, nil):
            counts = "Extracted \(f) (\(sizePart))"
        case let (nil, d?):
            counts = "Extracted \(d) (\(sizePart))"
        case (nil, nil):
            counts = "Archive unpacked (\(sizePart))"
        }

        let trimmedChain = notice.layerChain.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedChain.isEmpty {
            return "\(counts)."
        }
        return "\(counts) via \(trimmedChain)."
    }
}
