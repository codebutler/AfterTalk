// AppStatePartsTests.swift
// AfterTalkGUITests
//
// The parts AppState is made of, each tested without the rest of the app.

import AppleTalkCore
import AppleTalkP2P
import AirPrintBridge
import Foundation
import RetroProxy
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("Parts of AppState")
struct AppStatePartsTests {
    /// Settings of their own, so that a test neither reads nor changes the user's.
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "AfterTalkGUITests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    // MARK: - Appearance

    @Test("Appearance settings saved by earlier versions still load")
    func appearanceLoadsStoredKeys() throws {
        try withDefaults { defaults in
            defaults.set(3, forKey: "AfterTalkGUI.PlatinumSchemeIndex")
            defaults.set(false, forKey: "AfterTalkGUI.UseSystemAccentScheme")
            defaults.set(Int(AppearanceMode.dark.rawValue), forKey: "AfterTalkGUI.AppearanceMode")
            let appearance = AppearanceSettings(defaults: defaults, environment: [:])
            #expect(appearance.schemeIndex == 3)
            #expect(!appearance.usesSystemAccent)
            #expect(appearance.currentMode == .dark)
            #expect(appearance.activeScheme.name == platinumSchemes[3].name)
        }
    }

    @Test("An unknown scheme or mode falls back to the default")
    func appearanceIgnoresBadValues() throws {
        try withDefaults { defaults in
            defaults.set(9_999, forKey: "AfterTalkGUI.PlatinumSchemeIndex")
            defaults.set(42, forKey: "AfterTalkGUI.AppearanceMode")
            let appearance = AppearanceSettings(defaults: defaults, environment: [:])
            #expect(appearance.schemeIndex == 10)
            #expect(appearance.currentMode == .system)
        }
    }

    @Test("The environment overrides the saved mode without changing it")
    func appearanceOverride() throws {
        try withDefaults { defaults in
            defaults.set(Int(AppearanceMode.light.rawValue), forKey: "AfterTalkGUI.AppearanceMode")
            let appearance = AppearanceSettings(defaults: defaults, environment: ["AFTERTALK_APPEARANCE": "Dark"])
            #expect(appearance.effectiveMode == .dark)
            #expect(appearance.currentMode == .light)
        }
    }

    // MARK: - Computer name

    @Test("The computer's name follows the system until the user chooses one")
    func computerName() throws {
        try withDefaults { defaults in
            let setting = ComputerNameSetting(systemName: "Studio", defaults: defaults)
            #expect(setting.name == "Studio")
            setting.choose("  Den ")
            #expect(setting.name == "Den")
            #expect(ComputerNameSetting(systemName: "Studio", defaults: defaults).name == "Den")
            setting.choose(" ")
            #expect(setting.name == "Studio")
            #expect(ComputerNameSetting(systemName: "Renamed", defaults: defaults).name == "Renamed")
        }
    }

    @Test("Every service starts with the computer's name")
    func servicesUseComputerName() {
        let app = AppState()
        app.computerName.choose("Den", save: false)
        #expect(app.fileSharingService.computerName() == "Den")
        #expect(app.printSharingService.computerName() == "Den")
        #expect(app.macIPGatewayService.computerName() == "Den")
        #expect(app.timeServerService.computerName() == "Den")
        #expect(app.netBootService.computerName() == "Den")
        #expect(app.arapService.computerName() == "Den")
        #expect(app.anaService.computerName() == "Den")
        #expect(app.p2pService.buildNodeConfig().displayName == "Den")
        #expect(app.chatRoomService.nickname == "Den")
    }

    // MARK: - Server address

    @Test("A TCP address uses port 548 when the port is empty")
    func tcpAddress() throws {
        try withDefaults { defaults in
            let form = ServerAddressDraft(defaults: defaults).tcp
            #expect(problem(form) == "Enter a server name or IP address.")
            form.host = "  mac.example "
            form.port = ""
            let server = try form.server()
            #expect(server.transport == .tcp(host: "mac.example", port: 548))
            for bad in ["0", "65536", "-1", "afp"] {
                form.port = bad
                #expect(problem(form) == "Enter a valid TCP port (1-65535).", "\(bad)")
            }
        }
    }

    @Test("Each AppleTalk network needs a full net.node.socket address")
    func appleTalkAddresses() throws {
        try withDefaults { defaults in
            let draft = ServerAddressDraft(defaults: defaults)
            draft.etherTalk.interface = "en0"
            draft.aurp.peer = "router.example"
            draft.tashTalk.device = "/dev/ttyUSB0"
            let forms = draft.forms.compactMap { $0 as? any AppleTalkAddressForm }
            #expect(forms.count == draft.forms.count - 1)
            for form in forms {
                for text in ["", "1.2", "1.300.4"] {
                    form.address = text
                    #expect(problem(form) == "Enter a valid AppleTalk address (net.node.socket).", "\(form.title) \(text)")
                }
                form.address = "65280.128.250"
                let server = try form.server()
                #expect(server.name == "65280.128.250", "\(form.title)")
            }
        }
    }

    @Test("What is missing is told before the address is looked at")
    func missingNetwork() throws {
        try withDefaults { defaults in
            let draft = ServerAddressDraft(defaults: defaults)
            draft.ltoUDP.group = " "
            #expect(problem(draft.etherTalk) == "No Ethernet interface is available.")
            #expect(problem(draft.ltoUDP) == "Enter a multicast group address (e.g. 239.192.76.84).")
            #expect(problem(draft.aurp)
                == "Enter the host name or IP address of the remote router (optional :port).")
            #expect(problem(draft.tashTalk) == "Select a TashTalk USB serial device or enter its device path.")
        }
    }

    private func problem(_ form: any ServerAddressForm) -> String? {
        do { _ = try form.server() } catch { return error.message }
        return nil
    }

    @Test("The chosen way to connect is remembered")
    func transportIsSaved() throws {
        try withDefaults { defaults in
            ServerAddressDraft(defaults: defaults).choose(3)
            #expect(ServerAddressDraft(defaults: defaults).form is AURPAddressForm)
        }
    }

    @Test("Opening the window replaces an interface that is gone and keeps a chosen serial device")
    func prepareDraft() throws {
        try withDefaults { defaults in
            let links = NetworkLinks()
            @MainActor func found(_ interfaces: [String], default chosen: String, serial: [String], tashTalk: String) {
                links.interfaces = interfaces
                links.defaultInterface = chosen
                links.serialDevices = serial.map { SerialPortDevice(path: $0) }
                links.tashTalkDevice = tashTalk
            }
            let draft = ServerAddressDraft(defaults: defaults)
            draft.etherTalk.interface = "en9"
            draft.error = "old"
            found(["en0", "en1"], default: "en1", serial: ["/dev/a", "/dev/b"], tashTalk: "/dev/b")
            draft.prepare(from: links)
            #expect(draft.etherTalk.interface == "en1")
            #expect(draft.tashTalk.device == "/dev/b")
            #expect(draft.error.isEmpty)
            found(["en0", "en1"], default: "en0", serial: ["/dev/a"], tashTalk: "/dev/a")
            draft.prepare(from: links)
            #expect(draft.etherTalk.interface == "en1")
            #expect(draft.tashTalk.device == "/dev/b")
        }
    }

    // MARK: - Remote hosts

    @Test("Pairing a known host again updates it and keeps its trusted certificate")
    func savedHostsMerge() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("remote_hosts.json")
        let controller = RemoteHostController(management: RemoteManagementService(), savedHostsURL: url)
        var host = SavedRemoteHost(
            id: "1", hostName: "Pi", hostID: "h", daemonPeerID: "ABC", daemonFingerprint: "f",
            preferredTransport: .lanHTTPS, lanAddress: "10.0.0.2:8749",
            pinnedTLSFingerprint: "pin", lastConnectedAt: Date(timeIntervalSince1970: 1_000)
        )
        controller.upsertSavedHost(host)
        host.id = "2"
        host.hostName = "Studio Pi"
        host.daemonPeerID = "abc"
        host.pinnedTLSFingerprint = nil
        controller.upsertSavedHost(host)
        #expect(controller.savedHosts.count == 1)

        let reloaded = RemoteHostController(management: RemoteManagementService(), savedHostsURL: url)
        #expect(reloaded.savedHosts.map(\.hostName) == ["Studio Pi"])
        #expect(reloaded.savedHosts.first?.pinnedTLSFingerprint == "pin")
    }

    @Test("A failed write leaves the previously trusted host intact")
    func failedSavedHostUpdate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = RemoteHostController(management: RemoteManagementService(), savedHostsURL: folder)
        var host = SavedRemoteHost(hostName: "Studio", daemonPeerID: "ABC", pinnedTLSFingerprint: "original")
        controller.savedHosts = [host]
        host.pinnedTLSFingerprint = "replacement"
        #expect(!controller.upsertSavedHost(host))
        #expect(controller.savedHosts.first?.pinnedTLSFingerprint == "original")
    }

    // MARK: - Network links

    @Test("Network settings saved by earlier versions still load")
    func linksLoadStoredKeys() throws {
        try withDefaults { defaults in
            defaults.set(1, forKey: "AfterTalkGUI.NetworkAccessMode")
            defaults.set("eth1", forKey: "AfterTalkGUI.DefaultInterface")
            defaults.set(Data(#"["eth0"]"#.utf8), forKey: "AfterTalkGUI.OffInterfaces")
            defaults.set("7", forKey: "AfterTalkGUI.LocalNode")
            defaults.set(false, forKey: "AfterTalkGUI.EnableLToUDP")
            defaults.set(true, forKey: "AfterTalkGUI.EnableTashTalk")
            defaults.set("/dev/ttyUSB0", forKey: "AfterTalkGUI.TashTalkDevice")
            let links = NetworkLinks(defaults: defaults)
            #expect(links.accessMode == .direct)
            #expect(links.defaultInterface == "eth1")
            #expect(links.offInterfaces == ["eth0"])
            #expect(links.localNodeNumber == 7)
            #expect(!links.enableLToUDP)
            #expect(links.tashTalkInterface == TashTalkConstants.interfaceString(device: "/dev/ttyUSB0"))
        }
    }

    @Test("Without saved settings, every network is on, also LocalTalk over UDP")
    func linksDefaults() throws {
        try withDefaults { defaults in
            let links = NetworkLinks(defaults: defaults)
            #expect(links.accessMode == .automatic)
            #expect(links.offInterfaces.isEmpty)
            #expect(links.enableLToUDP)
            #expect(links.tashTalkInterface == nil)
        }
    }

    @Test("A network that is turned off stays off, and a new one is on")
    func networksOff() throws {
        try withDefaults { defaults in
            let links = NetworkLinks(defaults: defaults)
            var changes = 0
            links.onChange = { _ in changes += 1 }
            links.interfaces = ["eth0", "eth1"]
            links.setOn("eth0", false)
            #expect(links.browsedEthernetInterfaces == ["eth1"])
            #expect(links.defaultInterface == "eth1")
            links.interfaces = ["eth1"]
            links.interfaces = ["eth0", "eth1", "eth2"]
            #expect(links.browsedEthernetInterfaces == ["eth1", "eth2"])
            links.setOn(LToUDPConstants.interfaceString(), false)
            #expect(links.enabledNetworks == ["eth1", "eth2"])
            let address = AppleTalkAddress(network: 65280, node: 1, socket: 250)
            #expect(throws: StartProblem.self) { try links.checkIsOn(.appleTalk(EtherTalkLink(interface: "eth0"), address)) }
            #expect(throws: StartProblem.self) { try links.checkIsOn(.appleTalk(LToUDPLink(), address)) }
            try links.checkIsOn(.appleTalk(EtherTalkLink(interface: "eth1"), address))
            try links.checkIsOn(.tcp(host: "127.0.0.1", port: 548))
            #expect(NetworkLinks(defaults: defaults).offInterfaces == ["eth0"])
            #expect(!NetworkLinks(defaults: defaults).enableLToUDP)
            links.setOn("eth0", true)
            links.setOn("eth0", true)
            #expect(links.browsedEthernetInterfaces == ["eth0", "eth1", "eth2"])
            #expect(changes == 3)

            // The web demo's own network.
            links.interfaces = ["wasm0"]
            links.setOn("wasm0", false)
            #expect(links.browsedEthernetInterfaces == ["wasm0"])
        }
    }

    @Test("The local node is saved only while it is a node number")
    func localNode() throws {
        try withDefaults { defaults in
            let links = NetworkLinks(defaults: defaults)
            links.setLocalNode("x42")
            #expect(links.localNodeNumber == 42)
            links.setLocalNode("255")
            #expect(!links.isLocalNodeValid)
            #expect(links.localNodeNumber == 1)
            #expect(NetworkLinks(defaults: defaults).localNode == "42")
        }
    }

    // MARK: - Chooser

    @Test("A saved server that is on the network is listed once, whatever the network", arguments: [
        "eth0", LToUDPLink().interface, TashTalkLink(device: "/dev/ttyUSB0").interface, AURPLink(peerHost: "192.0.2.1").interface,
    ])
    func savedServerListedOnce(interface: String) throws {
        let transport = try #require(AppleTalkLinks.link(interface: interface)).typeName
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = SavedServerStore(fileURL: folder.appendingPathComponent("servers.json"))
        saved.seedDemo([SavedServer(
            name: "Quadra", transportType: transport, host: "1.2.128", port: 0, interface: interface,
            isGuest: true, username: "", lastVolume: ""
        )])
        let discovery = ServerDiscovery()
        let chooser = ChooserServers(discovery: discovery, saved: saved)
        #expect(chooser.rows.count == 2)
        discovery.nbp.afpServers = [.init(
            object: "Quadra", type: "AFPServer", zone: "*", network: 1, node: 2, socket: 128, interface: interface
        )]
        #expect(chooser.rows.count == 2)
        #expect(chooser.rows.last?.liveDisplayName == "Quadra")
        #expect(chooser.savedServer(for: discovery.nbp.afpServers[0]) != nil)

        // Found over TCP/IP too, it can still be reached over AppleTalk, at the address it has now.
        discovery.nbp.afpServers = [.init(
            object: "Quadra", type: "AFPServer", zone: "*", network: 1, node: 9, socket: 128, interface: interface
        )]
        discovery.slp.servers = [SLPAFPServer(
            id: "slp", serviceName: "Quadra", host: "10.0.0.2", port: 548, url: "afp://10.0.0.2", slpVersion: .v2,
            supportedUAMs: [], supportedAFPVersions: [], hasCompatibleUAM: true
        )]
        #expect(chooser.rows.count == 3)
        guard case .discovered(let server)? = chooser.rows.last else { Issue.record("no AppleTalk row"); return }
        #expect(server.node == 9)
        saved.seedDemo([])
        #expect(chooser.rows.count == 2, "TCP/IP alone is enough for a server that is not saved")
    }

    @Test("A saved AppleTalk server is found by its name at its new address, never by its old address alone")
    func savedServerMoved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SavedServerStore(fileURL: folder.appendingPathComponent("servers.json"))
        let quadra = SavedServer(
            name: "Quadra", transportType: "ethertalk", host: "1.2.128", port: 0, interface: "eth0",
            isGuest: true, username: "", lastVolume: ""
        )
        store.seedDemo([quadra])
        let discovery = ServerDiscovery()
        let chooser = ChooserServers(discovery: discovery, saved: store)
        func server(_ name: String, zone: String = "*", node: UInt8) -> AfterTalkGUI.DiscoveredServer {
            .init(object: name, type: "AFPServer", zone: zone, network: 1, node: node, socket: 128, interface: "eth0")
        }
        discovery.nbp.afpServers = [server("Plus", node: 2), server("Quadra", node: 9)]
        #expect(chooser.savedServer(for: discovery.nbp.afpServers[0]) == nil)
        #expect(chooser.address(of: quadra) == AppleTalkAddress(network: 1, node: 9, socket: 128))
        discovery.nbp.afpServers = [server("Quadra", zone: "A", node: 8), server("Quadra", zone: "B", node: 9)]
        #expect(chooser.address(of: quadra) == nil)
        discovery.nbp.afpServers.append(server("Quadra", zone: "C", node: 2))
        #expect(chooser.address(of: quadra)?.node == 2)
    }

    @Test("A saved AppleTalk server belongs to one zone, and its list row and saved login go together")
    func savedServerInZone() throws {
        func quadra(zone: String?) -> SavedServer {
            SavedServer(
                name: "Quadra", transportType: "ethertalk", host: "1.2.128", port: 0, interface: "eth0", zone: zone,
                isGuest: false, username: zone ?? "nobody", lastVolume: ""
            )
        }
        let (office, lab) = (quadra(zone: "Office"), quadra(zone: "Lab"))
        #expect(office.key != lab.key)
        #expect(quadra(zone: "*").key == quadra(zone: nil).key)

        let app = AppState(isInteractiveMockMode: true)
        func server(zone: String, node: UInt8) -> AfterTalkGUI.DiscoveredServer {
            .init(object: "Quadra", type: "AFPServer", zone: zone, network: 1, node: node, socket: 128, interface: "eth0")
        }
        func savedUser(_ server: AfterTalkGUI.DiscoveredServer) throws -> String? {
            app.savedLogin(for: try #require(app.serverSelection(for: server)))?.username
        }
        func savedRows() -> [String] {
            app.chooserServers.rows.compactMap { if case .saved(let saved) = $0 { saved.username } else { nil } }
        }
        // Both have new addresses.
        let found = [server(zone: "Office", node: 8), server(zone: "Lab", node: 9)]
        app.discovery.bonjour.servers = []
        app.discovery.slp.servers = []
        app.discovery.nbp.afpServers = found
        app.savedServerStore.seedDemo([office, lab])
        #expect(try savedUser(found[0]) == "Office")
        #expect(try savedUser(found[1]) == "Lab")
        #expect(savedRows().isEmpty)

        // Without a saved zone it could be either, also when only one zone is listed, so its row stays and no
        // password is filled in.
        app.savedServerStore.seedDemo([quadra(zone: nil)])
        #expect(try savedUser(found[0]) == nil)
        #expect(savedRows() == ["nobody"])
        app.discovery.nbp.afpServers = [found[0]]
        #expect(try savedUser(found[0]) == nil)
        #expect(savedRows() == ["nobody"])

        // On a network without zones, names are unique.
        let alone = server(zone: "*", node: 8)
        app.discovery.nbp.afpServers = [alone]
        #expect(try savedUser(alone) == "nobody")
        #expect(savedRows().isEmpty)
    }

    @Test("Printers with one name in two zones stay two, and keep their own settings")
    func printersInTwoZones() {
        let service = PrintSharingService()
        service.airPrintPrinters = []
        func printer(zone: String, network: UInt16, node: UInt8) -> AfterTalkGUI.DiscoveredServer {
            .init(object: "LaserWriter", type: "LaserWriter", zone: zone, network: network, node: node, socket: 129, interface: "en0")
        }
        let office = printer(zone: "Office", network: 1, node: 5), lab = printer(zone: "Lab", network: 2, node: 9)
        service.mergeDiscoveredPrinters([office])
        service.airPrintPrinters[0].enabled = true
        service.mergeDiscoveredPrinters([office, lab])
        #expect(service.airPrintPrinters.map(\.zone) == ["Office", "Lab"])
        #expect(service.airPrintPrinters.map(\.enabled) == [true, false])
        service.mergeDiscoveredPrinters([printer(zone: "Office", network: 1, node: 77), lab])
        #expect(service.airPrintPrinters.map(\.address) == ["1.77.129", "2.9.129"])
    }

    @Test("An IPv6 address gets brackets in a URL")
    func lanAddress() {
        #expect(RemoteHostController.lanAddress(host: "Host.local", port: 9443) == "host.local:9443")
        #expect(RemoteHostController.lanAddress(host: "192.0.2.1", port: 9443) == "192.0.2.1:9443")
        #expect(RemoteHostController.lanAddress(host: "FD00::1", port: 9443) == "[fd00::1]:9443")
        #expect(RemoteHostController.lanAddress(host: "[fd00::1]", port: 9443) == "[fd00::1]:9443")
    }

    #if os(Linux)
    @Test("Autostart names a program that is still there after a restart")
    func autostartProgram() {
        func program(_ argument: String, _ executable: String, _ environment: [String: String] = [:]) -> String {
            PlatformBridge.autostartProgram(startedAs: argument, executable: executable, environment: environment)
        }
        #expect(program("AfterTalkGUI", "/usr/bin/AfterTalkGUI") == "AfterTalkGUI")
        #expect(program("/opt/aftertalk/AfterTalkGUI", "/opt/aftertalk/AfterTalkGUI") == "/opt/aftertalk/AfterTalkGUI")
        #expect(program("./AfterTalkGUI", "/home/me/AfterTalkGUI") == "/home/me/AfterTalkGUI")
        let image = ["APPIMAGE": "/home/me/AfterTalk.AppImage", "APPDIR": "/tmp/.mount_a"]
        #expect(program("/tmp/.mount_a/usr/bin/AfterTalkGUI", "/tmp/.mount_a/usr/bin/AfterTalkGUI", image)
            == "/home/me/AfterTalk.AppImage")
        #expect(program("/usr/bin/AfterTalkGUI", "/usr/bin/AfterTalkGUI", image) == "/usr/bin/AfterTalkGUI",
                "started from another program's AppImage")
    }
    #endif

    @Test("A file in use is not reported as a full disk")
    func fileErrors() {
        for code in [-5006, -5010] {
            #expect(PlatinumForm.friendlyError("AFP error \(code): x").contains("in use"))
        }
        #expect(PlatinumForm.friendlyError("AFP error -5008: Disk full").contains("free space"))
    }

    @Test("The Chooser keeps its selection when the list changes, and lists each server once")
    func chooserSelection() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let discovery = ServerDiscovery()
        let chooser = ChooserServers(
            discovery: discovery, saved: SavedServerStore(fileURL: folder.appendingPathComponent("servers.json"))
        )
        func found(_ name: String, node: UInt8) -> AfterTalkGUI.DiscoveredServer {
            .init(object: name, type: "AFPServer", zone: "*", network: 1, node: node, socket: 128)
        }
        discovery.nbp.afpServers = [found("Quadra", node: 2)]
        chooser.selectedIndex = 0
        #expect(chooser.selectedRow == nil, "A section header cannot be selected")
        chooser.selectedIndex = 1
        #expect(chooser.selectedRow?.liveDisplayName == "Quadra")

        discovery.nbp.afpServers.append(found("Classic", node: 3))
        chooser.reconcileSelection()
        #expect(chooser.selectedIndex == 2)
        #expect(chooser.selectedRow?.liveDisplayName == "Quadra")

        discovery.slp.servers = [SLPAFPServer(
            id: "slp", serviceName: "Quadra", host: "10.0.0.2", port: 548, url: "afp://10.0.0.2", slpVersion: .v2,
            supportedUAMs: [], supportedAFPVersions: [], hasCompatibleUAM: true
        )]
        #expect(chooser.rows.filter { $0.liveDisplayName == "Quadra" }.count == 1)

        discovery.slp.servers = []
        discovery.nbp.afpServers = []
        chooser.reconcileSelection()
        #expect(chooser.selectedIndex == -1)
        #expect(chooser.rows.isEmpty)
    }

    // MARK: - Peers, tunnels and monitors

    @Test("A pasted TURN address fills in its own fields")
    func turnAddress() async throws {
        try await keepingSettings {
            let peers = P2PService()
            peers.turnHost = "turn:eve:p%40ss@relay.example:5349"
            peers.splitTURNAddress()
            #expect([peers.turnHost, peers.turnPort, peers.turnUsername, peers.turnPassword]
                == ["relay.example", "5349", "eve", "p@ss"])
            #expect(peers.turnError.isEmpty)
            peers.turnPort = "99999"
            #expect(!peers.turnError.isEmpty)
            peers.turnPort = ""
            peers.turnHost = "turn:eve:secret@two words"
            #expect(!peers.turnError.isEmpty && !peers.turnError.contains("secret"))
            #expect(peers.turnHostWithoutLogin == "two words", "Only this is saved in the preferences")
            peers.turnHost = ""
            peers.turnRelayOnly = true
            #expect(!peers.turnError.isEmpty)
        }
    }

    @Test("The Chooser searches an AURP tunnel on its own local port")
    func tunnelPort() async throws {
        try await keepingSettings {
            let app = AppState()
            app.routerService.ports = []
            app.routerService.addAURPTunnel(peer: "127.0.0.1:25387", localPort: "25388")
            #expect(app.browseInterfaces.contains { $0.contains("25388") })
        }
    }

    @Test("Cleared messages of the helper do not come back")
    func clearedLog() {
        func row(_ text: String, _ date: Date) -> HelperLogRow {
            HelperLogRow(timestamp: date, level: "info", category: "test", message: text)
        }
        let monitor = HelperMonitorService()
        let old = row("old", Date(timeIntervalSinceNow: -5))
        monitor.show([old])
        monitor.clearLogs()
        monitor.show([old, row("new", Date(timeIntervalSinceNow: 5))])
        #expect(monitor.logs.map(\.message) == ["new"])
    }

    @Test("The packet monitor can show only ADSP or only DDP", arguments: ["ADSP", "DDP"])
    func packetFilter(name: String) throws {
        let monitor = AppleTalkPacketMonitorService()
        try monitor.showOnly([name.lowercased()])
        #expect(monitor.enabledProtocols.map(\.displayLabel) == [name])
    }

    @Test("TLS bridge rules that were all deleted stay deleted")
    func noTLSRules() throws {
        try withDefaults { defaults in
            let proxy = RetroProxyService()
            proxy.tlsRules = []
            RetroProxyService.settings.save(proxy, to: defaults)
            let next = RetroProxyService()
            next.tlsRules = TLSBridgePreset.defaultRules()
            RetroProxyService.settings.load(into: next, from: defaults)
            #expect(next.tlsRules.isEmpty)
        }
    }

    @Test("NetBoot stores an address only if the user entered one")
    func netBootAddress() throws {
        try withDefaults { defaults in
            @MainActor func afterRelaunch(_ service: NetBootSharingService) -> NetBootSharingService {
                NetBootSharingService.settings.save(service, to: defaults)
                let next = NetBootSharingService(persistsSettings: false)
                NetBootSharingService.settings.load(into: next, from: defaults)
                return next
            }
            let netBoot = NetBootSharingService(persistsSettings: false)
            #expect(netBoot.serverIPText == NetBootSharingService.defaultServerIP)
            #expect(afterRelaunch(netBoot).serverIPText == netBoot.detectedServerIP)
            let data = try #require(defaults.data(forKey: "AfterTalkGUI.NetBootConfig.v1"))
            let stored = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(stored["serverIPText"] as? String == "")

            netBoot.serverIPText = "10.99.0.5"
            netBoot.detectServerIP()
            #expect(afterRelaunch(netBoot).serverIPText == "10.99.0.5")
        }
    }
}
