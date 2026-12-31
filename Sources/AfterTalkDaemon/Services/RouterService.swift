// RouterService.swift
// AfterTalkDaemon

#if !os(WASI)

import AppleTalkRouter

/// The AppleTalk router.
final class RouterService: ManagedService {
    static let kind = DaemonServiceKind.router

    let id: String
    /// A dial-in server of this daemon can use it.
    let router: AppleTalkRouter

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let router = AppleTalkRouter(config: try DaemonServiceConfigParser.parseRouter(start.config))
        parts.add { await router.stop() }
        try await router.start()
        id = start.id
        self.router = router
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeRouterSnapshot(await router.snapshot(), serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "broadcast_rtmp" else { return nil }
        await router.broadcastRTMPNow()
        return answer(["action": "broadcast_rtmp", "ok": true])
    }
}

#endif
