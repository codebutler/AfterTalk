import Foundation
import AFPProtocol
import ClassicMacArchives

/// Commands that first ask for a file or folder on this computer.
/// The menu bar, the context menus and Quick Look all call these.
extension BrowserSession {
    enum DownloadFormat: Equatable {
        case file, macBinary, macZip, folder
    }

    /// How to save `items`. A browser download is one stream of bytes without a place for the resource
    /// fork and Finder information, so there one file with a resource fork is saved as MacBinary, and
    /// folders or several files as one Mac .zip.
    nonisolated static func downloadFormat(for items: [AFPFileInfo], inBrowser: Bool) -> DownloadFormat {
        guard items.count == 1, !items[0].isDirectory else { return inBrowser ? .macZip : .folder }
        return inBrowser && items[0].resourceForkLength > 0 ? .macBinary : .file
    }

    func askWhereToDownload(_ items: [AFPFileInfo]) {
        guard let first = items.first else { return }
        switch Self.downloadFormat(for: items, inBrowser: PlatformCapabilities.isBrowserHosted) {
        case .file:
            PlatformBridge.chooseSaveURLAsync(title: "Download File", defaultName: first.name) { url in
                if let url { self.downloadItem(first, to: url) }
            }
        case .macBinary:
            askWhereToExportMacBinary(first)
        case .macZip:
            askWhereToExportMacZip(items)
        case .folder:
            chooseFolder(title: "Download Items", prompt: "Download Here") { self.downloadItems(items, to: $0) }
        }
    }

    func askWhereToExportMacZip(_ items: [AFPFileInfo]) {
        let base = items.count == 1 ? items[0].name : (windowTitle.isEmpty ? "Archive" : windowTitle)
        PlatformBridge.chooseSaveURLAsync(title: "Export as Mac .zip", defaultName: "\(base).zip") { url in
            if let url { self.exportAsMacZip(items, to: url) }
        }
    }

    func askWhereToExportMacBinary(_ item: AFPFileInfo) {
        guard !item.isDirectory else { return }
        PlatformBridge.chooseSaveURLAsync(title: "Export as MacBinary", defaultName: "\(item.name).bin") { url in
            if let url { self.exportAsMacBinary(item, to: url) }
        }
    }

    /// - Parameter folders: Choose folders only. Without it, files and folders can be chosen, except on Linux:
    ///   its file panel shows one kind at a time.
    func askWhatToUpload(folders: Bool = false, autoDecodeArchives: Bool) {
        PlatformBridge.chooseOpenURLsAsync(
            title: folders ? "Upload Folders" : "Upload Files",
            prompt: "Upload",
            canChooseFiles: !folders,
            canChooseDirectories: true,
            allowsMultipleSelection: true
        ) { urls in
            if !urls.isEmpty { self.uploadURLs(urls, autoDecodeArchives: autoDecodeArchives) }
        }
    }

    func askWhatToUnpackHere() {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Unpack Local Classic Mac Archive",
            prompt: "Unpack Here",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        ) { urls in
            if let url = urls.first { self.unpackLocalArchive(at: url) }
        }
    }

    /// Unpacks an archive next to itself, or into a folder on this computer when the volume is read-only.
    /// A disk image is opened in a window instead.
    func openArchive(_ item: AFPFileInfo, format: ClassicMacArchiveFormat, appState: AppState?) {
        switch format {
        case .diskImage:
            if let appState { openDiskImages([item], appState: appState) }
        case .stuffIt:
            unpackHereOrIntoFolder(title: "Unpack StuffIt Archive", prompt: "Unpack Here") {
                self.unpackRemoteItem(item, allLayers: false, toLocalDirectory: $0)
            }
        case .macZip:
            unpackHereOrIntoFolder(title: "Unpack Mac .zip Into Folder", prompt: "Unpack Here") {
                self.unpackRemoteItem(item, allLayers: false, toLocalDirectory: $0)
            }
        case .macBinary, .binHex:
            unpackHereOrIntoFolder(title: "Unpack Archive Into Folder", prompt: "Unpack Here") {
                self.decodeArchiveItem(item, toLocalDirectory: $0)
            }
        }
    }

    func unpackAllLayers(of item: AFPFileInfo) {
        unpackHereOrIntoFolder(title: "Unpack All Archive Layers", prompt: "Unpack Here") {
            self.unpackRemoteItem(item, allLayers: true, toLocalDirectory: $0)
        }
    }

    private func unpackHereOrIntoFolder(
        title: String,
        prompt: String,
        unpack: @escaping @MainActor (URL?) -> Void
    ) {
        if isReadOnly {
            chooseFolder(title: title, prompt: prompt, then: unpack)
        } else {
            unpack(nil)
        }
    }

    private func chooseFolder(title: String, prompt: String, then action: @escaping @MainActor (URL) -> Void) {
        PlatformBridge.chooseExportDirectoryAsync(title: title, prompt: prompt) { url in
            if let url { action(url) }
        }
    }
}
