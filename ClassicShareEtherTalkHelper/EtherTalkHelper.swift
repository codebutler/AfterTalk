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

final class EtherTalkHelper: NSObject, EtherTalkHelperProtocol, NSXPCListenerDelegate {
    private var service: LocalAppleTalkService?

    func open(interface: String, promiscuous: Bool, reply: @escaping (Bool, String?) -> Void) {
        Task {
            do {
                let service = LocalAppleTalkService()
                try await service.open(interface: interface, promiscuous: promiscuous)
                self.service = service
                reply(true, nil)
            } catch {
                reply(false, String(describing: error))
            }
        }
    }

    func close(reply: @escaping () -> Void) {
        Task {
            await service?.close()
            service = nil
            reply()
        }
    }

    func send(frame: Data, reply: @escaping (Bool, String?) -> Void) {
        reply(false, "Raw frame send is not available in local service mode.")
    }

    func readOnce(reply: @escaping (Data?, String?) -> Void) {
        reply(nil, "Raw frame read is not available in local service mode.")
    }

    func setLocalAddress(network: UInt16, node: UInt8, reply: @escaping (Bool, String?) -> Void) {
        Task {
            do {
                try await service?.setLocalAddress(network: network, node: node)
                reply(true, nil)
            } catch {
                reply(false, String(describing: error))
            }
        }
    }

    func sendDDP(
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        reply: @escaping (Bool, String?) -> Void
    ) {
        Task {
            guard let service else {
                reply(false, "AppleTalk service not available")
                return
            }
            do {
                let destination = AppleTalkAddress(network: destinationNet, node: destinationNode, socket: destinationSocket)
                try await service.sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
                reply(true, nil)
            } catch {
                reply(false, String(describing: error))
            }
        }
    }

    func readDDP(reply: @escaping (AppleTalkDatagram?, String?) -> Void) {
        Task {
            guard let service else {
                reply(nil, "AppleTalk service not available")
                return
            }
            do {
                let datagram = try await service.readDDP()
                reply(datagram, nil)
            } catch {
                reply(nil, String(describing: error))
            }
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let interface = NSXPCInterface(with: EtherTalkHelperProtocol.self)
        newConnection.exportedInterface = interface
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }

}
