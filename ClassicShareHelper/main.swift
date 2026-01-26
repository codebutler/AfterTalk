// main.swift
// ClassicShareHelper
//
// Entry point for the unified ClassicShareHelper XPC service
// Handles both AFP/DSI (TCP) and EtherTalk (AppleTalk) operations

import Foundation
import Logging

let helperVersion = 7  // Increment when making changes to verify deployment

// Configure logging FIRST - before any Logger instances are created
// This installs our broadcast handler that sends to both OSLog and XPC subscribers
configureBroadcastLogging(level: .debug)

let logger = Logger(label: "com.retromount.app.helper.main")
logger.info("ClassicShareHelper v\(helperVersion) starting...")

let helper = ClassicShareHelper()

// Use machServiceName for launchd-registered service (accessible by FSKit extension)
logger.info("Creating mach service listener")
let listener = NSXPCListener(machServiceName: "com.retromount.app.helper")

listener.delegate = helper
logger.info("Listener created, resuming...")
listener.resume()
logger.info("ClassicShareHelper v\(helperVersion) running")
RunLoop.current.run()
