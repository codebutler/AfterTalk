// AFPIconFetcherTests.swift
// AFPProtocolTests

import Foundation
import Testing
import ClassicMacFormats
@testable import AFPProtocol

@Suite("Icons from the Desktop Database")
struct AFPIconFetcherTests {
    /// FPGetIcon codes and the size of each icon (Inside AppleTalk, 2nd Ed., Ch. 13).
    private static let sizes: [UInt8: Int] = [1: 256, 2: 512, 3: 1024, 4: 64, 5: 128, 6: 256]

    /// Asks a server that has only the icons `codes`, and returns what came back and the codes that were asked for.
    private func fetch(having codes: Set<UInt8>, small: Bool) async -> (icon: AFPIconData?, asked: [UInt8]) {
        let transport = MockAFPTransport()
        await transport.setCommandHandler { command in
            // Command, pad, DTRefNum (2), creator (4), type (4), icon type, pad, size (2).
            let code = command[command.startIndex + 12]
            guard command.first == 51, codes.contains(code), let size = Self.sizes[code] else {
                throw AFPError.afpError(code: AFPResultCode.itemNotFound.rawValue)
            }
            return Data(repeating: code, count: size)
        }
        let icon = await AFPIconFetcher.fetchFromDesktopDB(
            client: AFPClient(transport: transport), dtRefNum: 1, creator: ClassicMacFormats.FourCharCode("ttxt"),
            fileType: ClassicMacFormats.FourCharCode("TEXT"), includeSmallIcons: small
        )
        return (icon, await transport.sentCommands.map { $0[$0.startIndex + 12] })
    }

    @Test("The best icon comes with the mask of its own size", arguments: [
        ([1, 2, 3, 4, 5, 6], "icl8", 1), ([1, 2, 6], "icl4", 1), ([1, 6], "ICN#", nil),
        ([4, 5, 6], "ics8", 4), ([4, 5], "ics4", 4), ([4], "ics#", nil), ([3], "icl8", nil),
    ] as [(Set<UInt8>, String, UInt8?)])
    func best(codes: Set<UInt8>, type: String, mask: UInt8?) async {
        let icon = await fetch(having: codes, small: true).icon
        #expect(icon?.type == type)
        #expect(icon?.maskData?.first == mask)
    }

    @Test("Small icons are asked for only on request")
    func smallOnRequest() async {
        let large = await fetch(having: [4, 5, 6], small: false)
        #expect(large.icon == nil && large.asked == [3, 2, 1])
        let none = await fetch(having: [], small: true)
        #expect(none.icon == nil && none.asked == [3, 2, 1, 6, 5, 4])
    }
}
