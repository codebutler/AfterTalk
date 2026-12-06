// XPCNetworkTransport.swift
// Shared
//
// NSSecureCoding wrapper for NetworkTransport enum for XPC serialization

import Foundation

#if os(macOS)
/// NSSecureCoding wrapper for NetworkTransport to pass over XPC
@objc(XPCNetworkTransport)
public final class XPCNetworkTransport: NSObject, NSSecureCoding, @unchecked Sendable {
    /// The underlying transport enum
    public let transport: NetworkTransport

    public init(_ transport: NetworkTransport) {
        self.transport = transport
        super.init()
    }

    // MARK: - NSSecureCoding

    public static var supportsSecureCoding: Bool { true }

    private enum CaseID: Int {
        case tcp = 0
        case etherTalk = 1
        case udp = 2
    }

    public func encode(with coder: NSCoder) {
        switch transport {
        case .tcp(let host, let port):
            coder.encode(CaseID.tcp.rawValue, forKey: "case")
            coder.encode(host, forKey: "host")
            coder.encode(Int(port), forKey: "port")
        case .etherTalk(let interface):
            coder.encode(CaseID.etherTalk.rawValue, forKey: "case")
            coder.encode(interface, forKey: "interface")
        case .udp(let bindAddress, let port):
            coder.encode(CaseID.udp.rawValue, forKey: "case")
            coder.encode(bindAddress, forKey: "bindAddress")
            coder.encode(Int(port), forKey: "port")
        }
    }

    public required init?(coder: NSCoder) {
        guard coder.containsValue(forKey: "case") else { return nil }
        let caseValue = coder.decodeInteger(forKey: "case")
        guard let caseID = CaseID(rawValue: caseValue) else { return nil }

        switch caseID {
        case .tcp:
            guard let host = coder.decodeObject(of: NSString.self, forKey: "host") as String?,
                  coder.containsValue(forKey: "port"),
                  let port = UInt16(exactly: coder.decodeInteger(forKey: "port")) else { return nil }
            self.transport = .tcp(host: host, port: port)
        case .etherTalk:
            guard let interface = coder.decodeObject(of: NSString.self, forKey: "interface") as String? else { return nil }
            self.transport = .etherTalk(interface: interface)
        case .udp:
            guard let bindAddress = coder.decodeObject(of: NSString.self, forKey: "bindAddress") as String?,
                  coder.containsValue(forKey: "port"),
                  let port = UInt16(exactly: coder.decodeInteger(forKey: "port")) else { return nil }
            self.transport = .udp(bindAddress: bindAddress, port: port)
        }
        super.init()
    }

    // MARK: - Convenience

    public override var description: String {
        transport.description
    }
}
#endif
