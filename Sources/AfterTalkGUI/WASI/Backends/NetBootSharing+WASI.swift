// NetBootSharing+WASI.swift
// AfterTalkGUI
//
// The browser demo shows the NetBoot settings, but cannot run the server: a page has no UDP
// sockets for BSDP and TFTP, and no folder of disk images.

#if os(WASI)

import NetBootServer

extension NetBootSharingService {
    static let isSupported = false
    static let defaultServerIP = "127.0.0.1"
    static func defaultFolder(_ name: String) -> String { "" }

    func rescanImages() {}
    func reloadImages() async -> [NetBootImageSet] { [] }

    func start(availableInterfaces: [String] = [], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        errorMessage = "NetBoot Server requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        isRunning = false
        isStarting = false
        statusMessage = "NetBoot Server is off."
    }
}

#endif
