// ClassicChatInstallGuide.swift
// AfterTalkMCP
//
// How an AI assistant puts AfterTalk Chat (`classic/chat`) on a classic Mac with the tools of this server.
//
// Assistants differ in what they read, so the same steps are offered three ways: in short in the server's
// instructions, and in full as the prompt `install_aftertalk_chat` and the resource ``resourceURI``.
//
// `scripts/vm-lab/live_mcp_script.py` follows the three ways in `text` on an emulated Mac. Change them together.

#if !os(WASI)

/// The steps to install AfterTalk Chat on a classic Mac, written for an AI assistant.
enum ClassicChatInstallGuide {
    static let promptName = "install_aftertalk_chat"
    static let resourceURI = "aftertalk://guides/install-aftertalk-chat"

    /// The short form for the server's instructions. Some clients cut these off after 2 KB, so it has to stay
    /// short and near the top.
    static let summary = """
        To install AfterTalk Chat, our chat program for System 6 to Mac OS 9, on a classic Mac, follow the resource \
        `\(resourceURI)` (also the prompt `\(promptName)`). In short: get `AfterTalkChat.bin`, then \
        `ana_copy_items` with `copy_and_open: true` if the Mac has Network Assistant, or `afp_transfer` from an \
        `archive` target if it has File Sharing. Otherwise share `AfterTalkChat.dsk` with `service_start` \
        (`afp_server`) and ask the user to copy the program from it in the Chooser. Never copy the `.bin` itself \
        as a plain file: the Mac could not open it.
        """

    /// The whole guide, as Markdown.
    static let text = """
        # Install AfterTalk Chat on a classic Mac

        AfterTalk Chat is AfterTalk's own chat program for Macs with System 6 to Mac OS 9. It needs AppleTalk, and \
        nothing else has to be installed. Do as much as you can yourself. Ask the user only for passwords, for a \
        choice between several Macs, and for the steps that need hands on the Mac.

        ## 1. Find the Mac

        Call `talk_discover` with `nbp_type: "="` and `group_by_machine: true`, `ana_discover` and \
        `timbuktu_discover`. If they find nothing, pick a network with `talk_list_interfaces` and pass it as \
        `transport`. Pass the same `transport` to every later call. `service_start` takes it inside `config`; without \
        it, a service runs on Ethernet and LocalTalk over UDP, but not on a TashTalk adapter. What the Mac offers decides step 3:

        | The Mac shows | Use |
        | --- | --- |
        | `MLS 2.0`, or it is in the answer of `ana_discover` | A: Network Assistant |
        | `AFPServer` | B: File Sharing |
        | Neither, or the user has no password for it | C: a shared disk |

        ## 2. Get the program

        You need `AfterTalkChat.bin` (the program as MacBinary) for A and B, or `AfterTalkChat.dsk` (a floppy disk \
        image with the program on it) for C. Take the first source that works:

        1. Files the user already has.
        2. `AfterTalkChat-<version>.zip` from the newest release on https://github.com/codebutler/AfterTalk/releases \
        that has it. Unzip it. Version 1.1.0 and older don't have it.
        3. Build it from the source. This needs git and Docker:

        ```bash
        git clone --depth 1 https://github.com/codebutler/AfterTalk && cd AfterTalk
        docker run --rm --platform linux/amd64 -v "$PWD/classic:/src" -w /src ghcr.io/autc04/retro68 bash -c '
          cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \\
            -DCMAKE_TOOLCHAIN_FILE=/Retro68-build/toolchain/m68k-apple-macos/cmake/retro68.toolchain.cmake &&
          cmake --build build'
        ```

        The files are then in `classic/build`. If you can't download or build, ask the user to do it and to tell you \
        where the files are. Don't take the program from any other site.

        Check it with `afp_stat` and \
        `target: {"kind": "archive", "source": {"kind": "local", "path": "<path>/AfterTalkChat.bin"}}`: the type is \
        `APPL`, the creator is `ATch`, and the resource fork isn't empty. With only the disk image, check the \
        program on it with `target: {"kind": "disk_image", "source": {"kind": "local", "path": \
        "<path>/AfterTalkChat.dsk"}, "path": "/AfterTalkChat/AfterTalkChat"}` (the disk has the same name as the \
        program). This target also works as the source in B.

        ## 3. Copy it to the Mac and open it

        ### A. Network Assistant

        Ask the user for the Network Assistant password of the Mac. Then one call copies and opens the program:

        ```json
        ana_copy_items {"target": "<name or address>", "local_paths": ["<path>/AfterTalkChat.bin"],
          "destination": "desktop", "copy_and_open": true, "timeout_seconds": 60,
          "credentials": {"mode": "password", "password": "<password>"}}
        ```

        Look with `ana_screenshot`.

        ### B. File Sharing

        1. `afp_connect` with `transport.host` set to the address of the Mac's `AFPServer` from `talk_discover`, such \
        as `65280.42.251` (a name doesn't work here), and `credentials` with the user's name and password on the Mac. \
        A guest usually can't write.
        2. `afp_volumes` with `action: "list"`, and choose the hard disk.
        3. Copy the program. The source must be the `archive` target, or the `disk_image` target from step 2. \
        With the `.bin` as a `local` target, the Mac gets a file that it can't open:

        ```json
        afp_transfer {"source": {"kind": "archive", "source": {"kind": "local", "path": "<path>/AfterTalkChat.bin"}},
          "destination": {"kind": "afp", "session_id": "<id>", "volume": "<hard disk>", "path": "/AfterTalkChat"}}
        ```

        4. `afp_stat` on the copy must show type `APPL`, creator `ATch` and the same size of the resource fork. \
        Then call `afp_disconnect`.
        5. If the Mac also shows `PPCToolBox` (Program Linking, System 7 and later), open it with `applescript_run`, \
        `default_target` set to the Mac and the user's `credentials`. If that fails, ask the user to double-click \
        AfterTalkChat on the hard disk.

        ```applescript
        tell application "Finder" to open item "<hard disk>:AfterTalkChat"
        ```

        ### C. A shared disk

        ```json
        service_start {"kind": "afp_server",
          "config": {"server_name": "AfterTalk Chat Disk", "enable_tcp": false,
            "transport": <the same transport>, "volumes": [{"image_path": "<path>/AfterTalkChat.dsk"}]}}
        ```

        The disk is read-only, and guests may open it. It is shared only while this server runs. Then ask the user \
        to do this on the Mac:

        1. Open the Chooser in the Apple menu, turn AppleTalk on and click AppleShare.
        2. Select "AfterTalk Chat Disk", click OK, log in as Guest and open the disk AfterTalkChat.
        3. Drag the program AfterTalkChat from that disk to the hard disk, and double-click the copy.

        If `timbuktu_discover` found the Mac, you can do these steps yourself with `timbuktu_screenshot` and \
        `timbuktu_input`. When the user has the copy, call `service_stop`.

        If AppleShare is missing in the Chooser, as on many Macs with System 6, the user can write \
        `AfterTalkChat.dsk` to a floppy disk or open it in the emulator.

        ## 4. Join a room

        The program lists the rooms on the network after a few seconds. If there is none, offer to open one on this \
        computer, which also stays open only while this server runs:

        ```json
        service_start {"kind": "chat", "config": {"room": "Lounge", "transport": <the same transport>}}
        ```

        On the Mac, the user selects the room, types a name and clicks Join. With Network Assistant you can do it: \
        `ana_input` with `action: "type"` and the name, then `action: "key"`, `key: "return"` and \
        `capture_screenshot: true`.

        ## 5. Tell the user

        Say where the program is on the Mac, whether it is open, and which step is left for them, if any. Only say \
        that it works once a screenshot shows it or the user says so.

        To replace an older copy, quit it first. Then pass `conflict_policy: "replace"` to `ana_copy_items`, or \
        `overwrite: true` to `afp_transfer`.
        """

    /// What the prompt asks for: the user's choices, then the guide.
    static func prompt(target: String?, programPath: String?, name: String?) -> String {
        var lines = ["Install AfterTalk Chat on \(target.map { "the classic Mac '\($0)'" } ?? "my classic Mac") and open it."]
        if let programPath { lines.append("The program is already here: \(programPath)") }
        if let name { lines.append("Then join a chat room there with the name '\(name)'.") }
        return lines.joined(separator: "\n") + "\n\nFollow this guide:\n\n" + text
    }
}
#endif
