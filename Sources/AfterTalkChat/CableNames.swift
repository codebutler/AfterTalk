// CableNames.swift
// AfterTalkChat
//
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (enumerators, p. 7-6)

import AppleTalkCore

extension AppleTalkServerSocket {
    /// Registers all the names of this socket, which only Macs on the same cable find.
    func registerNBPNames(_ names: [NBPName], for members: CableMembers) throws {
        // Each name of a socket has a number of its own (*Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-6).
        let names = names.enumerated().map { number, name in
            NBPRegisteredName(
                object: name.object, type: name.type, zone: name.zone, socket: boundAddress.socket,
                enumerator: UInt8(clamping: number), isForCableOnly: true
            )
        }
        try answerNBPLookups { request in
            let found = names.filter { $0.matches(object: request.object, type: request.type) }
            return !found.isEmpty && members.contains(request.network) ? found : []
        }
    }
}
