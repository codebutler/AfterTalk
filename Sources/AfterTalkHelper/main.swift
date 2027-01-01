// main.swift
// AfterTalkHelper
//
// Entry point for the unified AfterTalkHelper XPC service
// Handles both AFP/DSI (TCP) and EtherTalk (AppleTalk) operations

import Foundation
import Logging
import CrashReporting

let helperVersion = 11  // Increment when making changes to verify deployment

// Configure logging FIRST - before any Logger instances are created
// This installs our broadcast handler that sends to both OSLog and XPC subscribers
#if DEBUG
configureBroadcastLogging(level: .debug)
#else
configureBroadcastLogging(level: .info)
#endif

// Initialize privacy-preserving crash reporting (no-op when unconfigured, in DEBUG, or opted out)
CrashReportingService.shared.startIfAllowed(
    config: .forComponent(.helperDaemon)
)

let logger = Logger(label: "com.codebutler.aftertalk.helper.main")
logger.info("AfterTalkHelper v\(helperVersion) starting...")

let helper = AfterTalkHelper()

// Use machServiceName for launchd-registered service (accessible by FSKit extension)
logger.info("Creating mach service listener")
let listener = NSXPCListener(machServiceName: "com.codebutler.aftertalk.helper")

listener.delegate = helper
logger.info("Listener created, resuming...")
listener.resume()
logger.info("AfterTalkHelper v\(helperVersion) running")
RunLoop.current.run()
