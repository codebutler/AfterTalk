import Foundation
import AppleTalkCore

@objc protocol EtherTalkHelperProtocol {
    func open(interface: String, promiscuous: Bool, reply: @escaping (Bool, String?) -> Void)
    func close(reply: @escaping () -> Void)
    func send(frame: Data, reply: @escaping (Bool, String?) -> Void)
    func readOnce(reply: @escaping (Data?, String?) -> Void)
    func setLocalAddress(network: UInt16, node: UInt8, reply: @escaping (Bool, String?) -> Void)
    func sendDDP(
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        reply: @escaping (Bool, String?) -> Void
    )
    func readDDP(reply: @escaping (AppleTalkDatagram?, String?) -> Void)
}

@MainActor
final class EtherTalkHelper: NSObject, EtherTalkHelperProtocol, NSXPCListenerDelegate {
    private var service: LocalAppleTalkService?

    nonisolated func open(interface: String, promiscuous: Bool, reply: @escaping (Bool, String?) -> Void) {
        // XPC reply blocks are safe to call from any context
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Bool, String?) -> Void).self)
        Task { @MainActor in
            do {
                let service = LocalAppleTalkService()
                try await service.open(interface: interface, promiscuous: promiscuous)
                self.service = service
                sendableReply(true, nil)
            } catch {
                sendableReply(false, String(describing: error))
            }
        }
    }

    nonisolated func close(reply: @escaping () -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable () -> Void).self)
        Task { @MainActor in
            await service?.close()
            service = nil
            sendableReply()
        }
    }

    nonisolated func send(frame: Data, reply: @escaping (Bool, String?) -> Void) {
        reply(false, "Raw frame send is not available in local service mode.")
    }

    nonisolated func readOnce(reply: @escaping (Data?, String?) -> Void) {
        reply(nil, "Raw frame read is not available in local service mode.")
    }

    nonisolated func setLocalAddress(network: UInt16, node: UInt8, reply: @escaping (Bool, String?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Bool, String?) -> Void).self)
        Task { @MainActor in
            do {
                try await service?.setLocalAddress(network: network, node: node)
                sendableReply(true, nil)
            } catch {
                sendableReply(false, String(describing: error))
            }
        }
    }

    nonisolated func sendDDP(
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        reply: @escaping (Bool, String?) -> Void
    ) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Bool, String?) -> Void).self)
        Task { @MainActor in
            guard let service else {
                sendableReply(false, "AppleTalk service not available")
                return
            }
            do {
                let destination = AppleTalkAddress(network: destinationNet, node: destinationNode, socket: destinationSocket)
                try await service.sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
                sendableReply(true, nil)
            } catch {
                sendableReply(false, String(describing: error))
            }
        }
    }

    nonisolated func readDDP(reply: @escaping (AppleTalkDatagram?, String?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (AppleTalkDatagram?, String?) -> Void).self)
        Task { @MainActor in
            guard let service else {
                sendableReply(nil, "AppleTalk service not available")
                return
            }
            do {
                let datagram = try await service.readDDP()
                sendableReply(datagram, nil)
            } catch {
                sendableReply(nil, String(describing: error))
            }
        }
    }

    nonisolated func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let interface = NSXPCInterface(with: EtherTalkHelperProtocol.self)
        newConnection.exportedInterface = interface
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }

}
