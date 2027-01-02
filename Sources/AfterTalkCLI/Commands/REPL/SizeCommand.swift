// SizeCommand.swift
// AfterTalkCLI
//
// Show file/directory size command

import ArgumentParser
import Shared
import AFPProtocol
import AFPSession
import ClassicMacFormats
import Utilities

struct Size: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "size", abstract: "Show file/directory size")
    @Argument(help: "Path (default: current directory)") var path: String = "."

    /// Size statistics for a file or directory
    private struct SizeStats {
        var fileCount: Int = 0
        var dirCount: Int = 0
        var dataBytes: Int64 = 0
        var rsrcBytes: Int64 = 0
        var totalBytes: Int64 { dataBytes.saturatingAdd(rsrcBytes) }

        /// Folders that were entered. A folder that contains itself would never end.
        var visited: Set<UInt32> = []
        var limit = AFPTreeLimit()

        /// The sizes are the server's words, and their sum can be more than an `Int64` holds.
        mutating func add(_ file: AFPFileInfo) {
            fileCount += 1
            dataBytes = dataBytes.saturatingAdd(file.dataForkLength)
            rsrcBytes = rsrcBytes.saturatingAdd(file.resourceForkLength)
        }
    }

    func run() async throws {
        let state = REPLCommands.state

        // Normalize path (strips trailing slashes, etc.)
        let afpPath = AFPPath(path)

        // Handle "." as current directory
        if afpPath.isEmpty && !afpPath.isAbsolute {
            // Calculate size of current directory
            let cp = await state.currentPath
            let displayPath = cp.isEmpty ? "/" : cp
            printLine("Calculating size of \(displayPath)...")

            var stats = SizeStats()
            try await addCurrentDirectory(state: state, depth: 0, stats: &stats)

            printStats(stats)
            return
        }

        let info = try await state.getFileInfo(afpPath)

        if info.isDirectory {
            // Recursive directory size
            printLine("Calculating size of \(afpPath.string)/...")

            var stats = SizeStats()
            try await state.inParent(of: afpPath) { folder in
                try await calculateDirectorySize(state: state, path: folder, depth: 0, stats: &stats)
            }

            printStats(stats)
        } else {
            // Single file info
            let dataSize = info.dataForkLength
            let rsrcSize = info.resourceForkLength

            printLine("  Name:          \(info.name)")
            if let finderInfo = info.finderInfo {
                printLine("  Type/Creator:  \(finderInfo.fileType.stringValue)/\(finderInfo.creator.stringValue)")
            }
            print("  Data fork:     \(REPLHelpers.formatSize(dataSize))")
            print("  Resource fork: \(REPLHelpers.formatSize(rsrcSize))")
            print("  Total:         \(REPLHelpers.formatSize(dataSize.saturatingAdd(rsrcSize)))")
        }
    }

    private func printStats(_ stats: SizeStats) {
        print("")
        print("  Files:         \(stats.fileCount)")
        print("  Directories:   \(stats.dirCount)")
        print("  Data forks:    \(REPLHelpers.formatSize(stats.dataBytes))")
        print("  Resource forks: \(REPLHelpers.formatSize(stats.rsrcBytes))")
        print("  Total:         \(REPLHelpers.formatSize(stats.totalBytes))")
    }

    private func calculateDirectorySize(
        state: CLIState,
        path: AFPPath,
        depth: Int,
        stats: inout SizeStats
    ) async throws {
        // Navigate into directory
        try await state.changeDirectory(path)
        stats.dirCount += 1

        do {
            try await addCurrentDirectory(state: state, depth: depth, stats: &stats)
            // Navigate back up
            try await state.changeDirectory(AFPPath(".."))
        } catch {
            // Ensure we navigate back up even on error
            try? await state.changeDirectory(AFPPath(".."))
            throw error
        }
    }

    /// Adds everything in the current folder.
    private func addCurrentDirectory(state: CLIState, depth: Int, stats: inout SizeStats) async throws {
        stats.visited.insert(await state.currentDirectoryID)
        let result = try await state.listDirectory()
        try stats.limit.count(items: result.items.count)

        for item in result.items {
            guard item.isDirectory else {
                stats.add(item)
                continue
            }
            // As deep as `get` goes.
            guard depth < 64, !stats.visited.contains(item.nodeID) else {
                printLine("  (skipped: \(item.name))")
                continue
            }
            do {
                try await calculateDirectorySize(
                    state: state, path: AFPPath(components: [item.name]), depth: depth + 1, stats: &stats
                )
            } catch let error as AFPTreeLimit.Exceeded {
                throw error
            } catch {
                // Skip inaccessible directories
                printLine("  (skipped: \(item.name))")
            }
        }
    }
}
