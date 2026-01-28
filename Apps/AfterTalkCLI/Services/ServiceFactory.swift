// ServiceFactory.swift
// AfterTalkCLI
//
// Factory function for creating ServiceFactory implementations.
// The ServiceFactory protocol is defined in Libraries/AFPSession.

import Foundation
import AFPSession

/// Factory function to create appropriate service factory for mode
func createServiceFactory(mode: RuntimeMode, receiveInterface: String?) -> ServiceFactory {
    switch mode {
    case .standalone:
        return StandaloneServiceFactory(receiveInterface: receiveInterface)
    case .xpc:
        #if os(macOS)
        return XPCServiceFactory()
        #else
        // XPC not available on Linux - fall back to standalone
        return StandaloneServiceFactory(receiveInterface: receiveInterface)
        #endif
    }
}
