// LANHandler.swift
// AfterTalkHelper

import AppleTalkCore
import Foundation
import Logging
import Shared
import Utilities

/// Raw Ethernet for MacIP connected directly to the network, for one XPC connection. `LocalLANPort` limits
/// what can be sent and received.
final class LANHandler: NSObject, AfterTalkLANProtocol, Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.lan")
    private let onOpened: @Sendable (String) -> Void
    private let onClosed: @Sendable () -> Void
    private let port = Locked<LocalLANPort?>(nil)

    init(onOpened: @escaping @Sendable (String) -> Void, onClosed: @escaping @Sendable () -> Void) {
        self.onOpened = onOpened
        self.onClosed = onClosed
    }

    deinit { port.withLock { $0 }?.closeNow() }

    /// Puts `new` in the place of the open port and closes that one.
    private func replace(with new: LocalLANPort?) -> Bool {
        let old = port.withLock { port -> LocalLANPort? in
            defer { port = new }
            return port
        }
        old?.closeNow()
        return old != nil
    }

    private func open() throws -> LocalLANPort {
        guard let port = port.withLock({ $0 }) else { throw AppleTalkIOError.deviceClosed }
        return port
    }

    func openLAN(interface: String, reply: @escaping @Sendable ((any Error)?) -> Void) {
        do {
            _ = replace(with: try LocalLANPort(interface: interface))
            logger.info("Opened \(interface) for MacIP")
            onOpened(interface)
            reply(nil)
        } catch {
            logger.error("Can't open \(interface) for MacIP: \(error)")
            reply(xpcError(error))
        }
    }

    func setLANAddresses(_ addresses: [NSNumber], reply: @escaping @Sendable ((any Error)?) -> Void) {
        do {
            try open().receive(for: addresses.map(\.uint32Value))
            reply(nil)
        } catch {
            reply(xpcError(error))
        }
    }

    func sendLANFrame(_ frame: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        do {
            try open().write(frame)
            reply(nil)
        } catch {
            reply(xpcError(error))
        }
    }

    func receiveLANFrames(reply: @escaping @Sendable ([Data]?, (any Error)?) -> Void) {
        Task {
            do {
                reply(try await open().receive(), nil)
            } catch {
                reply(nil, xpcError(error))
            }
        }
    }

    func closeLAN(reply: @escaping @Sendable ((any Error)?) -> Void) {
        if replace(with: nil) { onClosed() }
        reply(nil)
    }

    /// XPC can only carry an `NSError` whose contents it knows, so the text goes along on its own.
    private func xpcError(_ error: any Error) -> NSError {
        NSError(
            domain: "com.codebutler.aftertalk.helper.lan", code: 1,
            userInfo: [NSLocalizedDescriptionKey: (error as? any LocalizedError)?.errorDescription ?? "\(error)"]
        )
    }
}
