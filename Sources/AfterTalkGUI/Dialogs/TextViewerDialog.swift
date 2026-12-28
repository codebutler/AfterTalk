// TextViewerDialog.swift
// AfterTalkGUI
//
// BrowserSession adapter around the unified Platinum QuickLookDialog.
// Preserves backward compatibility with FileBrowserScreen and existing QA hooks.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

@MainActor
struct TextViewerDialog: Screen {
    let session: BrowserSession
    var appState: AppState? = nil

    @UIBuilder var body: Void {
        let orderedItems = session.quickLookOrderedItems
        let orderedIDs = orderedItems.map(\.nodeID)
        let position = QuickLookSelectionStepper.position(
            orderedIDs: orderedIDs,
            currentID: session.quickLook.currentItem?.nodeID ?? session.selectedItem?.nodeID,
            mode: .clamp
        )

        QuickLookDialog(
            controller: session.quickLook,
            windowID: "###textviewer_\(session.id)",
            ownerWindowID: "###browser_\(session.id)",
            position: position,
            iconSource: .browserCache(session.iconCache),
            actions: QuickLookHostActions(
                onFocused: { [self] in
                    appState?._focusedWindow = .textViewer(session)
                },
                onStepSelection: { [self] delta in
                    session.stepQuickLookSelection(delta: delta)
                },
                onLoadFullFile: { [self] item in
                    session.openQuickLook(for: item, fullFile: true)
                },
                onOpenItem: { [self] item in
                    if item.isDirectory {
                        if let appState {
                            session.openFolderInNewWindow(item, appState: appState)
                        }
                    } else if let appState,
                              ClassicMacArchiveFormat.detect(
                                  filename: item.name,
                                  fileType: item.finderInfo?.fileType,
                                  creator: item.finderInfo?.creator
                              ) == .diskImage {
                        session.openDiskImageItem(item, appState: appState)
                    } else if item.resourceForkLength > 0 && (item.dataForkLength == 0 || !QuickLookClassifier.shouldProbeDataFork(
                        name: item.name,
                        isDirectory: item.isDirectory,
                        fileType: item.finderInfo?.fileType,
                        dataForkLength: item.dataForkLength
                    )) {
                        session.openResourceViewer(for: item)
                    } else {
                        session.openQuickLook(for: item, fullFile: true)
                    }
                },
                onOpenDiskImageVolume: { [self] volume, sourceName in
                    let srcLocation = session.serverName.isEmpty
                        ? session.hfsPath
                        : "\(session.serverName) — \(session.hfsPath)"
                    appState?.openDiskImage(volume: volume, sourceName: sourceName, sourceLocation: srcLocation)
                },
                onArchivePrimaryAction: { [self] item, format in
                    switch format {
                    case .diskImage:
                        if let appState {
                            session.openDiskImageItem(item, appState: appState)
                        }
                    case .stuffIt:
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Extract StuffIt Archive",
                                prompt: "Extract Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.extractStuffItItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.extractStuffItItem(item)
                        }
                    case .macZip:
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Unpack Mac .zip Into Folder",
                                prompt: "Unpack Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.unpackMacZipItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.unpackMacZipItem(item)
                        }
                    case .macBinary, .binHex:
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Decode Archive Into Folder",
                                prompt: "Decode Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.decodeArchiveItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.decodeArchiveItem(item)
                        }
                    }
                },
                onViewResources: { [self] item in
                    session.openResourceViewer(for: item)
                },
                onDownloadOrExtract: { [self] item in
                    let session = self.session
                    if item.isDirectory {
                        PlatformBridge.chooseExportDirectoryAsync(
                            title: "Download Folder",
                            prompt: "Download Here"
                        ) { dirURL in
                            if let dirURL {
                                session.downloadItems([item], to: dirURL)
                            }
                        }
                    } else {
                        PlatformBridge.chooseSaveURLAsync(title: "Download File", defaultName: item.name) { url in
                            if let url {
                                session.downloadItem(item, to: url)
                            }
                        }
                    }
                },
                downloadButtonTitle: "Download...",
                onGetInfo: { [self] item in
                    appState?.openGetInfo(item: item, session: session)
                },
                canExtractArchive: !session.isTransferring,
                archivePrimaryActionLabel: { format in
                    switch format {
                    case .diskImage: return "Open in Browser"
                    case .stuffIt: return "Extract StuffIt..."
                    case .macZip: return "Unpack Mac .zip..."
                    case .macBinary, .binHex: return "Decode Archive..."
                    }
                }
            )
        )
    }
}
