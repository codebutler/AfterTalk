// DtdbCommand.swift
// AfterTalkCLI
//
// Query Desktop DB for icon info using AFP protocol APIs

import ArgumentParser
import AFPProtocol
import AFPSession
import Utilities

struct Dtdb: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dtdb",
        abstract: "Query Desktop DB for icon info by creator"
    )

    @Argument(help: "Creator code to look up") var creator: String
    @Argument(help: "Type code (optional)") var type: String?

    func run() async throws {
        let state = REPLCommands.state
        guard let volumeID = await state.currentVolumeID else {
            print("No volume mounted")
            return
        }
        let client = await state.afpClient
        let entries = try await DesktopDBInspector.queryIcons(
            client: client,
            volumeID: volumeID,
            creator: creator,
            fileType: type
        )

        if entries.isEmpty {
            if let typeStr = type {
                print("No icons for \(creator)/\(typeStr)")
            } else {
                print("No icons registered for creator '\(creator)'")
            }
            return
        }

        if let typeStr = type {
            print("Icons for \(creator)/\(typeStr):")
            for entry in entries {
                print("  \(entry.iconTypeName): \(entry.iconSize) bytes")
            }
        } else {
            var byType: [String: [String]] = [:]
            for entry in entries {
                byType[entry.fileType, default: []].append(entry.iconTypeName)
            }
            print("Types for creator '\(creator)':")
            for (fileType, names) in byType.sorted(by: { $0.key < $1.key }) {
                print("  \(fileType): \(names.joined(separator: ", "))")
            }
        }
    }
}
