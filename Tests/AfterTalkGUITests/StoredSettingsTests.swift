// StoredSettingsTests.swift
// AfterTalkGUITests

import Foundation
import Testing
import AFPServer
@testable import AfterTalkGUI

/// Settings saved before `StoredSettings` existed (written by the version of 2026-12-31) must
/// still load, and saving them again must give the same stored object.
@MainActor
@Suite(.serialized)
struct StoredSettingsTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "StoredSettingsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    private func object(_ data: Data?) throws -> NSDictionary {
        let data = try #require(data)
        return try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    private func expectSameAfterLoadAndSave<Service: AnyObject>(
        _ settings: StoredSettings<Service>, _ service: Service, key: String, stored: String
    ) throws {
        #expect(settings.key == key)
        try withDefaults { defaults in
            defaults.set(Data(stored.utf8), forKey: key)
            #expect(settings.load(into: service, from: defaults))
            defaults.removeObject(forKey: key)
            settings.save(service, to: defaults)
            let saved = try object(defaults.data(forKey: key))
            let original = try object(Data(stored.utf8))
            #expect(saved == original)
        }
    }

    @Test func macIP() throws {
        try expectSameAfterLoadAndSave(
            MacIPGatewayService.settings, MacIPGatewayService(), key: "AfterTalkGUI.MacIPGatewayConfig.v1",
            stored: """
            {
              "autoStart": true,
              "dnsServer": "10.9.0.53",
              "gatewayName": "Gate",
              "selectedInterface": "eth1",
              "subnetCIDR": "10.9.0.0/24"
            }
            """
        )
    }

    @Test func timeServer() throws {
        try expectSameAfterLoadAndSave(
            TimeServerService.settings, TimeServerService(), key: "AfterTalkGUI.TimeServerConfig.v1",
            stored: """
            {
              "autoStart": true,
              "enableSNTP": true,
              "enableTimeLord": false,
              "selectedInterface": "",
              "serverName": "Clock",
              "sntpPortText": "1123",
              "timeZoneModeRaw": "gmt"
            }
            """
        )
    }

    @Test func chatRoom() throws {
        try expectSameAfterLoadAndSave(
            ChatRoomService.settings, ChatRoomService(), key: "AfterTalkGUI.ChatRoomConfig.v1",
            stored: """
            {
              "autoStart": true,
              "nickname": "Ada",
              "roomName": "Lounge",
              "selectedInterface": "eth1"
            }
            """
        )
    }

    @Test func fileSharing() throws {
        try expectSameAfterLoadAndSave(
            FileSharingService.settings, FileSharingService(), key: "AfterTalkGUI.FileSharingConfig.v1",
            stored: """
            {
              "allowChangePassword": true,
              "allowGuest": false,
              "authUsername": "ann",
              "autoStart": true,
              "enableBonjour": true,
              "enableSLP": true,
              "enableTCP": false,
              "localNode": "12",
              "loginMessage": "Hello",
              "networkNumber": "7",
              "readOnly": true,
              "selectedInterface": "",
              "serverName": "Files",
              "tcpPort": "5480",
              "volumes": [
                {
                  "autoRestoreTypeCreator": false,
                  "guestReadOnly": true,
                  "id": "5462359E-2358-45D1-986C-919A6ED5A850",
                  "isReadOnly": false,
                  "isTimeMachineTarget": false,
                  "kind": "folder",
                  "legacyVolumeSizeCap": "none",
                  "name": "Work",
                  "p2pAudience": "local_only",
                  "path": "/srv/work"
                }
              ]
            }
            """
        )
    }

    @Test func printSharing() throws {
        try expectSameAfterLoadAndSave(
            PrintSharingService.settings, PrintSharingService(), key: "AfterTalkGUI.PrintSharingConfig.v1",
            stored: """
            {
              "airPrintBindHost": "0.0.0.0",
              "airPrintEnableBonjour": true,
              "airPrintInterface": "",
              "airPrintPort": "6310",
              "airPrintPrinters": [
                {
                  "address": "",
                  "appleTalkTarget": "LaserWriter",
                  "colorSupported": false,
                  "displayName": "Old Laser",
                  "enabled": true,
                  "id": "old-laser",
                  "printerType": "laserwriter",
                  "zone": "*"
                }
              ],
              "airPrintZone": "Lab",
              "autoStart": false,
              "autoStartAirPrint": true,
              "cupsPrinterName": "",
              "destinationKind": 3,
              "enableAirPrintBridge": false,
              "enableDeskWriter": true,
              "enableImageWriterII": false,
              "enableImageWriterLQ": false,
              "enableLPR": false,
              "enableLaserWriter": true,
              "enableStyleWriter": false,
              "imageWriterGreenBar": true,
              "lprPort": "5150",
              "outputDirectory": "/srv/print",
              "printerName": "Laser",
              "selectedInterface": ""
            }
            """
        )
    }

    @Test func retroProxy() throws {
        try expectSameAfterLoadAndSave(
            RetroProxyService.settings, RetroProxyService(), key: "AfterTalkGUI.RetroProxyConfig.v1",
            stored: """
            {
              "autoStartHTTP": false,
              "autoStartTLS": true,
              "enableHTTPProxy": true,
              "enableTLSBridge": true,
              "httpBindHost": "0.0.0.0",
              "httpPort": "8181",
              "maxImageWidth": 512,
              "tlsRules": [
                {
                  "allowInsecureTLS": false,
                  "enabled": true,
                  "id": "15A7135E-8693-42CC-BF2E-831CB0C16AD8",
                  "localHost": "127.0.0.1",
                  "localPort": 1143,
                  "name": "Mail",
                  "remoteHost": "mail.example",
                  "remotePort": 993,
                  "startTLS": "none"
                }
              ],
              "transcodeModernImages": true,
              "transformMode": "retro",
              "upgradeHTTPToHTTPS": true,
              "waybackDate": "19990101"
            }
            """
        )
    }

    @Test func dialIn() throws {
        try expectSameAfterLoadAndSave(
            ARAPSharingService.settings, ARAPSharingService(), key: "AfterTalkGUI.ARAPConfig.v1",
            stored: """
            {
              "allowGuest": true,
              "autoStart": false,
              "baudRateIndex": 2,
              "enableSerial": true,
              "enableTCP": true,
              "hardwareFlowControl": true,
              "networkText": "33",
              "physicalModemAnswer": false,
              "pppPrimaryDNS": "1.1.1.1",
              "pppSecondaryDNS": "8.8.8.8",
              "pppSubnetCIDR": "10.8.0.0/24",
              "protocolModeRaw": "arap",
              "registeredUsername": "bob",
              "serialDevicePath": "/dev/ttyUSB0",
              "serverName": "Dial",
              "tcpBindHost": "127.0.0.1",
              "tcpPortText": "5999",
              "zoneName": "Modem"
            }
            """
        )
    }

    @Test func netBoot() throws {
        try expectSameAfterLoadAndSave(
            NetBootSharingService.settings, NetBootSharingService(), key: "AfterTalkGUI.NetBootConfig.v1",
            stored: """
            {
              "afpPortText": "548",
              "apple2AFPAllowGuest": false,
              "apple2AFPUsername": "iigsuser",
              "apple2AFPVolumeDirectory": "",
              "apple2AFPVolumeName": "A2",
              "apple2BootDirectory": "/home/ann/NetBoot/a2boot",
              "apple2EnableAFP": true,
              "apple2Interface": "",
              "apple2SocketText": "9",
              "apple2Zone": "Lab",
              "autoStart": false,
              "bsdpPortText": "67",
              "enableApple2": true,
              "enableNetBoot1": true,
              "enablePowerPCNetBoot": true,
              "imagesDirectory": "/srv/netboot",
              "netBoot1MaskText": "255.255.255.0",
              "netBoot1RangeText": "10.0.0.50-10.0.0.60",
              "netBoot1ReservationsText": "",
              "serverIPText": "10.0.0.5",
              "serverName": "Boot",
              "startAFPServer": true,
              "tftpPortText": "6969"
            }
            """
        )
    }

    @Test func mcp() throws {
        try expectSameAfterLoadAndSave(
            MCPBridgeService.settings, MCPBridgeService(), key: "AfterTalkGUI.MCPPreferences.v1",
            stored: """
            {
              "enableLocalHTTP": true,
              "enabled": false,
              "httpPort": "9999",
              "readOnly": true
            }
            """
        )
    }

    @Test func peers() throws {
        try expectSameAfterLoadAndSave(
            P2PService.settings, P2PService(), key: "AfterTalkGUI.P2PPreferences.v1",
            stored: """
            {
              "autoLANBridgeEnabled": true,
              "lobbyEnabled": true,
              "displayName": "Me",
              "enabled": true,
              "note": "n",
              "privacyPolicy": "codes_only",
              "relaysText": "wss://relay.example",
              "turnHost": "turn.example",
              "turnPort": "3479",
              "turnRelayOnly": true,
              "turnUsername": "u",
              "visibility": "discoverable",
              "zoneName": "Z"
            }
            """
        )
    }

    @Test("A missing or unreadable setting keeps its value, and the others still load")
    func partlyReadable() throws {
        try withDefaults { defaults in
            let service = MacIPGatewayService()
            service.gatewayName = "Before"
            service.dnsServer = "10.0.0.1"
            #expect(!MacIPGatewayService.settings.load(into: service, from: defaults))
            defaults.set(
                Data(#"{"gatewayName": 5, "subnetCIDR": "10.9.0.0/24"}"#.utf8),
                forKey: MacIPGatewayService.settings.key
            )
            #expect(MacIPGatewayService.settings.load(into: service, from: defaults))
            #expect(service.gatewayName == "Before")
            #expect(service.dnsServer == "10.0.0.1")
            #expect(service.subnetCIDR == "10.9.0.0/24")
        }
    }

    @Test("Passwords of shared remote volumes are not stored")
    func noRemotePasswords() throws {
        let service = FileSharingService()
        var volume = SharedVolumeConfig(name: "Remote", path: "")
        volume.remoteAFPConfig = RemoteAFPProxyConfig(
            host: "10.0.0.9", remoteVolume: "Work", username: "ann", password: "secret-word"
        )
        service.volumes = [volume]
        try withDefaults { defaults in
            FileSharingService.settings.save(service, to: defaults)
            let data = try #require(defaults.data(forKey: FileSharingService.settings.key))
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("10.0.0.9"))
            #expect(!text.contains("secret-word"))
        }
    }

    @Test("Apple II NetBoot AFP password is never stored in UserDefaults preferences")
    func noApple2NetBootPassword() throws {
        let service = NetBootSharingService(persistsSettings: false)
        service.apple2AFPUsername = "iigsuser"
        service.apple2AFPPassword = "secret12"
        try withDefaults { defaults in
            NetBootSharingService.settings.save(service, to: defaults)
            let data = try #require(defaults.data(forKey: NetBootSharingService.settings.key))
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("iigsuser"))
            #expect(!text.contains("secret12"))
        }
    }
}
