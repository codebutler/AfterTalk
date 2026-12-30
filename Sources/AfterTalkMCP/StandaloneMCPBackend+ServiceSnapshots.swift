// StandaloneMCPBackend+ServiceSnapshots.swift
// AfterTalkMCP
//
// Thin forwarding helpers wrapping `AfterTalkDaemon.DaemonServiceSnapshots`
// so `StandaloneMCPBackend` and `AfterTalkDaemon` share one snapshot encoder.

#if !os(WASI)
import Foundation
import MCP
import AfterTalkDaemon
import AppleTalkRouter
import MacIPGateway
import TimeServer
import NetBootServer
import RetroProxy
import ARAPServer

extension StandaloneMCPBackend {

    func encodeRouterSnapshot(_ snap: RouterSnapshot, serviceID: String) -> Value {
        DaemonServiceSnapshots.encodeRouterSnapshot(snap, serviceID: serviceID).toMCPValue()
    }

    func encodeMacIPSnapshot(_ snap: MacIPGatewaySnapshot, serviceID: String) -> Value {
        DaemonServiceSnapshots.encodeMacIPSnapshot(snap, serviceID: serviceID).toMCPValue()
    }

    func encodeTimeServerSnapshot(
        timeLord: TimeLordServer?,
        sntp: SNTPServer?,
        serviceID: String
    ) async -> Value {
        await DaemonServiceSnapshots.encodeTimeServerSnapshot(
            timeLord: timeLord,
            sntp: sntp,
            serviceID: serviceID
        ).toMCPValue()
    }

    func encodeNetBootImage(_ img: NetBootImageSet) -> Value {
        DaemonServiceSnapshots.encodeNetBootImage(img).toMCPValue()
    }

    func encodeA2BootFile(_ f: A2BootFileInfo) -> Value {
        DaemonServiceSnapshots.encodeA2BootFile(f).toMCPValue()
    }

    func encodeNetBootSnapshot(
        _ s: NetBootServerSnapshot,
        config: NetBootServerConfiguration,
        serviceID: String
    ) -> Value {
        DaemonServiceSnapshots.encodeNetBootSnapshot(s, config: config, serviceID: serviceID).toMCPValue()
    }

    func encodeRetroLogEntry(_ entry: RetroProxyLogEntry) -> Value {
        DaemonServiceSnapshots.encodeRetroLogEntry(entry).toMCPValue()
    }

    func encodeRetroProxySnapshot(
        http: RetroHTTPProxyServer?,
        tls: RetroTLSBridgeServer?,
        logBuffer: RetroProxyLogBuffer,
        serviceID: String
    ) async -> Value {
        await DaemonServiceSnapshots.encodeRetroProxySnapshot(
            http: http,
            tls: tls,
            logBuffer: logBuffer,
            serviceID: serviceID
        ).toMCPValue()
    }

    func encodeARAPSnapshot(_ s: ARAPServerSnapshot, serviceID: String) -> Value {
        DaemonServiceSnapshots.encodeARAPSnapshot(s, serviceID: serviceID).toMCPValue()
    }
}
#endif
