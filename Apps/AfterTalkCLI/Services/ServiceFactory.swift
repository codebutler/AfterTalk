// ServiceFactory.swift
// AfterTalkCLI
//
// Factory function for creating ServiceFactory implementations.
// The ServiceFactory protocol is defined in Libraries/AFPSession.

import Foundation
import AFPSession
import Shared

/// Factory function to create appropriate service factory for mode
func createServiceFactory(mode: RuntimeMode, receiveInterface: String?) throws -> ServiceFactory {
    switch mode {
    case .standalone:
        return StandaloneServiceFactory(receiveInterface: receiveInterface)
    case .xpc:
        #if os(macOS)
        return XPCServiceFactory()
        #else
        throw ServiceFactoryError.transportCreationFailed("--mode xpc is only supported on macOS")
        #endif
    }
}
