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
        let standalone = backend.standalone
        let profiles = standalone.configuration.enabledProfiles

        // MARK: - Static Resources

        await server.addResource(Resource(
            name: "capabilities",
            uri: "aftertalk://capabilities",
            title: "AfterTalk MCP Capabilities",
            description: "Runtime mode (gui-attached vs standalone), enabled profiles, platform, supported transports, and version.",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await backend.capabilitiesSnapshot())
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://capabilities", mimeType: "application/json")])
        }

        await server.addResource(Resource(
            name: "interfaces",
            uri: "aftertalk://interfaces",
            title: "Network Interfaces & Serial Devices",
            description: "Local Ethernet interfaces, BPF/AF_PACKET/XPC status, and USB serial devices (TashTalk & ARAP).",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await standalone.listInterfaces())
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://interfaces", mimeType: "application/json")])
        }

        await server.addResource(Resource(
            name: "saved-servers",
            uri: "aftertalk://saved-servers",
            title: "Saved AFP Servers",
            description: "Sanitized SavedServerStore entries (never includes passwords).",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await standalone.savedServersSnapshot())
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://saved-servers", mimeType: "application/json")])
        }

        await server.addResource(Resource(
            name: "sessions",
            uri: "aftertalk://sessions",
            title: "Active AFP Sessions",
            description: "Open AFP sessions, open volumes, and active AFP Attention shutdown warning state.",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await backend.sessionsSnapshot())
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://sessions", mimeType: "application/json")])
        }

        await server.addResource(Resource(
            name: "transfers",
            uri: "aftertalk://transfers",
            title: "Active & Recent File Transfers",
            description: "Live byte progress, throughput, and completion history for afp_transfer uploads and downloads.",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await standalone.transfersSnapshot())
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://transfers", mimeType: "application/json")])
        }

        await server.addResource(Resource(
            name: "services",
            uri: "aftertalk://services",
            title: "Managed AfterTalk Services",
            description: "Running and configured AfterTalk daemons across all 10 service kinds.",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await backend.listServices(kind: nil))
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://services", mimeType: "application/json")])
        }

        // Captured packets, as `talk_packets` shows them (``MCPConfiguration/allowsConnections``).
        if standalone.configuration.allowsConnections {
            await server.addResource(Resource(
                name: "packets",
                uri: "aftertalk://packets",
                title: "Live AppleTalk Packet Monitor",
                description: "Packet Monitor capture state, filters, selected_packet_id (when GUI-attached), and recent summaries.",
                mimeType: "application/json"
            )) { _ in
                let json = MCPValueCodec.encodePrettyJSON(await backend.packetsResourceSnapshot())
                return ReadResource.Result(contents: [.text(json, uri: "aftertalk://packets", mimeType: "application/json")])
            }
        }

        await server.addResource(Resource(
            name: "network-topology",
            uri: "aftertalk://network/topology",
            title: "AppleTalk Network Topology",
            description: "Unified InterPoll-style snapshot of zones, discovered entities, router tables, MacIP leases, and P2P peers.",
            mimeType: "application/json"
        )) { _ in
            let json = MCPValueCodec.encodePrettyJSON(await standalone.networkTopologySnapshot())
            return ReadResource.Result(contents: [.text(json, uri: "aftertalk://network/topology", mimeType: "application/json")])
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
            await server.addResource(Resource(
                name: "p2p-state",
                uri: "aftertalk://p2p/state",
                title: "P2P Trusted Peers State",
                description: "Local peer code/fingerprint, visibility, trusted peers, pending requests, and directory cache.",
                mimeType: "application/json"
            )) { _ in
                let val = try await backend.p2pStatus(includeDirectory: true, query: nil, accessFilter: nil)
                let json = MCPValueCodec.encodePrettyJSON(val)
                return ReadResource.Result(contents: [.text(json, uri: "aftertalk://p2p/state", mimeType: "application/json")])
            }
        }

        if profiles.contains(.gui) {
            await server.addResource(Resource(
                name: "gui-state",
                uri: "aftertalk://gui/state",
                title: "AfterTalk Generic State Tree",
                description: "Full snapshot of the running AfterTalk desktop app state.",
                mimeType: "application/json"
            )) { _ in
                let val = try await backend.guiGetState(path: nil)
                let json = MCPValueCodec.encodePrettyJSON(val)
                return ReadResource.Result(contents: [.text(json, uri: "aftertalk://gui/state", mimeType: "application/json")])
            }
        }

        // MARK: - Parameterized Resource Templates

        _ = try? await server.addResourceTemplate(Resource.Template(
            uriTemplate: "aftertalk://sessions/{session_id}/messages",
            name: "session-messages",
            title: "AFP Session Server Messages & Notices",
            description: "Login greeting, live AFP server broadcast messages, and ASP/DSI Attention shutdown warnings.",
            mimeType: "application/json"
        )) { uri, vars, _ in
            let sid = vars["session_id"] ?? ""
            let val = try await standalone.sessionMessagesSnapshot(sessionID: sid)
            return ReadResource.Result(contents: [.text(MCPValueCodec.encodePrettyJSON(val), uri: uri, mimeType: "application/json")])
        }

        _ = try? await server.addResourceTemplate(Resource.Template(
            uriTemplate: "aftertalk://services/{service_id}/snapshot",
            name: "service-snapshot",
            title: "Managed Service Live Snapshot",
            description: "Detailed typed runtime snapshot for one managed AfterTalk service.",
            mimeType: "application/json"
        )) { uri, vars, _ in
            let sid = vars["service_id"] ?? ""
            let val = try await backend.serviceStatus(serviceID: sid)
            return ReadResource.Result(contents: [.text(MCPValueCodec.encodePrettyJSON(val), uri: uri, mimeType: "application/json")])
        }

        // Captured packets, as `talk_packets` shows them (``MCPConfiguration/allowsConnections``).
        if standalone.configuration.allowsConnections {
            _ = try? await server.addResourceTemplate(Resource.Template(
                uriTemplate: "aftertalk://packets/{packet_id}",
                name: "packet-detail",
                title: "Captured Packet Detail",
                description: "Full protocol dissection and redacted hex/ASCII dump for one captured AppleTalk packet.",
                mimeType: "application/json"
            )) { uri, vars, _ in
                let pid = vars["packet_id"] ?? ""
                let val = try await backend.queryPackets(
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
                return ReadResource.Result(contents: [.text(MCPValueCodec.encodePrettyJSON(val), uri: uri, mimeType: "application/json")])
            }
        }

        if profiles.contains(.gui) {
            _ = try? await server.addResourceTemplate(Resource.Template(
                uriTemplate: "aftertalk://gui/state/{+path}",
                name: "gui-state-slice",
                title: "AfterTalk State Tree Slice",
                description: "JSON-pointer slice of any namespace in the AfterTalk desktop app.",
                mimeType: "application/json"
            )) { uri, vars, _ in
                let path = vars["path"]
                let val = try await backend.guiGetState(path: path)
                return ReadResource.Result(contents: [.text(MCPValueCodec.encodePrettyJSON(val), uri: uri, mimeType: "application/json")])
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

    private static func fileContents(_ file: (data: Data, text: String?), uri: String) -> ReadResource.Result {
        if let text = file.text {
            return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "text/plain")])
        }
        return ReadResource.Result(contents: [.binary(file.data, uri: uri, mimeType: "application/octet-stream")])
    }
}
#endif
