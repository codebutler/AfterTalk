// MCPPromptRegistrar.swift
// AfterTalkMCP
//
// Registers all 8 reusable Classic Macintosh workflow MCP Prompts.

#if !os(WASI)
import Foundation
public import MCP

/// Registers guided Classic Mac MCP prompts on `MCP.Server`.
public enum MCPPromptRegistrar {
    public static func registerAll(on server: Server) async {
        await server.addPrompt(Prompt(
            name: "explore_appletalk_network",
            title: "Explore AppleTalk Network",
            description: "Discover AppleTalk zones, NBP/Bonjour/SLP/P2P entities, probe servers, and build a Chooser/InterPoll topology map.",
            arguments: [
                Prompt.Argument(name: "interface", description: "Optional Ethernet interface (e.g. en0, vmenet0) or transport hint"),
            ]
        )) { args, _ in
            let ifaceHint = args["interface"].map { " focusing on interface/transport '\($0)'" } ?? ""
            return GetPrompt.Result(
                messages: [.user("""
                Explore my AppleTalk & Classic Mac network\(ifaceHint):
                1. Call `talk_list_interfaces` to inspect available Ethernet & USB serial transports.
                2. Call `talk_zones` to discover routers and AppleTalk zones.
                3. Call `talk_discover` with `nbp_type: "="` and `group_by_machine: true` to discover AFP servers, LaserWriters, PPCToolBox hosts, TimeLord servers, Bonjour, SLP, and P2P peers.
                4. Call `talk_probe` on notable hosts to verify UAMs, AFP versions, and AEP latency.
                5. Present a clean Chooser/InterPoll summary table grouped by zone and machine.
                """)],
                description: "Guided AppleTalk network discovery"
            )
        }

        await server.addPrompt(Prompt(
            name: "inspect_classic_mac_app",
            title: "Inspect Classic Mac Application",
            description: "Inspect a Classic Mac application's FinderInfo, vers/SIZE/BNDL/FREF/PICT/snd resources, and extract its icon.",
            arguments: [
                Prompt.Argument(name: "session_id", description: "Open AFP session ID (or omit for local path)"),
                Prompt.Argument(name: "path", description: "Path to the Classic Mac app or file", isRequired: true),
            ]
        )) { args, _ in
            let path = args["path"] ?? ""
            let sid = args["session_id"].map { " on AFP session '\($0)'" } ?? ""
            return GetPrompt.Result(
                messages: [.user("""
                Inspect the Classic Mac file at '\(path)'\(sid):
                1. Call `afp_stat` to inspect fork sizes, HFS Type/Creator, and Finder flags.
                2. Call `mac_list_resources` to enumerate its resource fork map.
                3. Read key metadata resources via `mac_read_resource`: `'vers'` (ID 1/2), `'SIZE'` (ID -1), `'BNDL'`, `'STR '`, and any `'PICT'` or `'snd '` resources.
                4. Call `mac_get_icon` to display its 32x32 Classic Mac icon.
                5. Summarize the app's version, memory requirements, supported document types, and architecture clues.
                """)],
                description: "Deep Classic Mac application inspection"
            )
        }

        await server.addPrompt(Prompt(
            name: "diagnose_appletalk_issue",
            title: "Diagnose AppleTalk Connectivity Issue",
            description: "Systematic AppleTalk/AFP diagnostics using interface checks, zones, AEP ping, and live Packet Monitor capture.",
            arguments: [
                Prompt.Argument(name: "symptom", description: "Observed failure or symptom", isRequired: true),
                Prompt.Argument(name: "target", description: "Optional target Mac name or address"),
            ]
        )) { args, _ in
            let symptom = args["symptom"] ?? ""
            let target = args["target"].map { " targeting '\($0)'" } ?? ""
            return GetPrompt.Result(
                messages: [.user("""
                Diagnose this AppleTalk/AFP issue\(target): "\(symptom)"
                1. Inspect `aftertalk://gui/state/diagnostics` (if GUI-attached) and `talk_list_interfaces`.
                2. Check router/zones (`talk_zones`) and run `talk_probe` on the target (NBP/AARP resolve + AEP ping + AFP status).
                3. Check `talk_packets(packet_id: "selected")` if a packet is selected in AfterTalk, or start `service_start(kind: "packet_monitor")`, reproduce the failing operation, and inspect filtered packets via `talk_packets`.
                4. Pinpoint the root cause (e.g. seed mismatch, missing AARP reply, UAM incompatibility, hop limit, NAT block) and recommend the exact fix.
                """)],
                description: "AppleTalk connectivity root-cause diagnosis"
            )
        }

        await server.addPrompt(Prompt(
            name: "install_vintage_software",
            title: "Install Vintage Mac Software",
            description: "Inspect a Classic Mac archive (.hqx/.bin/.sit/.dsk/.img), install directly onto a Classic Mac AFP volume with full dual-fork preservation, and optionally launch it.",
            arguments: [
                Prompt.Argument(name: "archive_path", description: "Local path to .sit/.hqx/.bin/.dsk/.img archive", isRequired: true),
                Prompt.Argument(name: "session_id", description: "Target Classic Mac AFP session ID", isRequired: true),
                Prompt.Argument(name: "destination", description: "Destination folder on the Classic Mac (e.g. /Applications)", isRequired: true),
            ]
        )) { args, _ in
            let archive = args["archive_path"] ?? ""
            let sid = args["session_id"] ?? ""
            let dest = args["destination"] ?? "/Applications"
            return GetPrompt.Result(
                messages: [.user("""
                Install vintage software from '\(archive)' onto AFP session '\(sid)' at '\(dest)':
                1. List the contents of '\(archive)' via `afp_ls` using a `disk_image` or `archive` FileTarget.
                2. Check volume free space (`afp_volumes(action: "stats")`) and verify destination folder.
                3. Copy/extract directly onto the Classic Mac via `afp_transfer` with `preserve_metadata: true`, `create_parents: true`, and `clear_has_been_inited: true` so Classic Finder registers BNDL/icons cleanly.
                4. Verify uploaded fork sizes & Type/Creator with `afp_stat`.
                5. If Program Linking is available, optionally launch the app (or restart after installing extensions/control panels) via `ppc_send_event`, and reveal the folder in AfterTalk via `gui_dispatch` if attached.
                """)],
                description: "End-to-end Classic Mac software installation"
            )
        }

        await server.addPrompt(Prompt(
            name: ClassicChatInstallGuide.promptName,
            title: "Install AfterTalk Chat on a Classic Mac",
            description: "Get AfterTalk Chat, AfterTalk's chat program for System 6 to Mac OS 9, copy it to a classic Mac with Network Assistant, File Sharing or a shared disk, open it and join a room.",
            arguments: [
                Prompt.Argument(name: "target", description: "Name or AppleTalk address of the Mac. Without it, the assistant looks for Macs on the network."),
                Prompt.Argument(name: "program_path", description: "Local path to AfterTalkChat.bin or AfterTalkChat.dsk. Without it, the assistant downloads or builds the program."),
                Prompt.Argument(name: "name", description: "Name to join a chat room with"),
            ]
        )) { args, _ in
            GetPrompt.Result(
                messages: [.user(.text(ClassicChatInstallGuide.prompt(
                    target: args["target"], programPath: args["program_path"], name: args["name"]
                )))],
                description: "Installation of AfterTalk Chat on a classic Mac"
            )
        }

        await server.addPrompt(Prompt(
            name: "bridge_local_macs_with_peer",
            title: "Bridge Local Macs with a P2P Peer",
            description: "Configure AfterTalk P2P Trusted Peers, share ACLs, and AppleTalk Router bridging.",
            arguments: [
                Prompt.Argument(name: "peer", description: "Peer code (aft1...), invite URI, or fingerprint prefix"),
            ]
        )) { args, _ in
            let peer = args["peer"].map { " with peer '\($0)'" } ?? ""
            return GetPrompt.Result(
                messages: [.user("""
                Set up P2P AppleTalk bridging\(peer):
                1. Call `p2p_status(include_directory: true)` to check local peer code, visibility, and trusted/pending peers.
                2. Establish or approve trust via `p2p_peer`, reviewing `apple_share`, `printing`, and `bridge_local_macs` permissions plus per-share ACLs (`share_overrides`).
                3. Check `service_list(kind: "router")` and verify local EtherTalk/LToUDP/TashTalk ports are bridged cleanly.
                """)],
                description: "P2P Trusted Peers & Router bridging workflow"
            )
        }

        await server.addPrompt(Prompt(
            name: "script_classic_mac_app",
            title: "Script a Classic Mac App via Program Linking",
            description: "Discover PPCToolBox ports, read an app's live AETE dictionary, and execute Remote Apple Events.",
            arguments: [
                Prompt.Argument(name: "target", description: "Classic Mac AppleTalk address/NBP name or eppc:// host", isRequired: true),
                Prompt.Argument(name: "goal", description: "What you want to automate on the Classic Mac", isRequired: true),
            ]
        )) { args, _ in
            let target = args["target"] ?? ""
            let goal = args["goal"] ?? ""
            return GetPrompt.Result(
                messages: [.user("""
                Automate Classic Mac '\(target)' to accomplish: "\(goal)"
                1. Call `ppc_list_ports` on '\(target)' to see running linkable applications.
                2. Call `ppc_get_dictionary` on the relevant application port to inspect its exact AETE suites, commands, and parameter codes.
                3. Call `ppc_send_event` with the discovered 4CC event class, event ID, and parameters, and report the decoded AEDesc reply.
                """)],
                description: "Remote Apple Events automation over Program Linking"
            )
        }

        await server.addPrompt(Prompt(
            name: "test_classic_mac_build",
            title: "Hardware-in-the-Loop Classic Mac Build & Test",
            description: "Retro68 / CodeWarrior dev-test loop: verify Mac liveness, upload build, launch remotely, and inspect logs.",
            arguments: [
                Prompt.Argument(name: "build_path", description: "Local path to compiled Classic Mac binary or .bin/.dsk", isRequired: true),
                Prompt.Argument(name: "target", description: "Target Classic Mac saved server or address", isRequired: true),
            ]
        )) { args, _ in
            let build = args["build_path"] ?? ""
            let target = args["target"] ?? ""
            return GetPrompt.Result(
                messages: [.user("""
                Run a hardware-in-the-loop test of '\(build)' on Classic Mac '\(target)':
                1. Call `talk_probe` on '\(target)' to confirm the Classic Mac is awake and responsive.
                2. Connect (`afp_connect`) and deploy '\(build)' via `afp_transfer` (`create_parents: true`, `preserve_metadata: true`).
                3. Launch the binary via `ppc_send_event` (`aevt`/`odoc` or `oapp`).
                4. Read any output or crash log files back via `afp_read_file` (with automatic MacRoman + CR normalization) and summarize pass/fail results.
                """)],
                description: "Hardware-in-the-loop Retro68 / CodeWarrior test workflow"
            )
        }
    }
}
#endif
