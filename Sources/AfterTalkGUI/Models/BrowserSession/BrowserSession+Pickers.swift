import Foundation
import AFPProtocol
import ClassicMacArchives

/// Commands that first ask for a file or folder on this computer.
/// The menu bar, the context menus and Quick Look all call these.
extension BrowserSession {
    func askWhereToDownload(_ items: [AFPFileInfo]) {
        if items.count == 1, let file = items.first, !file.isDirectory {
            // A browser download is one stream of bytes, so a file with a resource fork is saved as
            // MacBinary, which keeps both forks and the Finder information.
            if PlatformCapabilities.isBrowserHosted, file.resourceForkLength > 0 {
                askWhereToExportMacBinary(file)
                return
            }
            PlatformBridge.chooseSaveURLAsync(title: "Download File", defaultName: file.name) { url in
                if let url { self.downloadItem(file, to: url) }
            }
        } else if !items.isEmpty {
            chooseFolder(title: "Download Items", prompt: "Download Here") { self.downloadItems(items, to: $0) }
        }
    }

    func askWhereToExportMacBinary(_ item: AFPFileInfo) {
        guard !item.isDirectory else { return }
        PlatformBridge.chooseSaveURLAsync(title: "Export as MacBinary", defaultName: "\(item.name).bin") { url in
            if let url { self.exportAsMacBinary(item, to: url) }
        }
    }

    func askWhatToUpload(autoDecodeArchives: Bool) {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Upload Files",
            prompt: "Upload",
            canChooseFiles: true,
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
            if let appState { openDiskImageItem(item, appState: appState) }
        case .stuffIt:
            unpackHereOrIntoFolder(title: "Extract StuffIt Archive", prompt: "Extract Here") {
                self.extractStuffItItem(item, toLocalDirectory: $0)
            }
        case .macZip:
            unpackHereOrIntoFolder(title: "Unpack Mac .zip Into Folder", prompt: "Unpack Here") {
                self.unpackMacZipItem(item, toLocalDirectory: $0)
            }
        case .macBinary, .binHex:
            unpackHereOrIntoFolder(title: "Decode Archive Into Folder", prompt: "Decode Here") {
                self.decodeArchiveItem(item, toLocalDirectory: $0)
            }
        }
    }

    func unpackAllLayers(of item: AFPFileInfo) {
        unpackHereOrIntoFolder(title: "Unpack All Archive Layers", prompt: "Unpack Here") {
            self.unpackAllLayersRemoteItem(item, toLocalDirectory: $0)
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
