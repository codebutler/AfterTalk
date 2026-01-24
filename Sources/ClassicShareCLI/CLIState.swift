// CLIState.swift
// ClassicShareCLI
//
// Session state management for AFP CLI client

import Foundation
import AFPProtocol
import Shared
import Utilities
import AppleTalkCore

/// Manages the state of an AFP CLI session
final class CLIState: @unchecked Sendable {
    private let client: AFPClient
    private var volumeID: UInt16?
    private(set) var volumeName: String = ""
    private var currentDirectoryID: UInt32 = 2  // Root directory
    private var pathComponents: [String] = []

    /// Whether the session is in read-only mode
    let readOnly: Bool

    // Cache for tab completion
    private var cachedContents: [AFPFileInfo] = []
    private var cacheDirectoryID: UInt32 = 0

    init(host: String, port: UInt16, readOnly: Bool = false) {
        self.client = AFPClient(host: host, port: port)
        self.readOnly = readOnly
    }

    init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8, readOnly: Bool = false) {
        self.client = AFPClient(appleTalkInterface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode)
        self.readOnly = readOnly
    }

    init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8, mode: AppleTalkMode, receiveInterface: String?, readOnly: Bool = false) {
        let factory: @Sendable () throws -> AppleTalkDatagramIO = {
            switch mode {
            case .local:
                return LocalAppleTalkService()
            case .xpc:
                return try createCLIXPCHelperClient()
            }
        }
        let interfaceSpec = (mode == .local && receiveInterface != nil)
            ? "\(appleTalkInterface),\(receiveInterface!)"
            : appleTalkInterface
        self.client = AFPClient(appleTalkInterface: interfaceSpec, serverSLS: serverSLS, localNode: localNode, ioFactory: factory)
        self.readOnly = readOnly
    }

    init(
        appleTalkInterface: String,
        serverSLS: AppleTalkAddress,
        localNode: UInt8,
        ioFactory: @escaping @Sendable () throws -> AppleTalkDatagramIO,
        readOnly: Bool = false
    ) {
        self.client = AFPClient(appleTalkInterface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode, ioFactory: ioFactory)
        self.readOnly = readOnly
    }

    var serverName: String {
        get async { await client.serverName }
    }

    var currentPath: String {
        if pathComponents.isEmpty {
            return "/\(volumeName)"
        }
        return "/\(volumeName)/\(pathComponents.joined(separator: "/"))"
    }

    // MARK: - Connection

    func connect() async throws {
        try await client.connect()
        if readOnly {
            await client.setReadOnly(true)
        }
    }

    func disconnect() async {
        await client.disconnect()
    }

    func loginGuest() async throws {
        try await client.loginGuest()
    }

    func login(username: String, password: String) async throws {
        try await client.login(username: username, password: password)
    }

    // MARK: - Volumes

    func getVolumes() async throws -> [(name: String, hasPassword: Bool)] {
        try await client.getVolumes()
    }

    func openVolume(_ name: String, password: String? = nil) async throws {
        let id = try await client.openVolume(name: name, password: password)
        volumeID = id
        volumeName = name
        currentDirectoryID = 2  // Root
        pathComponents = []
    }

    func getVolumeStats() async throws -> AFPVolumeInfo {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }
        return try await client.getVolumeParams(volID)
    }

    // MARK: - Navigation

    func changeDirectory(_ path: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        if path == "/" {
            // Go to volume root
            currentDirectoryID = 2
            pathComponents = []
            return
        }

        if path == ".." {
            // Go up one level
            if pathComponents.isEmpty {
                return  // Already at root
            }

            pathComponents.removeLast()

            if pathComponents.isEmpty {
                // Going back to volume root
                currentDirectoryID = 2
            } else {
                // Navigate from root to get parent directory ID
                var dirID: UInt32 = 2
                for component in pathComponents {
                    let info = try await client.getFileDirParams(
                        volumeID: volID,
                        directoryID: dirID,
                        path: component
                    )
                    dirID = info.nodeID
                }
                currentDirectoryID = dirID
            }
            return
        }

        // Split path into components
        let components: [String]
        var startDirID: UInt32
        var startComponents: [String]

        if path.hasPrefix("/") {
            // Absolute path (relative to volume root)
            components = path.dropFirst().split(separator: "/").map(String.init)
            startDirID = 2
            startComponents = []
        } else {
            // Relative path
            components = path.split(separator: "/").map(String.init)
            startDirID = currentDirectoryID
            startComponents = pathComponents
        }

        // Navigate one component at a time
        var dirID = startDirID
        var builtComponents = startComponents

        for component in components {
            let info = try await client.getFileDirParams(
                volumeID: volID,
                directoryID: dirID,
                path: component
            )

            guard info.isDirectory else {
                throw CLIError.notADirectory(component)
            }

            dirID = info.nodeID
            builtComponents.append(component)
        }

        currentDirectoryID = dirID
        pathComponents = builtComponents
    }

    // MARK: - Directory Listing

    func listDirectory(path: String? = nil) async throws -> [AFPFileInfo] {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        let dirID: UInt32
        if let path = path {
            let info = try await client.getFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: path
            )
            guard info.isDirectory else {
                throw CLIError.notADirectory(path)
            }
            dirID = info.nodeID
        } else {
            dirID = currentDirectoryID
        }

        let contents = try await client.enumerate(
            volumeID: volID,
            directoryID: dirID
        )

        // Update cache
        if path == nil {
            cachedContents = contents
            cacheDirectoryID = dirID
        }

        return contents
    }

    // MARK: - File Info

    func getFileInfo(_ path: String) async throws -> AFPFileInfo {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        return try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path
        )
    }

    // MARK: - File Transfer

    func downloadFile(_ remotePath: String) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info (including FinderInfo)
        let fileInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(remotePath)
        }

        // Download data fork
        let data = try await downloadFork(
            volumeID: volID,
            path: remotePath,
            resourceFork: false,
            size: Int32(fileInfo.dataForkLength)
        )

        // Download resource fork
        let rsrc = try await downloadFork(
            volumeID: volID,
            path: remotePath,
            resourceFork: true,
            size: Int32(fileInfo.resourceForkLength)
        )

        return (data: data, resourceFork: rsrc, finderInfo: fileInfo.finderInfo)
    }

    /// Download progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias DownloadProgressCallback = (Int64, Int64, Bool) -> Void

    /// Download file with progress reporting
    func downloadFileWithProgress(
        _ remotePath: String,
        progress: @escaping DownloadProgressCallback
    ) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info (including FinderInfo)
        let fileInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(remotePath)
        }

        // Download data fork with progress
        let data = try await downloadForkWithProgress(
            volumeID: volID,
            path: remotePath,
            resourceFork: false,
            size: Int32(fileInfo.dataForkLength),
            progress: { current, total in
                progress(current, total, false)
            }
        )

        // Download resource fork with progress
        let rsrc = try await downloadForkWithProgress(
            volumeID: volID,
            path: remotePath,
            resourceFork: true,
            size: Int32(fileInfo.resourceForkLength),
            progress: { current, total in
                progress(current, total, true)
            }
        )

        return (data: data, resourceFork: rsrc, finderInfo: fileInfo.finderInfo)
    }

    /// Get file info without downloading (for checking size before download)
    func getFileSizes(_ remotePath: String) async throws -> (dataFork: Int64, resourceFork: Int64) {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        let fileInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        return (dataFork: fileInfo.dataForkLength, resourceFork: fileInfo.resourceForkLength)
    }

    /// Download only the resource fork of a file
    func downloadResourceFork(_ remotePath: String) async throws -> Data {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info to check resource fork size
        let fileInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(remotePath)
        }

        guard fileInfo.resourceForkLength > 0 else {
            return Data()
        }

        // Download resource fork only
        return try await downloadFork(
            volumeID: volID,
            path: remotePath,
            resourceFork: true,
            size: Int32(fileInfo.resourceForkLength)
        )
    }

    /// Read a specific range from a file's resource fork
    func readResourceForkRange(_ remotePath: String, offset: Int32, length: Int32) async throws -> Data {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        let forkRef = try await client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath,
            resourceFork: true,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        return try await client.read(
            forkRefNum: forkRef,
            offset: offset,
            length: length
        )
    }

    /// Read multiple ranges from a file's resource fork with a single open/close
    /// Much more efficient than multiple readResourceForkRange calls
    func readResourceForkRanges(
        _ remotePath: String,
        ranges: [(offset: Int32, length: Int32)]
    ) async throws -> [Data] {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        let forkRef = try await client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath,
            resourceFork: true,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        var results: [Data] = []
        for range in ranges {
            let data = try await client.read(
                forkRefNum: forkRef,
                offset: range.offset,
                length: range.length
            )
            results.append(data)
        }
        return results
    }

    /// Fetch icon data from resource fork efficiently
    /// Opens fork once, reads header/map/icon, closes - much faster than separate calls
    func fetchIconFromResourceFork(
        _ remotePath: String,
        iconTypes: [Utilities.FourCharCode],
        useLargeIcons: Bool
    ) async throws -> (data: Data, type: String)? {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        let forkRef = try await client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath,
            resourceFork: true,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Step 1: Read header (16 bytes)
        let headerData = try await client.read(forkRefNum: forkRef, offset: 0, length: 16)
        guard let header = ResourceFork.Header.parse(headerData) else {
            return nil
        }

        // Step 2: Read resource map
        let mapData = try await client.read(
            forkRefNum: forkRef,
            offset: Int32(header.mapOffset),
            length: Int32(header.mapLength)
        )

        // Step 3: Find icon resource locations
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: iconTypes,
            ids: nil
        )

        // Build list of icons to try: each type in preference order, lowest ID first
        var iconsToTry: [ResourceFork.ResourceLocation] = []
        for iconType in iconTypes {
            if let loc = locations.filter({ $0.type == iconType }).min(by: { $0.id < $1.id }) {
                iconsToTry.append(loc)
            }
        }

        guard !iconsToTry.isEmpty else {
            return nil
        }

        // Step 4: Try to read each icon type until one works
        for location in iconsToTry {
            // Read icon data (length prefix + data)
            let iconData = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(location.dataOffset),
                length: 1104  // 4 byte length + max icon size
            )
            guard iconData.count >= 4 else { continue }

            let resourceLength = Int(iconData.readBigEndianUInt32(at: 0))
            guard resourceLength > 0, resourceLength <= 1100,
                  iconData.count >= 4 + resourceLength else { continue }

            let resourceData = iconData.subdata(in: 4..<(4 + resourceLength))
            return (data: resourceData, type: location.type.stringValue)
        }

        return nil
    }

    /// Fetch icon data from a folder's "Icon\r" file
    /// On Classic Mac, folder custom icons are stored in a hidden file named "Icon\r"
    /// (Icon followed by a carriage return character, 0x0D) inside the folder.
    func fetchFolderIcon(
        folderName: String,
        iconTypes: [Utilities.FourCharCode],
        useLargeIcons: Bool
    ) async throws -> (data: Data, type: String)? {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // First, get the folder's directory ID
        let folderInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: folderName
        )

        guard folderInfo.isDirectory else {
            return nil
        }

        // The icon file is named "Icon" followed by carriage return (0x0D)
        let iconFileName = "Icon\r"

        // Try to open the Icon\r file's resource fork inside the folder
        let forkRef: UInt16
        do {
            forkRef = try await client.openFork(
                volumeID: volID,
                directoryID: folderInfo.nodeID,
                path: iconFileName,
                resourceFork: true,
                accessMode: .readOnly
            )
        } catch {
            // No Icon\r file or can't access it
            return nil
        }

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Step 1: Read header (16 bytes)
        let headerData = try await client.read(forkRefNum: forkRef, offset: 0, length: 16)
        guard let header = ResourceFork.Header.parse(headerData) else {
            return nil
        }

        // Step 2: Read resource map
        let mapData = try await client.read(
            forkRefNum: forkRef,
            offset: Int32(header.mapOffset),
            length: Int32(header.mapLength)
        )

        // Step 3: Find icon resource locations
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: iconTypes,
            ids: nil
        )

        // Build list of icons to try: each type in preference order, lowest ID first
        var iconsToTry: [ResourceFork.ResourceLocation] = []
        for iconType in iconTypes {
            let matching = locations.filter { $0.type == iconType }
            if let loc = matching.min(by: { $0.id < $1.id }) {
                iconsToTry.append(loc)
            }
        }

        guard !iconsToTry.isEmpty else {
            return nil
        }

        // Step 4: Try to read each icon type until one works
        for location in iconsToTry {
            // Read icon data (length prefix + data)
            let iconData = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(location.dataOffset),
                length: 1104  // 4 byte length + max icon size
            )
            guard iconData.count >= 4 else { continue }

            let resourceLength = Int(iconData.readBigEndianUInt32(at: 0))
            guard resourceLength > 0, resourceLength <= 1100,
                  iconData.count >= 4 + resourceLength else { continue }

            let resourceData = iconData.subdata(in: 4..<(4 + resourceLength))
            return (data: resourceData, type: location.type.stringValue)
        }

        return nil
    }

    private func downloadForkWithProgress(
        volumeID: UInt16,
        path: String,
        resourceFork: Bool,
        size: Int32,
        progress: (Int64, Int64) -> Void
    ) async throws -> Data {
        guard size > 0 else { return Data() }

        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        var data = Data()
        var offset: Int32 = 0
        let chunkSize: Int32 = 65536  // 64KB chunks
        let totalSize = Int64(size)

        // Report initial progress
        progress(0, totalSize)

        while offset < size {
            let toRead = min(chunkSize, size - offset)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: offset,
                length: toRead
            )
            data.append(chunk)
            offset += Int32(chunk.count)

            // Report progress
            progress(Int64(offset), totalSize)

            if chunk.isEmpty { break }
        }

        return data
    }

    private func downloadFork(volumeID: UInt16, path: String, resourceFork: Bool, size: Int32) async throws -> Data {
        guard size > 0 else { return Data() }

        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        var data = Data()
        var offset: Int32 = 0
        let chunkSize: Int32 = 65536  // 64KB chunks

        while offset < size {
            let toRead = min(chunkSize, size - offset)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: offset,
                length: toRead
            )
            data.append(chunk)
            offset += Int32(chunk.count)

            if chunk.isEmpty { break }
        }

        return data
    }

    func uploadFile(_ localPath: String, remoteName: String, data: Data, resourceFork: Data, finderInfo: FinderInfo?) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Create the file
        try await client.createFile(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: remoteName
        )

        // Upload data fork
        if !data.isEmpty {
            try await uploadFork(
                volumeID: volID,
                path: remoteName,
                resourceFork: false,
                data: data
            )
        }

        // Upload resource fork
        if !resourceFork.isEmpty {
            try await uploadFork(
                volumeID: volID,
                path: remoteName,
                resourceFork: true,
                data: resourceFork
            )
        }

        // Set FinderInfo if available
        if let info = finderInfo {
            try await client.setFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: remoteName,
                finderInfo: info
            )
        }
    }

    private func uploadFork(volumeID: UInt16, path: String, resourceFork: Bool, data: Data) async throws {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .write
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Write data in chunks
        var offset: Int32 = 0
        let chunkSize = AFPConstants.writeChunkSize

        while offset < Int32(data.count) {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data.subdata(in: Int(offset)..<end)

            _ = try await client.write(
                forkRefNum: forkRef,
                offset: offset,
                data: chunk
            )

            offset += Int32(chunk.count)
        }

        // Flush
        try await client.flushFork(forkRef)
    }

    /// Upload progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias UploadProgressCallback = (Int64, Int64, Bool) -> Void

    /// Upload file with progress reporting
    func uploadFileWithProgress(
        _ localPath: String,
        remoteName: String,
        data: Data,
        resourceFork: Data,
        finderInfo: FinderInfo?,
        progress: @escaping UploadProgressCallback
    ) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Create the file
        try await client.createFile(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: remoteName
        )

        let totalSize = Int64(data.count + resourceFork.count)

        // Upload data fork with progress
        if !data.isEmpty {
            try await uploadForkWithProgress(
                volumeID: volID,
                path: remoteName,
                resourceFork: false,
                data: data,
                progress: { current, total in
                    progress(current, totalSize, false)
                }
            )
        }

        // Upload resource fork with progress
        if !resourceFork.isEmpty {
            try await uploadForkWithProgress(
                volumeID: volID,
                path: remoteName,
                resourceFork: true,
                data: resourceFork,
                progress: { current, total in
                    // Add data fork size to show combined progress
                    progress(Int64(data.count) + current, totalSize, true)
                }
            )
        }

        // Set FinderInfo if available
        if let info = finderInfo {
            try await client.setFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: remoteName,
                finderInfo: info
            )
        }
    }

    private func uploadForkWithProgress(
        volumeID: UInt16,
        path: String,
        resourceFork: Bool,
        data: Data,
        progress: (Int64, Int64) -> Void
    ) async throws {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .write
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Write data in chunks
        var offset: Int32 = 0
        let chunkSize = AFPConstants.writeChunkSize

        let total = Int64(data.count)

        while offset < Int32(data.count) {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data.subdata(in: Int(offset)..<end)

            _ = try await client.write(
                forkRefNum: forkRef,
                offset: offset,
                data: chunk
            )

            offset += Int32(chunk.count)
            progress(Int64(offset), total)
        }

        // Flush
        try await client.flushFork(forkRef)
    }

    func deleteFile(_ path: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        try await client.delete(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path
        )
    }

    func createDirectory(_ name: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        _ = try await client.createDirectory(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: name
        )
    }

    func renameFile(_ oldName: String, to newName: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        try await client.rename(
            volumeID: volID,
            directoryID: currentDirectoryID,
            oldPath: oldName,
            newName: newName
        )
    }

    func setFileType(_ path: String, type: String, creator: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        var info = FinderInfo()
        info.fileType = FourCharCode(type)
        info.creator = FourCharCode(creator)

        try await client.setFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path,
            finderInfo: info
        )
    }

    /// Read just the beginning of a remote file (for type detection)
    func readFileHead(_ remotePath: String, length: Int) async throws -> Data {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info to verify it exists
        let fileInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(remotePath)
        }

        // Open the data fork
        let forkRef = try await client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath,
            resourceFork: false,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Read just what we need
        let toRead = min(Int32(length), Int32(fileInfo.dataForkLength))
        let data = try await client.read(
            forkRefNum: forkRef,
            offset: 0,
            length: toRead
        )

        return data
    }

    // MARK: - Tab Completion

    func completeRemotePath(_ partial: String, directoriesOnly: Bool) -> [String] {
        // Strip leading quote if present
        var isQuoted = false
        var cleanPartial = partial
        if cleanPartial.hasPrefix("\"") {
            isQuoted = true
            cleanPartial = String(cleanPartial.dropFirst())
        }

        // Split into directory path and name prefix
        let components = cleanPartial.split(separator: "/", omittingEmptySubsequences: false).map(String.init)

        if components.count <= 1 {
            // No subdirectory - complete in current directory
            return completeInDirectory(
                currentDirectoryID,
                prefix: cleanPartial,
                directoriesOnly: directoriesOnly,
                pathPrefix: "",
                isQuoted: isQuoted
            )
        }

        // Has subdirectory prefix - resolve and complete inside it
        let dirComponents = Array(components.dropLast())
        let namePrefix = components.last ?? ""
        let pathPrefix = dirComponents.joined(separator: "/") + "/"

        // Resolve the subdirectory path
        guard let targetDirID = resolveDirectorySync(dirComponents) else {
            return []
        }

        return completeInDirectory(
            targetDirID,
            prefix: namePrefix,
            directoriesOnly: directoriesOnly,
            pathPrefix: pathPrefix,
            isQuoted: isQuoted
        )
    }

    private func completeInDirectory(
        _ dirID: UInt32,
        prefix: String,
        directoriesOnly: Bool,
        pathPrefix: String,
        isQuoted: Bool
    ) -> [String] {
        // Fetch directory contents
        let contents = fetchDirectorySync(dirID)

        let items = contents.filter { item in
            let nameMatches = item.name.lowercased().hasPrefix(prefix.lowercased())
            if directoriesOnly {
                return nameMatches && item.isDirectory
            }
            return nameMatches
        }

        return items.map { item in
            let name = item.isDirectory ? item.name + "/" : item.name
            let fullPath = pathPrefix + name

            // Quote if path contains space or was already quoted
            if fullPath.contains(" ") || isQuoted {
                return "\"" + fullPath + "\""
            }
            return fullPath
        }
    }

    /// Resolve a path of directory components to a directory ID
    private func resolveDirectorySync(_ components: [String]) -> UInt32? {
        guard let volID = volumeID else { return nil }

        var dirID = currentDirectoryID

        for component in components {
            guard let info = getFileDirParamsSync(volumeID: volID, dirID: dirID, name: component) else {
                return nil
            }
            guard info.isDirectory else {
                return nil
            }
            dirID = info.nodeID
        }

        return dirID
    }

    /// Synchronously fetch directory contents
    private func fetchDirectorySync(_ dirID: UInt32) -> [AFPFileInfo] {
        guard let volID = volumeID else { return [] }

        // Use cache if available
        if dirID == cacheDirectoryID {
            return cachedContents
        }

        let container = ResultContainer<[AFPFileInfo]>()
        let semaphore = DispatchSemaphore(value: 0)
        let currentDirID = self.currentDirectoryID

        Task { [client] in
            do {
                let items = try await client.enumerate(volumeID: volID, directoryID: dirID)
                container.value = items
            } catch {
                container.value = []
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        let result = container.value ?? []

        // Cache if it's the current directory
        if dirID == currentDirID {
            self.cachedContents = result
            self.cacheDirectoryID = dirID
        }

        return result
    }

    /// Synchronously get file/directory info
    private func getFileDirParamsSync(volumeID: UInt16, dirID: UInt32, name: String) -> AFPFileInfo? {
        let container = ResultContainer<AFPFileInfo>()
        let semaphore = DispatchSemaphore(value: 0)

        Task { [client] in
            do {
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: name
                )
                container.value = info
            } catch {
                // Ignore errors
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        return container.value
    }
}

/// Thread-safe container for passing results from async tasks
private final class ResultContainer<T>: @unchecked Sendable {
    var value: T?
}

// MARK: - Errors

enum CLIError: Error, LocalizedError {
    case noVolumeOpen
    case notADirectory(String)
    case isADirectory(String)
    case fileNotFound(String)

    var errorDescription: String? {
        switch self {
        case .noVolumeOpen:
            return "No volume is open"
        case .notADirectory(let path):
            return "Not a directory: \(path)"
        case .isADirectory(let path):
            return "Is a directory: \(path)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        }
    }
}
