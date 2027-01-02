// AppleTalkPingService+Demo.swift
// AfterTalkGUI
//
// Made-up echo replies for screenshots.

import Foundation
import AppleTalkCore

extension AppleTalkPingService {
    /// Populate deterministic demo replies for automated screenshot capture.
    func seedDemo() {
        stop()
        target = "Mac7"
        countText = "4"
        continuous = false
        payloadSizeText = "32"
        intervalText = "1.0"
        timeoutText = "2.0"
        errorMessage = ""
        let targetAddr = AppleTalkAddress(network: 65280, node: 226, socket: AEPConstants.echoerSocket)
        resolvedAddress = targetAddr
        resolvedTargetLabel = "Mac7:AFPServer@* (65280.226.4)"
        removeReplies()
        for reply in [
            AEPPingReply(sequence: 1, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1840)),
            AEPPingReply(sequence: 2, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1420)),
            AEPPingReply(sequence: 3, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1560)),
            AEPPingReply(sequence: 4, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1390)),
        ] { add(reply) }
        statusMessage = "Done — 4/4 replies received."
    }
}
