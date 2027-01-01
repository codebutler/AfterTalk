// NetBootSharingService+Demo.swift
// AfterTalkGUI
//
// A made-up NetBoot server and its activity for screenshots.

import Foundation
import AppleTalkCore
import NetBootServer

extension NetBootSharingService {
    /// Seed deterministic demo state for Platinum screenshot QA.
    func seedDemo(withNetBoot1: Bool = false, withApple2: Bool = false) {
        let now = Date()
        enablePowerPCNetBoot = true
        imagesDirectory = "/Users/classic/NetBoot"
        serverIPText = "192.168.1.42"
        tftpPortText = "69"
        bsdpPortText = "67"
        afpPortText = "548"
        startAFPServer = true
        enableNetBoot1 = withNetBoot1
        netBoot1RangeText = withNetBoot1 ? "172.29.84.200-172.29.84.219" : ""
        netBoot1MaskText = "255.255.255.0"
        netBoot1ReservationsText = withNetBoot1 ? "00:05:02:8a:14:c2=172.29.84.201" : ""

        enableApple2 = withApple2
        apple2BootDirectory = "/Users/classic/NetBoot/a2boot"
        apple2Zone = "*"
        apple2SocketText = "3"
        apple2EnableAFP = true
        apple2AFPVolumeDirectory = "/Users/classic/NetBoot/a2boot/A2FILES"
        apple2AFPVolumeName = A2BootConstants.defaultAFPVolumeName
        apple2AFPAllowGuest = true
        apple2AFPUsername = ""
        apple2AFPPassword = ""

        isStarting = false
        isRunning = true
        boundTFTPPort = 69
        boundBSDPPort = 67
        boundAFPPort = 548
        afpRunning = true
        afpConnectedClients = 2
        bsdpListCount = 5
        bsdpSelectCount = 2
        netBoot1Count = withNetBoot1 ? 1 : 0
        tftpTransfersCompleted = 2
        tftpBytesSent = 3_932_160
        errorMessage = ""
        apple2Running = withApple2
        apple2Networks = withApple2 ? [
            AppleTalkServedNetwork(interface: "en0", address: AppleTalkAddress(network: 65280, node: 42, socket: 3)),
            AppleTalkServedNetwork(
                interface: LToUDPConstants.interfaceString(), address: AppleTalkAddress(network: 0, node: 1, socket: 3)
            ),
        ] : []
        apple2RegisteredNBPTypes = withApple2
            ? [A2BootConstants.nbpTypeIIgs, A2BootConstants.nbpTypeIIe, A2BootConstants.nbpTypeProDOS16Image]
            : []
        apple2BlocksServed = withApple2 ? 290 : 0
        apple2BytesServed = withApple2 ? 148_480 : 0
        apple2CompletedBoots = withApple2 ? 2 : 0
        apple2AFPRunning = withApple2
        apple2AFPConnectedClients = withApple2 ? 1 : 0
        apple2BootFiles = [
            A2BootFileInfo(
                kind: .proDOS16BootBlocks,
                fileName: "ProDOS16 Boot Blocks",
                relativePath: "ProDOS16 Boot Blocks",
                sizeBytes: 1_024
            ),
            A2BootFileInfo(
                kind: .appleIIeBootBlocks,
                fileName: "Apple :2f:2fe Boot Blocks",
                relativePath: "Apple :2f:2fe Boot Blocks",
                sizeBytes: 24_576
            ),
            A2BootFileInfo(
                kind: .proDOS16Image,
                fileName: "ProDOS16 Image",
                relativePath: "ProDOS16 Image",
                sizeBytes: 122_880
            ),
        ]

        statusMessage = withApple2
            ? "BSDP :67, TFTP :69, AFP :548, a2boot 65280.42.3"
            : "BSDP :67, TFTP :69, AFP :548"

        discoveredImages = [
            NetBootImageSet(
                id: BSDPImageID(index: 1, kind: .macOS9, isInstall: false),
                name: "Mac OS 9.2.2 Universal",
                folderName: "MacOS922.nbi",
                booterRelativePath: "MacOS922.nbi/Mac OS ROM",
                systemImageRelativePath: "MacOS922.nbi/NetBoot HD.img",
                architectures: ["ppc"],
                isDefault: true,
                isEnabled: true,
                booterSizeBytes: 1_966_080,
                systemImageSizeBytes: 536_870_912
            ),
            NetBootImageSet(
                id: BSDPImageID(index: 2, kind: .macOS9, isInstall: false),
                name: "Mac OS 8.6 B&W G3",
                folderName: "MacOS86.nbi",
                booterRelativePath: "MacOS86.nbi/Mac OS ROM",
                systemImageRelativePath: "MacOS86.nbi/NetBoot86.img",
                architectures: ["ppc"],
                isDefault: false,
                isEnabled: true,
                booterSizeBytes: 1_835_008,
                systemImageSizeBytes: 314_572_800
            ),
        ]

        var rows: [NetBootActivityRow] = []
        if withApple2 {
            rows.append(NetBootActivityRow(
                id: "demo-a2-1",
                protocolLabel: "a2boot",
                clientLabel: "65280.114.129",
                hardwareOrIPLabel: "Apple IIgs Stage 2",
                detailLabel: "ProDOS16 Image (240 blk, 120 KB)",
                timestamp: now.addingTimeInterval(-6)
            ))
            rows.append(NetBootActivityRow(
                id: "demo-a2-2",
                protocolLabel: "a2boot",
                clientLabel: "65280.114.129",
                hardwareOrIPLabel: "Apple IIgs Stage 0/1",
                detailLabel: "ProDOS16 Boot Blocks (2 blk, 1 KB)",
                timestamp: now.addingTimeInterval(-9)
            ))
            rows.append(NetBootActivityRow(
                id: "demo-a2-3",
                protocolLabel: "a2boot",
                clientLabel: "65280.78.130",
                hardwareOrIPLabel: "Apple IIe Stage 0/1",
                detailLabel: "Apple //e Boot Blocks (48 blk, 24 KB)",
                timestamp: now.addingTimeInterval(-44)
            ))
        }
        rows.append(contentsOf: [
            NetBootActivityRow(
                id: "demo-nb-1",
                protocolLabel: "TFTP",
                clientLabel: "192.168.1.118:49210",
                hardwareOrIPLabel: "blksize 1468, 1.9 MB",
                detailLabel: "MacOS922.nbi/Mac OS ROM",
                timestamp: now.addingTimeInterval(-12)
            ),
            NetBootActivityRow(
                id: "demo-nb-2",
                protocolLabel: "BSDP SELECT",
                clientLabel: "00:0a:95:42:18:f0",
                hardwareOrIPLabel: "PowerMac3,1, 192.168.1.118",
                detailLabel: "Mac OS 9.2.2 Universal (ProxyDHCP)",
                timestamp: now.addingTimeInterval(-15)
            ),
            NetBootActivityRow(
                id: "demo-nb-3",
                protocolLabel: "BSDP LIST",
                clientLabel: "00:0a:95:42:18:f0",
                hardwareOrIPLabel: "PowerMac3,1, 192.168.1.118",
                detailLabel: "Advertised 2 NetBoot images",
                timestamp: now.addingTimeInterval(-18)
            ),
            NetBootActivityRow(
                id: "demo-nb-4",
                protocolLabel: withNetBoot1 ? "NetBoot 1.0" : "BSDP SELECT",
                clientLabel: "00:05:02:8a:14:c2",
                hardwareOrIPLabel: withNetBoot1 ? "macnc, 172.29.84.201" : "PowerMac1,1, 192.168.1.104",
                detailLabel: withNetBoot1 ? "Mac OS 8.6 B&W G3 (reserved IP)" : "Mac OS 8.6 B&W G3 (ProxyDHCP)",
                timestamp: now.addingTimeInterval(-95)
            ),
        ])
        rows.sort { $0.timestamp > $1.timestamp }
        recentActivity = rows
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        showStopped()
        bsdpListCount = 0
        bsdpSelectCount = 0
        netBoot1Count = 0
        tftpTransfersCompleted = 0
        tftpBytesSent = 0
        apple2BlocksServed = 0
        apple2BytesServed = 0
        apple2CompletedBoots = 0
        recentActivity = []
        errorMessage = ""
        statusMessage = "NetBoot Server is off."
    }
}
