// DtdbCommand.swift
// AfterTalkCLI
//
// Query Desktop DB for icon info using AFP protocol APIs

import ArgumentParser
import AFPProtocol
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

        let creatorCode = Utilities.FourCharCode(creator)

        let dtRef = try await client.openDT(volumeID: volumeID)
        defer { Task { try? await client.closeDT(dtRefNum: dtRef) } }

        let infos = try await client.getIconInfos(dtRefNum: dtRef, creator: creatorCode)

        if infos.isEmpty {
            print("No icons registered for creator '\(creator)'")
            return
        }

        if let typeStr = type {
            // Filter to specific type, show available icon sizes
            let typeCode = Utilities.FourCharCode(typeStr)
            let filtered = infos.filter { $0.fileType == typeCode }

            if filtered.isEmpty {
                print("No icons for \(creator)/\(typeStr)")
                return
            }

            print("Icons for \(creator)/\(typeStr):")
            for info in filtered.sorted(by: { $0.iconType < $1.iconType }) {
                print("  \(iconTypeName(info.iconType)): \(info.iconSize) bytes")
            }
        } else {
            // Group by fileType, show what icon types are available
            var byType: [Utilities.FourCharCode: [UInt8]] = [:]
            for info in infos {
                byType[info.fileType, default: []].append(info.iconType)
            }

            print("Types for creator '\(creator)':")
            for (fileType, iconTypes) in byType.sorted(by: { $0.key.stringValue < $1.key.stringValue }) {
                let names = iconTypes.sorted().map { iconTypeName($0) }.joined(separator: ", ")
                print("  \(fileType.stringValue): \(names)")
            }
        }
    }

    func iconTypeName(_ type: UInt8) -> String {
        switch type {
        case 1: return "ICN#"
        case 2: return "icl4"
        case 3: return "icl8"
        case 4: return "ics#"
        case 5: return "ics4"
        case 6: return "ics8"
        default: return "?\(type)"
        }
    }
}
