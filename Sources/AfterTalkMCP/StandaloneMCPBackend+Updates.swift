// StandaloneMCPBackend+Updates.swift
// AfterTalkMCP

#if !os(WASI)
import Foundation
public import MCP
import AfterTalkClient

extension StandaloneMCPBackend {
    /// Asks whether a newer AfterTalk is available.
    public func appUpdateCheck(channel: String?, manifestURL: String?) async throws -> Value {
        var channelOverride: InstallChannel?
        if let rawChannel = channel, !rawChannel.isEmpty {
            guard let parsed = InstallChannel(identifier: rawChannel) else {
                let valid = InstallChannel.allCases.map(\.rawValue).joined(separator: ", ")
                throw AfterTalkMCPError.invalidArgument("Unknown channel '\(rawChannel)'. Valid values: \(valid)")
            }
            channelOverride = parsed
        }
        var urlOverride: URL?
        if let rawURL = manifestURL, !rawURL.isEmpty {
            if rawURL.hasPrefix("/") {
                urlOverride = URL(fileURLWithPath: rawURL)
            } else if let parsed = URL(string: rawURL), parsed.scheme != nil {
                urlOverride = parsed
            } else {
                throw AfterTalkMCPError.invalidArgument("Invalid manifest_url '\(rawURL)'")
            }
        }
        let probe = InstallChannelProbe.current()
        let bundleShort = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let config = UpdateCheckConfiguration.current(
            probe: probe,
            infoDictionaryVersion: bundleShort,
            channelOverride: channelOverride,
            manifestURLOverride: urlOverride
        )
        let service = UpdateCheckService(configuration: config)
        let status = await service.check(trigger: .manual, automaticChecksEnabled: true)
        let report = UpdateCheckReport(
            status: status,
            detection: config.detection,
            current: config.currentVersion,
            appImagePath: config.appImagePath
        )
        return MCPValueCodec.encodeValue(report)
    }
}
#endif
