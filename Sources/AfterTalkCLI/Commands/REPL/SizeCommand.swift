// SizeCommand.swift
// AfterTalkCLI
//
// Show file/directory size command

import ArgumentParser
import Shared
import AFPProtocol
import AFPSession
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
        var totalBytes: Int64 { dataBytes + rsrcBytes }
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
            // List current directory and calculate sizes
            let result = try await state.listDirectory()
            for item in result.items {
                if item.isDirectory {
                    do {
                        try await calculateDirectorySize(state: state, path: AFPPath(components: [item.name]), stats: &stats)
                    } catch {
                        printLine("  (skipped: \(item.name))")
                    }
                } else {
                    stats.fileCount += 1
                    stats.dataBytes += item.dataForkLength
                    stats.rsrcBytes += item.resourceForkLength
                }
            }

            printStats(stats)
            return
        }

        let info = try await state.getFileInfo(afpPath)

        if info.isDirectory {
            // Recursive directory size
            printLine("Calculating size of \(afpPath.string)/...")

            var stats = SizeStats()
            try await state.inParent(of: afpPath) { folder in
                try await calculateDirectorySize(state: state, path: folder, stats: &stats)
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
            print("  Total:         \(REPLHelpers.formatSize(dataSize + rsrcSize))")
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
        stats: inout SizeStats
    ) async throws {
        // Navigate into directory
        try await state.changeDirectory(path)
        stats.dirCount += 1

        do {
            let result = try await state.listDirectory()

            for item in result.items {
                if item.isDirectory {
                    do {
                        try await calculateDirectorySize(
                            state: state,
                            path: AFPPath(components: [item.name]),
                            stats: &stats
                        )
                    } catch {
                        // Skip inaccessible directories
                        printLine("  (skipped: \(item.name))")
                    }
                } else {
                    stats.fileCount += 1
                    stats.dataBytes += item.dataForkLength
                    stats.rsrcBytes += item.resourceForkLength
                }
            }

            // Navigate back up
            try await state.changeDirectory(AFPPath(".."))
        } catch {
            // Ensure we navigate back up even on error
            try? await state.changeDirectory(AFPPath(".."))
            throw error
        }
    }
}
