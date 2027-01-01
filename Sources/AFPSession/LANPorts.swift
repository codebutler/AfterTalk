// LANPorts.swift
// AFPSession

#if !os(WASI)
import AFPProtocol
public import AppleTalkCore

/// Opens the local network for MacIP, when Macs are connected directly to it.
public enum LANPorts {
    public static func open(_ interface: String, mode: RuntimeMode) async throws -> any LANPort {
        #if os(macOS)
        if mode == .xpc { return try await XPCLANPort(interface: interface) }
        #endif
        return try LocalLANPort(interface: interface)
    }
}
#endif
