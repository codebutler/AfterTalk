// LdetecttypeCommand.swift
// AfterTalkCLI
//
// Detect file type from local file content

import ArgumentParser
import Foundation
import AFPProtocol
import ClassicMacFormats

struct Ldetecttype: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ldetecttype", abstract: "Detect type of local file")
    @Argument(help: "Local file path") var path: String
    @Flag(name: [.short, .long], help: "Apply detected type as xattr") var apply = false

    func run() throws {
        let url = MacCommandHelpers.expandURL(path)

        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError.fileNotFound(path)
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw CLIError.fileNotFound(path)
        }
        defer { try? handle.close() }

        let data = handle.readData(ofLength: 1024)

        guard let result = FileTypeDetector.detect(data: data, filename: url.lastPathComponent) else {
            print("Unknown file type (no signature match)")
            return
        }

        print("Detected: \(result.displayString)")

        if apply {
            // The flags, window position and the rest stay as they are.
            var finderInfo = MetadataPreserver.getFinderInfo(at: url.path) ?? FinderInfo()
            finderInfo.fileType = FourCharCode(result.type)
            finderInfo.creator = FourCharCode(result.creator)
            if MetadataPreserver.setFinderInfo(finderInfo, at: url.path) {
                print("Applied file type to: \(path)")
            } else {
                print("Could not save the file type of: \(path)")
            }
        }
    }
}
