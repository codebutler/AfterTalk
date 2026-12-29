// AfterTalkMCPBackend.swift
// AfterTalkMCP
//
// Core backend protocol unifying headless StandaloneMCPBackend and live
// AfterTalkGUI GUIMCPBackend, plus generic MCPInspectable GUI state protocol
// and JSON / CallTool.Result encoding helpers.

#if !os(WASI)
public import Foundation
public import MCP
import AppleTalkCore
import AFPProtocol
import AFPSession
import AFPServer
import AfterTalkClient
import AppleTalkP2P
import ClassicMacArchives
import PAPProtocol
import PPCToolbox
import Shared
import Utilities

// MARK: - Generic Platinum GUI Inspection Protocol

/// Protocol adopted by `AfterTalkGUI` subsystems (`AppState`, `BrowserSession`,
/// Chooser, Settings, Packet Monitor, Services, etc.) so new screens appear
/// automatically under `aftertalk://gui/state/{namespace}` with zero new `gui_*` tools.
@MainActor
public protocol MCPInspectable: AnyObject {
    /// Top-level key inside the generic `aftertalk://gui/state` JSON tree.
    var mcpNamespace: String { get }
    /// Returns a JSON-encodable snapshot of this subsystem's live state.
    func mcpSnapshotValue() -> Value
}

// MARK: - JSON / MCP.Value Conversion Helpers

/// Helper utilities for converting between `Encodable`/`Decodable` Swift models,
/// `MCP.Value`, and dual `CallTool.Result` responses (`structuredContent` + `TextContent`).
public enum MCPValueCodec {
    private static let iso8601Encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static let prettyEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()

    private static let iso8601Decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    /// Encodes any `Encodable` value into an `MCP.Value`.
    public static func encodeValue<T: Encodable>(_ item: T) -> Value {
        guard let data = try? iso8601Encoder.encode(item),
              let val = try? JSONDecoder().decode(Value.self, from: data) else {
            return .null
        }
        return val
    }

    /// Encodes any `Encodable` value into a pretty-printed UTF-8 JSON string.
    public static func encodePrettyJSON<T: Encodable>(_ item: T) -> String {
        guard let data = try? prettyEncoder.encode(item),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Decodes an arguments dictionary (`[String: Value]`) into a strongly typed `Decodable` struct.
    public static func decodeArguments<T: Decodable>(_ type: T.Type, from arguments: [String: Value]) throws -> T {
        let data = try JSONEncoder().encode(Value.object(arguments))
        return try iso8601Decoder.decode(T.self, from: data)
    }

    /// Builds a standard dual-format `CallTool.Result` with both `structuredContent`
    /// and a concise human/LLM-readable `TextContent` block (plus optional multimodal media blocks).
    public static func result<T: Encodable>(
        _ payload: T,
        summary: String? = nil,
        extraContent: [Tool.Content] = []
    ) -> CallTool.Result {
        let structured = encodeValue(payload)
        let text = summary ?? encodePrettyJSON(payload)
        var blocks: [Tool.Content] = [.text(text)]
        blocks.append(contentsOf: extraContent)
        return CallTool.Result(content: blocks, structuredContent: structured, isError: false)
    }

    /// Walks a JSON-pointer / slash-or-dot path inside an `MCP.Value` tree.
    public static func slice(_ root: Value, path: String?) -> Value? {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty, rawPath != "/" else {
            return root
        }
        let cleaned = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
        let segments = cleaned.split(whereSeparator: { $0 == "/" || $0 == "." }).map(String.init)
        var current = root
        for seg in segments {
            switch current {
            case .object(let dict):
                guard let next = dict[seg] else { return nil }
                current = next
            case .array(let arr):
                guard let idx = Int(seg), idx >= 0, idx < arr.count else { return nil }
                current = arr[idx]
            default:
                return nil
            }
        }
        return current
    }
}

// MARK: - Unified Backend Protocol

/// Backend interface abstracting headless ``StandaloneMCPBackend`` and live
/// `AfterTalkGUI` `GUIMCPBackend`. All MCP tools, resources, and prompts call
/// exclusively through this protocol so CLI and GUI share 100% of tool logic.
public protocol AfterTalkMCPBackend: Sendable {
    var configuration: MCPConfiguration { get }
    var eventBus: MCPEventBus { get }
    var coordinator: MachineCoordinator { get }

    // MARK: Capabilities & Discovery
    func capabilitiesSnapshot() async -> Value
    func listInterfaces() async -> Value
    func savedServersSnapshot() async -> Value
    func listZones(transport: TransportSpec?, localOnly: Bool, timeoutSeconds: Double) async throws -> Value
    func discoverNetwork(
        transport: TransportSpec?,
        nbpObject: String?,
        nbpType: String?,
        zone: String?,
        probeAFP: Bool,
        groupByMachine: Bool,
        timeoutSeconds: Double,
        gamesOnly: Bool
    ) async throws -> Value
    func probeTarget(
        target: String,
        transport: TransportSpec?,
        checks: [String]?,
        pingCount: Int,
        payloadSize: Int,
        deep: Bool,
        username: String?,
        password: String?
    ) async throws -> Value
    func networkTopologySnapshot() async -> Value

    // MARK: Packet Inspector
    func sniffPackets(
        transport: TransportSpec?,
        protocols: [String]?,
        maxPackets: Int,
        durationSeconds: Double,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value
    func queryPackets(
        packetID: String?,
        protocols: [String]?,
        search: String?,
        source: String?,
        destination: String?,
        sinceID: UInt64?,
        limit: Int,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value
    func decodeRawPacket(data: String, layer: String, redactCredentials: Bool) throws -> Value
    func packetsResourceSnapshot() async -> Value

    // MARK: AFP Sessions, Files & Classic Mac Inspection (Unified FileTarget)
    func sessionsSnapshot() async -> Value
    func sessionMessagesSnapshot(sessionID: String) async throws -> Value
    func transfersSnapshot() async -> Value
    func connectAFP(
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool?,
        openInGUI: Bool,
        uam: String?
    ) async throws -> Value
    func changeAFPPassword(
        savedServer: String?,
        transport: TransportSpec?,
        username: String,
        oldPasswordEnv: String?,
        newPasswordEnv: String?,
        uam: String?
    ) async throws -> Value
    func disconnectAFP(sessionID: String) async throws -> Value
    func manageVolumes(
        sessionID: String,
        action: String,
        volume: String?,
        volumePasswordEnv: String?
    ) async throws -> Value
    func listFiles(target: FileTarget, includeHidden: Bool) async throws -> Value
    func statFile(target: FileTarget, includeRecursiveSize: Bool) async throws -> Value
    func readFile(
        target: FileTarget,
        fork: String,
        encoding: String,
        offset: Int?,
        length: Int?
    ) async throws -> Value
    func writeFile(
        sessionID: String,
        volume: String?,
        path: String,
        content: String,
        encoding: String,
        fileType: String?,
        creator: String?,
        overwrite: Bool,
        createParents: Bool
    ) async throws -> Value
    func transferFile(
        source: FileTarget,
        destination: FileTarget,
        preserveMetadata: Bool,
        createParents: Bool,
        clearHasBeenInited: Bool,
        progress: MCPProgressReporter?
    ) async throws -> Value
    func manageEntry(
        sessionID: String,
        action: String,
        path: String,
        destination: String?,
        volume: String?,
        recursive: Bool
    ) async throws -> Value
    func macMetadata(
        action: String,
        target: FileTarget,
        fileType: String?,
        creator: String?
    ) async throws -> Value
    func listResources(target: FileTarget, resourceType: String?) async throws -> Value
    func readResource(
        target: FileTarget,
        resourceType: String,
        resourceID: Int16,
        format: String
    ) async throws -> (payload: Value, mediaContent: [Tool.Content])
    func getIcon(
        target: FileTarget?,
        sessionID: String?,
        creator: String?,
        fileType: String?,
        size: Int
    ) async throws -> (payload: Value, pngData: Data)
    func encodeArchive(
        source: FileTarget,
        outputLocalPath: String,
        format: String,
        macBinaryVersion: Int?
    ) async throws -> Value
    func unpackArchive(
        source: FileTarget,
        destination: FileTarget?,
        maxDepth: Int,
        maxTotalBytes: Int64,
        maxFileCount: Int,
        unpackDiskImages: Bool,
        unpackZip: Bool,
        strictDepth: Bool,
        dryRun: Bool,
        wrapMultipleRoots: Bool,
        clearHasBeenInited: Bool,
        createParents: Bool
    ) async throws -> Value
    func decodeMedia(
        target: FileTarget,
        format: String,
        cardIndex: Int,
        includeScripts: Bool,
        includeImage: Bool,
        includePartOverlays: Bool
    ) async throws -> (payload: Value, mediaContent: [Tool.Content])

    // MARK: Network Time Client (TimeLord ATP + SNTP UDP 123)
    func queryTime(
        protocolMode: String,
        target: String?,
        transport: TransportSpec?,
        zone: String?,
        port: UInt16?,
        ntpVersion: UInt8?,
        localTime: Bool,
        timeoutSeconds: Double
    ) async throws -> Value

    // MARK: Printing Client
    func queryPrinters(
        printer: String?,
        transport: TransportSpec?,
        zone: String?,
        printerTypes: [String]?,
        queryStatus: Bool
    ) async throws -> Value
    func sendPrintJob(
        printer: String,
        localPath: String?,
        textContent: String?,
        postscriptContent: String?,
        printerType: String?,
        transport: TransportSpec?,
        zone: String?,
        color: Bool
    ) async throws -> Value
    func laserWriterUtility(
        printer: String,
        action: String,
        params: [String: Value]?,
        transport: TransportSpec?,
        zone: String?
    ) async throws -> Value

    // MARK: Unified Managed Service Lifecycle (All 10 Daemons)
    func listServices(kind: String?) async -> Value
    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value
    func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value
    func serviceStatus(serviceID: String) async throws -> Value
    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value

    // MARK: P2P Trusted Peers (AppleTalkP2P)
    func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value
    func p2pConfigure(params: [String: Value]) async throws -> Value
    func p2pPeerAction(
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value

    // MARK: OS Mounts (AFPFuse / FSKit)
    func listMounts() async -> Value
    func mountVolume(
        mountPoint: String,
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool
    ) async throws -> Value
    func unmountVolume(mountPoint: String) async throws -> Value

    // MARK: Remote Classic Mac Control (PPCToolbox + ANA)
    func ppcListPorts(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value
    func ppcGetDictionary(
        target: String,
        portName: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        language: Int16
    ) async throws -> Value
    func ppcSendEvent(
        target: String,
        portName: String,
        eventClass: String,
        eventID: String,
        parameters: [String: Value]?,
        waitReply: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value
    func applescriptRun(
        script: String,
        defaultTarget: String?,
        zone: String?,
        checkOnly: Bool,
        timeoutSeconds: Double,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value

    func anaDiscover(
        transport: TransportSpec?,
        host: String?,
        port: UInt16?,
        zone: String?,
        timeoutSeconds: Double
    ) async throws -> Value
    func anaCommand(
        target: String?,
        action: String,
        anaSessionID: String?,
        params: [String: Value]?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value
    func anaScreenshot(
        target: String?,
        anaSessionID: String?,
        controlMode: Bool,
        keepSession: Bool,
        refresh: Bool,
        useTileProtocol: Bool?,
        timeoutSeconds: Double,
        maxWidth: Int?,
        maxHeight: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> (payload: Value, pngData: Data)
    func anaInput(
        target: String?,
        anaSessionID: String?,
        action: String,
        x: Int?,
        y: Int?,
        toX: Int?,
        toY: Int?,
        steps: Int?,
        key: String?,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        keepSession: Bool,
        maxWidth: Int?,
        maxHeight: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?)
    func anaShareScreen(
        target: String?,
        anaSessionID: String?,
        source: String?,
        listSources: Bool,
        imagePath: String?,
        imageBase64: String?,
        displayIndex: Int?,
        displayName: String?,
        windowID: String?,
        windowTitle: String?,
        mode: String?,
        fps: Double?,
        durationSeconds: Double,
        scaleToFit: Bool,
        keepSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value
    func anaCopyItems(
        target: String?,
        anaSessionID: String?,
        localPaths: [String],
        destination: String?,
        conflictPolicy: String?,
        copyAndOpen: Bool,
        unwrapArchives: Bool,
        fileType: String?,
        creator: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value
    func anaQuitApps(
        target: String?,
        anaSessionID: String?,
        appName: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value
    func anaAnnounceAudio(
        target: String?,
        anaSessionID: String?,
        filePath: String?,
        chime: Bool,
        toneHz: Double?,
        durationSeconds: Double?,
        codec: String?,
        sampleRateHz: Double?,
        gain: Double?,
        paceRealTime: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value
    func anaChat(
        action: String,
        target: String?,
        anaSessionID: String?,
        message: String?,
        adminName: String?,
        sinceSequence: UInt64?,
        waitSeconds: Double?,
        disconnectSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value

    // MARK: Timbuktu Pro Remote Screen, Control & FlashNotes
    func timbuktuDiscover(
        transport: TransportSpec?,
        zone: String?,
        timeoutSeconds: Double
    ) async throws -> Value
    func timbuktuInfo(
        target: String,
        service: String?,
        transport: TransportSpec?,
        timeoutSeconds: Double
    ) async throws -> Value
    func timbuktuScreenshot(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        settleMilliseconds: Int?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data)
    func timbuktuInput(
        target: String,
        action: String,
        x: Int?,
        y: Int?,
        key: String?,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?)
    func timbuktuFlashNote(
        target: String,
        message: String,
        attachments: [String]?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value

    // MARK: Bidirectional Classic Mac Clipboard (PPC Program Linking & Timbuktu Pro Service 4)
    func ppcClipboardGet(
        target: String,
        portName: String?,
        requestedType: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?)
    func ppcClipboardSet(
        target: String,
        portName: String?,
        text: String?,
        imagePath: String?,
        imageBase64: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value
    func timbuktuClipboardGet(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?)
    func timbuktuClipboardSet(
        target: String,
        text: String?,
        imagePath: String?,
        imageBase64: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value

    // MARK: Generic Platinum GUI Bridge (only active when GUI-attached)
    func guiGetState(path: String?) async throws -> Value
    func guiDispatch(action: String, params: [String: Value]?) async throws -> Value
    func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data)

    // MARK: Channel-Aware Software Updates
    func appUpdateCheck(channel: String?, manifestURL: String?) async throws -> Value

    // MARK: Clean Shutdown
    func shutdown() async
}

// MARK: - Backwards-Compatible Default Parameter Overloads

public extension AfterTalkMCPBackend {
    func connectAFP(
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool?,
        openInGUI: Bool
    ) async throws -> Value {
        try await connectAFP(
            savedServer: savedServer,
            transport: transport,
            credentials: credentials,
            volume: volume,
            readOnly: readOnly,
            openInGUI: openInGUI,
            uam: nil
        )
    }

    func encodeArchive(
        source: FileTarget,
        outputLocalPath: String,
        format: String
    ) async throws -> Value {
        try await encodeArchive(
            source: source,
            outputLocalPath: outputLocalPath,
            format: format,
            macBinaryVersion: nil
        )
    }

    func unpackArchive(
        source: FileTarget,
        destination: FileTarget? = nil,
        maxDepth: Int = 4,
        maxTotalBytes: Int64 = 256 * 1024 * 1024,
        maxFileCount: Int = 4096,
        unpackDiskImages: Bool = true,
        unpackZip: Bool = true,
        strictDepth: Bool = false,
        dryRun: Bool = false,
        wrapMultipleRoots: Bool = true,
        clearHasBeenInited: Bool = false,
        createParents: Bool = true
    ) async throws -> Value {
        try await unpackArchive(
            source: source,
            destination: destination,
            maxDepth: maxDepth,
            maxTotalBytes: maxTotalBytes,
            maxFileCount: maxFileCount,
            unpackDiskImages: unpackDiskImages,
            unpackZip: unpackZip,
            strictDepth: strictDepth,
            dryRun: dryRun,
            wrapMultipleRoots: wrapMultipleRoots,
            clearHasBeenInited: clearHasBeenInited,
            createParents: createParents
        )
    }

    func sendPrintJob(
        printer: String,
        localPath: String?,
        textContent: String?,
        postscriptContent: String?,
        printerType: String?,
        transport: TransportSpec?,
        zone: String?
    ) async throws -> Value {
        try await sendPrintJob(
            printer: printer,
            localPath: localPath,
            textContent: textContent,
            postscriptContent: postscriptContent,
            printerType: printerType,
            transport: transport,
            zone: zone,
            color: false
        )
    }

    func stopService(serviceID: String, graceSeconds: Int?) async throws -> Value {
        try await stopService(serviceID: serviceID, graceSeconds: graceSeconds, message: nil)
    }

    func appUpdateCheck(channel: String?, manifestURL: String?) async throws -> Value {
        var channelOverride: InstallChannel?
        if let rawChannel = channel, !rawChannel.isEmpty {
            guard let parsed = InstallChannel(identifier: rawChannel) else {
                let valid = InstallChannel.allCases.map(\.rawValue).joined(separator: ", ")
                throw AfterTalkMCPError.invalidArgument("Unknown channel '\(rawChannel)'. Valid values: \(valid)")
            }
            channelOverride = parsed
        }
        var urlOverride: URL?
        if let rawURL = manifestURL, !rawURL.isEmpty {
            if rawURL.hasPrefix("/") {
                urlOverride = URL(fileURLWithPath: rawURL)
            } else if let parsed = URL(string: rawURL), parsed.scheme != nil {
                urlOverride = parsed
            } else {
                throw AfterTalkMCPError.invalidArgument("Invalid manifest_url '\(rawURL)'")
            }
        }
        let probe = InstallChannelProbe.current()
        let bundleShort = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let config = UpdateCheckConfiguration.current(
            probe: probe,
            infoDictionaryVersion: bundleShort,
            channelOverride: channelOverride,
            manifestURLOverride: urlOverride
        )
        let service = UpdateCheckService(configuration: config)
        let status = await service.check(trigger: .manual, automaticChecksEnabled: true)
        let report = UpdateCheckReport(
            status: status,
            detection: config.detection,
            current: config.currentVersion,
            appImagePath: config.appImagePath
        )
        return MCPValueCodec.encodeValue(report)
    }

    func ppcGetDictionary(
        target: String,
        portName: String,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        try await ppcGetDictionary(
            target: target,
            portName: portName,
            transport: transport,
            credentials: credentials,
            language: 0
        )
    }

    func anaInput(
        target: String?,
        anaSessionID: String?,
        action: String,
        x: Int?,
        y: Int?,
        toX: Int?,
        toY: Int?,
        steps: Int?,
        key: String?,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        keepSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        try await anaInput(
            target: target,
            anaSessionID: anaSessionID,
            action: action,
            x: x,
            y: y,
            toX: toX,
            toY: toY,
            steps: steps,
            key: key,
            text: text,
            modifiers: modifiers,
            captureScreenshot: captureScreenshot,
            settleMilliseconds: settleMilliseconds,
            keepSession: keepSession,
            maxWidth: nil,
            maxHeight: nil,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func ppcClipboardGet(
        target: String,
        portName: String?,
        requestedType: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        throw AfterTalkMCPError.notSupported("ppc_clipboard_get is not implemented on this backend.")
    }

    func ppcClipboardSet(
        target: String,
        portName: String?,
        text: String?,
        imagePath: String?,
        imageBase64: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        throw AfterTalkMCPError.notSupported("ppc_clipboard_set is not implemented on this backend.")
    }

    func timbuktuClipboardGet(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        throw AfterTalkMCPError.notSupported("timbuktu_clipboard_get is not implemented on this backend.")
    }

    func timbuktuClipboardSet(
        target: String,
        text: String?,
        imagePath: String?,
        imageBase64: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        throw AfterTalkMCPError.notSupported("timbuktu_clipboard_set is not implemented on this backend.")
    }

    func decodeMedia(
        target: FileTarget,
        format: String,
        cardIndex: Int,
        includeScripts: Bool,
        includeImage: Bool,
        includePartOverlays: Bool
    ) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        throw AfterTalkMCPError.notSupported("mac_decode_media is not implemented on this backend.")
    }
}
#endif
