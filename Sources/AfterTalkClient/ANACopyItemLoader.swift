// ANACopyItemLoader.swift
// AfterTalkClient
//
// Reads local files and folders for Network Assistant's "Copy Items".

public import AppleNetworkAssistant
import ClassicMacArchives
import Foundation
import ClassicMacFormats
import Utilities

/// Reads a local file or folder with its Mac resource fork, to copy it with Network Assistant.
///
/// Shared loader converting a local file, directory, AppleDouble sidecar (`._*`),
/// MacBinary I/II/III (`.bin`), or BinHex 4.0 (`.hqx`) into a dual-fork `ANACopyItem`
/// ready for `ANASession.copyItem(_:)`. Shared by CLI, GUI, and MCP frontends.
public enum ANACopyItemLoader {

    /// Load a local filesystem path into an `ANACopyItem`, automatically unwrapping
    /// MacBinary (`.bin`) and BinHex 4.0 (`.hqx`) files when `unwrapArchives` is `true`,
    /// and preserving native macOS resource forks (`..namedfork/rsrc`), FinderInfo xattrs,
    /// and AppleDouble (`._*`) sidecars.
    ///
    /// - Parameter mayRead: See ``ANACopyItem/load(fromLocalPath:overrideName:overrideType:overrideCreator:mayRead:)``.
    public static func load(
        fromLocalPath path: String,
        overrideName: String? = nil,
        overrideType: String? = nil,
        overrideCreator: String? = nil,
        unwrapArchives: Bool = true,
        mayRead: (_ path: String) -> Bool = { _ in true }
    ) throws -> ANACopyItem {
        let expandedPath = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expandedPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ANAClientError.transportError("Local path does not exist: \(path)")
        }
        var isDirectory: ObjCBool = false
        _ = unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)

        let type4CC = overrideType.flatMap { $0.isEmpty ? nil : ANACopyItem.fourCC($0) }
        let creator4CC = overrideCreator.flatMap { $0.isEmpty ? nil : ANACopyItem.fourCC($0) }

        if !isDirectory.boolValue && unwrapArchives,
           let raw = try? Data(contentsOf: url) {
            if BinHex4.isBinHex(raw), let decoded = try? BinHex4.decode(raw) {
                return fromClassicMacFile(
                    decoded,
                    overrideName: overrideName,
                    overrideType: type4CC,
                    overrideCreator: creator4CC
                )
            }
            if MacBinary.detectVersion(raw) != nil, let decoded = try? MacBinary.decode(raw) {
                return fromClassicMacFile(
                    decoded,
                    overrideName: overrideName,
                    overrideType: type4CC,
                    overrideCreator: creator4CC
                )
            }
        }

        return try ANACopyItem.load(
            fromLocalPath: url.path,
            overrideName: overrideName,
            overrideType: type4CC,
            overrideCreator: creator4CC,
            mayRead: mayRead
        )
    }

    private static func fromClassicMacFile(
        _ file: ClassicMacFile,
        overrideName: String?,
        overrideType: UInt32?,
        overrideCreator: UInt32?
    ) -> ANACopyItem {
        let fi = file.finderInfo
        let fxInfo: Data = (fi.data.count >= 32)
            ? Data(fi.data[16..<32])
            : Data(repeating: 0, count: 16)
        return ANACopyItem(
            name: (overrideName?.isEmpty == false) ? overrideName! : file.filename,
            dataFork: file.dataFork,
            resourceFork: file.resourceFork,
            fileType: overrideType ?? file.fileType.value,
            creator: overrideCreator ?? file.creator.value,
            finderFlags: file.finderFlags.rawValue,
            extendedFinderInfo: fxInfo,
            creationDateMac: file.creationDate.map { ANACopyItem.macTimestamp(from: $0) }
                ?? ANACopyItem.currentMacTimestamp(),
            modificationDateMac: file.modificationDate.map { ANACopyItem.macTimestamp(from: $0) }
                ?? ANACopyItem.currentMacTimestamp(),
            isLocked: file.isProtected
        )
    }
}
