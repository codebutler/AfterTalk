// MCPResourceRegistrar.swift
// AfterTalkMCP
//
// Registers static `aftertalk://` resources and parameterized URI templates
// on `MCP.Server`, providing subscribable read-only live state across all
// AfterTalk subsystems.

#if !os(WASI)
import Foundation
public import MCP

/// Registers all `aftertalk://` resources and URI templates on `MCP.Server`.
public enum MCPResourceRegistrar {
    public static func registerAll(on server: Server, backend: any AfterTalkMCPBackend) async {
        await registerResources(on: server, backend: backend)
        await registerTemplates(on: server, backend: backend)
    }

    private static func registerResources(on server: Server, backend: any AfterTalkMCPBackend) async {
        let standalone = backend.standalone
        let profiles = standalone.configuration.enabledProfiles

        await addJSON(
            to: server,
            name: "capabilities",
            uri: "aftertalk://capabilities",
            title: "AfterTalk MCP Capabilities",
            description: "Runtime mode (gui-attached vs standalone), enabled profiles, platform, supported transports, and version."
        ) {
            await backend.capabilitiesSnapshot()
        }

        await addJSON(
            to: server,
            name: "interfaces",
            uri: "aftertalk://interfaces",
            title: "Network Interfaces & Serial Devices",
            description: "Local Ethernet interfaces, BPF/AF_PACKET/XPC status, and USB serial devices (TashTalk & ARAP)."
        ) {
            await standalone.listInterfaces()
        }

        await addJSON(
            to: server,
            name: "saved-servers",
            uri: "aftertalk://saved-servers",
            title: "Saved AFP Servers",
            description: "Sanitized SavedServerStore entries (never includes passwords)."
        ) {
            await standalone.savedServersSnapshot()
        }

        await addJSON(
            to: server,
            name: "sessions",
            uri: "aftertalk://sessions",
            title: "Active AFP Sessions",
            description: "Open AFP sessions, open volumes, and active AFP Attention shutdown warning state."
        ) {
            await backend.sessionsSnapshot()
        }

        await addJSON(
            to: server,
            name: "transfers",
            uri: "aftertalk://transfers",
            title: "Active & Recent File Transfers",
            description: "Live byte progress, throughput, and completion history for afp_transfer uploads and downloads."
        ) {
            await standalone.transfersSnapshot()
        }

        await addJSON(
            to: server,
            name: "services",
            uri: "aftertalk://services",
            title: "Managed AfterTalk Services",
            description: "Running and configured AfterTalk daemons across all 10 service kinds."
        ) {
            await backend.listServices(kind: nil)
        }

        // Captured packets, as `talk_packets` shows them (``MCPConfiguration/allowsConnections``).
        if standalone.configuration.allowsConnections {
            await addJSON(
                to: server,
                name: "packets",
                uri: "aftertalk://packets",
                title: "Live AppleTalk Packet Monitor",
                description: "Packet Monitor capture state, filters, selected_packet_id (when GUI-attached), and recent summaries."
            ) {
                await backend.packetsResourceSnapshot()
            }
        }

        await addJSON(
            to: server,
            name: "network-topology",
            uri: "aftertalk://network/topology",
            title: "AppleTalk Network Topology",
            description: "Unified InterPoll-style snapshot of zones, discovered entities, router tables, MacIP leases, and P2P peers."
        ) {
            await standalone.networkTopologySnapshot()
        }

        await server.addResource(Resource(
            name: "install-aftertalk-chat",
            uri: ClassicChatInstallGuide.resourceURI,
            title: "Install AfterTalk Chat on a Classic Mac",
            description: "Steps for an AI assistant to get AfterTalk Chat (System 6 to Mac OS 9), copy it to a classic Mac with the tools of this server, open it and join a room.",
            mimeType: "text/markdown"
        )) { _ in
            ReadResource.Result(contents: [
                .text(ClassicChatInstallGuide.text, uri: ClassicChatInstallGuide.resourceURI, mimeType: "text/markdown"),
            ])
        }

        if profiles.contains(.p2p) {
            await addJSON(
                to: server,
                name: "p2p-state",
                uri: "aftertalk://p2p/state",
                title: "Peer Sharing State",
                description: "Local peer code/fingerprint, visibility, trusted peers, pending requests, and directory cache."
            ) {
                try await backend.p2pStatus(includeDirectory: true, query: nil, accessFilter: nil)
            }
        }

        if profiles.contains(.gui) {
            await addJSON(
                to: server,
                name: "gui-state",
                uri: "aftertalk://gui/state",
                title: "AfterTalk Generic State Tree",
                description: "Full snapshot of the running AfterTalk desktop app state."
            ) {
                try await backend.guiGetState(path: nil)
            }
        }
    }

    /// Registers the resources whose address has parts that the client fills in.
    private static func registerTemplates(on server: Server, backend: any AfterTalkMCPBackend) async {
        let standalone = backend.standalone
        let profiles = standalone.configuration.enabledProfiles

        await addJSONTemplate(
            to: server,
            uriTemplate: "aftertalk://sessions/{session_id}/messages",
            name: "session-messages",
            title: "AFP Session Server Messages & Notices",
            description: "Login greeting, live AFP server broadcast messages, and ASP/DSI Attention shutdown warnings."
        ) { vars in
            let sid = vars["session_id"] ?? ""
            return try await standalone.sessionMessagesSnapshot(sessionID: sid)
        }

        await addJSONTemplate(
            to: server,
            uriTemplate: "aftertalk://services/{service_id}/snapshot",
            name: "service-snapshot",
            title: "Managed Service Live Snapshot",
            description: "Detailed typed runtime snapshot for one managed AfterTalk service."
        ) { vars in
            let sid = vars["service_id"] ?? ""
            return try await backend.serviceStatus(serviceID: sid)
        }

        // Captured packets, as `talk_packets` shows them (``MCPConfiguration/allowsConnections``).
        if standalone.configuration.allowsConnections {
            await addJSONTemplate(
                to: server,
                uriTemplate: "aftertalk://packets/{packet_id}",
                name: "packet-detail",
                title: "Captured Packet Detail",
                description: "Full protocol dissection and redacted hex/ASCII dump for one captured AppleTalk packet."
            ) { vars in
                let pid = vars["packet_id"] ?? ""
                return try await backend.queryPackets(
                    packetID: pid,
                    protocols: nil,
                    search: nil,
                    source: nil,
                    destination: nil,
                    sinceID: nil,
                    limit: 1,
                    includeDetails: true,
                    includeHex: true,
                    redactCredentials: true
                )
            }
        }

        if profiles.contains(.gui) {
            await addJSONTemplate(
                to: server,
                uriTemplate: "aftertalk://gui/state/{+path}",
                name: "gui-state-slice",
                title: "AfterTalk State Tree Slice",
                description: "JSON-pointer slice of any namespace in the AfterTalk desktop app."
            ) { vars in
                let path = vars["path"]
                return try await backend.guiGetState(path: path)
            }
        }

        _ = try? await server.addResourceTemplate(Resource.Template(
            uriTemplate: "aftertalk://afp/{session_id}/{volume}/{+path}",
            name: "afp-file",
            title: "Remote AFP File Contents",
            description: "Read-only data fork of a file on an open AFP session.",
            mimeType: "text/plain"
        )) { uri, vars, _ in
            let sid = vars["session_id"] ?? ""
            let vol = vars["volume"]?.removingPercentEncoding ?? vars["volume"]
            let path = vars["path"]?.removingPercentEncoding ?? "/"
            return Self.fileContents(try await standalone.readWholeFile(.afp(sessionID: sid, volume: vol, path: path)), uri: uri)
        }

        _ = try? await server.addResourceTemplate(Resource.Template(
            uriTemplate: "aftertalk://diskimage/{encoded_path}/{+inner_path}",
            name: "diskimage-file",
            title: "HFS Disk Image File Contents",
            description: "Read-only file inside a local HFS / Disk Copy 4.2 / NDIF disk image.",
            mimeType: "text/plain"
        )) { uri, vars, _ in
            let imagePath = vars["encoded_path"]?.removingPercentEncoding ?? ""
            let innerPath = vars["inner_path"]?.removingPercentEncoding ?? "/"
            return Self.fileContents(try await standalone.readWholeFile(.diskImage(source: .local(path: imagePath), path: innerPath)), uri: uri)
        }
    }

    /// Registers a resource that answers with `payload` as JSON.
    private static func addJSON(
        to server: Server,
        name: String,
        uri: String,
        title: String,
        description: String,
        payload: @escaping @Sendable () async throws -> Value
    ) async {
        let resource = Resource(name: name, uri: uri, title: title, description: description, mimeType: jsonType)
        await server.addResource(resource) { _ in
            let json = MCPValueCodec.encodePrettyJSON(try await payload())
            return ReadResource.Result(contents: [.text(json, uri: uri, mimeType: jsonType)])
        }
    }

    /// Registers a template that answers with `payload` as JSON. `payload` gets the parts of the address.
    private static func addJSONTemplate(
        to server: Server,
        uriTemplate: String,
        name: String,
        title: String,
        description: String,
        payload: @escaping @Sendable ([String: String]) async throws -> Value
    ) async {
        _ = try? await server.addResourceTemplate(Resource.Template(
            uriTemplate: uriTemplate,
            name: name,
            title: title,
            description: description,
            mimeType: jsonType
        )) { uri, vars, _ in
            let json = MCPValueCodec.encodePrettyJSON(try await payload(vars))
            return ReadResource.Result(contents: [.text(json, uri: uri, mimeType: jsonType)])
        }
    }

    private static let jsonType = "application/json"

    private static func fileContents(_ file: (data: Data, text: String?), uri: String) -> ReadResource.Result {
        if let text = file.text {
            return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "text/plain")])
        }
        return ReadResource.Result(contents: [.binary(file.data, uri: uri, mimeType: "application/octet-stream")])
    }
}
#endif
