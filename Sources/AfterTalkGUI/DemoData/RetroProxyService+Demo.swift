// RetroProxyService+Demo.swift
// AfterTalkGUI
//
// Made-up proxy traffic for screenshots.

import Foundation
import RetroProxy

extension RetroProxyService {
    func seedDemo(mode: RetroTransformMode = .retro) {
        httpBindHost = "0.0.0.0"
        httpPort = "\(RetroProxyDefaults.httpPort)"
        if let idx = RetroTransformMode.allCases.firstIndex(of: mode) {
            transformModeIndex = Int32(idx)
        }
        upgradeHTTPToHTTPS = true
        transcodeModernImages = true
        waybackDate = "19991231"

        isHTTPStarting = false
        isHTTPRunning = true
        httpBoundPort = RetroProxyDefaults.httpPort
        httpActiveConnections = 2
        httpTotalRequests = 48
        httpTotalBytes = 1_428_600
        httpErrorMessage = ""
        httpStatusMessage = "Listening on 0.0.0.0:\(RetroProxyDefaults.httpPort)"

        tlsRules = [
            TLSBridgePreset.ircLibera.makeRule(enabled: true),
            TLSBridgePreset.imaps.makeRule(enabled: true),
            TLSBridgePreset.smtpStartTLS.makeRule(enabled: true),
            TLSBridgePreset.nntps.makeRule(enabled: false),
        ]
        selectedRuleIndex = 0

        isTLSStarting = false
        isTLSRunning = true
        tlsActiveListeners = 3
        tlsActiveSessions = 2
        tlsTotalSessions = 9
        tlsTotalBytes = 384_512
        tlsErrorMessage = ""
        tlsStatusMessage = "Active (3 ports forwarded)"

        let now = Date()
        logEntries = [
            RetroProxyLogEntry(
                id: 5,
                timestamp: now.addingTimeInterval(-2),
                kind: .httpProxy,
                clientAddress: "192.168.199.10",
                summary: "GET http://www.macintoshgarden.org/",
                status: "200 OK",
                bytesTransferred: 18_420
            ),
            RetroProxyLogEntry(
                id: 4,
                timestamp: now.addingTimeInterval(-8),
                kind: .tlsBridge,
                clientAddress: "192.168.199.10",
                summary: "Libera.Chat IRC (:6667 -> irc.libera.chat:6697)",
                status: "TLS Connected",
                bytesTransferred: 12_840
            ),
            RetroProxyLogEntry(
                id: 3,
                timestamp: now.addingTimeInterval(-21),
                kind: .httpProxy,
                clientAddress: "192.168.199.11",
                summary: "GET http://en.wikipedia.org/wiki/Macintosh_Quadra",
                status: "200 OK",
                bytesTransferred: 42_110
            ),
            RetroProxyLogEntry(
                id: 2,
                timestamp: now.addingTimeInterval(-47),
                kind: .tlsBridge,
                clientAddress: "192.168.199.11",
                summary: "SMTP STARTTLS (:1587 -> smtp.gmail.com:587)",
                status: "SMTP+TLS Connected",
                bytesTransferred: 4_096
            ),
            RetroProxyLogEntry(
                id: 1,
                timestamp: now.addingTimeInterval(-94),
                kind: .httpProxy,
                clientAddress: "192.168.199.10",
                summary: "GET http://68k.news/",
                status: "200 OK",
                bytesTransferred: 9_640
            ),
        ]
    }

    func clearDemo() {
        isHTTPRunning = false
        isHTTPStarting = false
        httpBoundPort = 0
        httpActiveConnections = 0
        httpTotalRequests = 0
        httpTotalBytes = 0
        httpErrorMessage = ""
        httpStatusMessage = "HTTP Proxy is off."

        isTLSRunning = false
        isTLSStarting = false
        tlsActiveListeners = 0
        tlsActiveSessions = 0
        tlsTotalSessions = 0
        tlsTotalBytes = 0
        tlsErrorMessage = ""
        tlsStatusMessage = "TLS Bridge is off."

        logEntries = []
    }
}
