// ServiceDependencyTests.swift
// AfterTalkDaemonTests
//
// Services that need something which is not there yet, or not all the time.

#if !os(WASI)

import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import AfterTalkDaemon

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// A port of this computer that is in use until ``free()``.
private struct UsedPort {
    private let listener: any Channel
    let number: Int

    init(number: Int = 0) async throws {
        listener = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .bind(host: "127.0.0.1", port: number).get()
        // A closed listener has no address.
        self.number = listener.localAddress!.port!
    }

    func free() async {
        try? await listener.close().get()
    }
}

@Suite("Daemon services that depend on something else", .timeLimit(.minutes(2)))
struct ServiceDependencyTests {
    // MARK: - Dial-in and its router

    private static func router(net: Int) -> [String: DaemonValue] {
        ["ports": .array([.string("ltoudp@239.192.77.\(net % 250):1954:\(net):Lab")])]
    }

    private static func dialIn(router: String, tcpPort: Int = 0, network: Int = 900) -> [String: DaemonValue] {
        [
            "tcp_bind_host": .string("127.0.0.1"), "tcp_port": .int(tcpPort), "allow_guest": .bool(true),
            "network": .int(network), "router_service_id": .string(router),
        ]
    }

    private static func hasDialInPort(_ supervisor: DaemonSupervisor, router: String) async -> Bool {
        let status = try? await supervisor.serviceStatus(serviceID: router)
        return (status?.objectValue?["ports"]?.arrayValue ?? [])
            .contains { $0.objectValue?["id"]?.stringValue?.hasPrefix("arap:") == true }
    }

    @Test("Dial-in callers stay on the router's network when the router restarts or is set up anew")
    func dialInFollowsRouter() async throws {
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Test"))
        var config = DaemonConfig(hostName: "Test")
        // Dial-in comes first in the file, so its router does not run when it starts.
        config.services = [
            DaemonServiceConfig(id: "calls", kind: .arap, config: Self.dialIn(router: "main")),
            DaemonServiceConfig(id: "main", kind: .router, config: Self.router(net: 211)),
        ]
        let first = await supervisor.reloadConfig(config)
        #expect(first.failed == [:])
        #expect(await Self.hasDialInPort(supervisor, router: "main"))

        _ = try await supervisor.restartService(serviceID: "main")
        #expect(await Self.hasDialInPort(supervisor, router: "main"))

        config.services[1].config = Self.router(net: 212)
        let reload = await supervisor.reloadConfig(config)
        #expect(reload.startedIDs == ["main"])
        #expect(await Self.hasDialInPort(supervisor, router: "main"))

        _ = try await supervisor.stopService(serviceID: "main")
        #expect(try await supervisor.serviceStatus(serviceID: "calls").objectValue?["is_running"]?.boolValue != false)
        _ = try await supervisor.startConfiguredService(serviceID: "main")
        #expect(await Self.hasDialInPort(supervisor, router: "main"))

        _ = try await supervisor.stopService(serviceID: "calls")
        #expect(await !Self.hasDialInPort(supervisor, router: "main"))
        await supervisor.shutdown()
    }

    @Test("A dial-in server does not start with a router that does not exist")
    func unknownRouter() async throws {
        var config = DaemonConfig(hostName: "Test")
        config.services = [DaemonServiceConfig(id: "clock", kind: .timeServer, enabled: false)]
        let supervisor = DaemonSupervisor(config: config)
        for id in ["nope", "clock"] {
            await #expect(throws: DaemonError.self) {
                _ = try await supervisor.startService(kind: "arap", config: Self.dialIn(router: id), serviceID: "calls")
            }
        }
        await supervisor.shutdown()
    }

    // MARK: - auto_restart

    private static func state(of id: String, in supervisor: DaemonSupervisor) async -> DaemonServiceState? {
        await supervisor.listServiceSummaries().first { $0.id == id }?.state
    }

    private static func supervisor(
        tcpPort: Int, autoRestart: Bool = true, retryDelay: Duration = .milliseconds(50)
    ) -> DaemonSupervisor {
        var settings = dialIn(router: "", tcpPort: tcpPort)
        settings["router_service_id"] = nil
        var config = DaemonConfig(hostName: "Test")
        config.services = [DaemonServiceConfig(id: "calls", kind: .arap, autoRestart: autoRestart, config: settings)]
        var options = DaemonSupervisorOptions()
        options.firstRetryDelay = retryDelay
        return DaemonSupervisor(config: config, options: options)
    }

    @Test("A service that cannot start yet is started later")
    func startsLater() async throws {
        let port = try await UsedPort()
        let supervisor = Self.supervisor(tcpPort: port.number)
        #expect(await supervisor.startConfiguredServices().map(\.started) == [false])
        #expect(await Self.state(of: "calls", in: supervisor) == .failed)
        await port.free()
        #expect(await eventually { await Self.state(of: "calls", in: supervisor) == .running })
        await supervisor.shutdown()
    }

    @Test("An explicit start or restart that fails is repeated too")
    func startsLaterAfterRequest() async throws {
        let port = try await UsedPort()
        let supervisor = Self.supervisor(tcpPort: port.number)
        await #expect(throws: (any Error).self) { _ = try await supervisor.startConfiguredService(serviceID: "calls") }
        await port.free()
        #expect(await eventually { await Self.state(of: "calls", in: supervisor) == .running })

        _ = try await supervisor.stopService(serviceID: "calls")
        await #expect(throws: DaemonError.self) { _ = try await supervisor.restartService(serviceID: "calls") }
        #expect(await Self.state(of: "calls", in: supervisor) == .stopped)
        await supervisor.shutdown()
    }

    @Test("A printer that did not restart is repeated only if it ran with the settings of the file", arguments: [true, false])
    func printerRestart(isAsInFile: Bool) async throws {
        let free = try await UsedPort()
        await free.free()
        // The file leaves out the choice between AppleTalk and LPR, which a restart fills in.
        let settings: [String: DaemonValue] = [
            "lpr": .object(["enabled": .bool(true), "port": .int(free.number), "bind_host": .string("127.0.0.1")]),
            "enable_pap": .bool(false),
        ]
        var config = DaemonConfig(hostName: "Test")
        config.services = [DaemonServiceConfig(
            id: "printer", kind: .printServer, config: isAsInFile ? settings : ["enable_lpr": .bool(true)].merging(settings) { $1 }
        )]
        var options = DaemonSupervisorOptions()
        options.firstRetryDelay = .milliseconds(50)
        let supervisor = DaemonSupervisor(config: config, options: options)
        _ = try await supervisor.startService(kind: "print_server", config: settings, serviceID: "printer")

        // Another program takes the port in the moment between the stop and the start.
        var thief: UsedPort?
        for _ in 0..<50 where thief == nil {
            let waiting = Task {
                while !Task.isCancelled {
                    if let port = try? await UsedPort(number: free.number) { return Optional(port) }
                }
                return nil
            }
            do {
                _ = try await supervisor.restartService(serviceID: "printer")
                waiting.cancel()
                await waiting.value?.free()
            } catch {
                thief = await waiting.value
            }
        }
        let taken = try #require(thief)
        #expect(await Self.state(of: "printer", in: supervisor) == .failed)
        await taken.free()
        if isAsInFile {
            #expect(await eventually { await Self.state(of: "printer", in: supervisor) == .running })
        } else {
            try await Task.sleep(for: .milliseconds(500))
            #expect(await Self.state(of: "printer", in: supervisor) == .failed)
        }
        await supervisor.shutdown()
    }

    @Test("New settings take effect while a start with the old ones is being repeated")
    func reloadDuringRetry() async throws {
        let port = try await UsedPort()
        for _ in 0..<20 {
            // So short that the reload often meets a start that is under way.
            let supervisor = Self.supervisor(tcpPort: port.number, retryDelay: .microseconds(100))
            #expect(await supervisor.startConfiguredServices().map(\.started) == [false])
            try await Task.sleep(for: .microseconds(Int.random(in: 0...3000)))
            var config = DaemonConfig(hostName: "Test")
            config.services = [DaemonServiceConfig(id: "calls", kind: .arap, config: [
                "tcp_bind_host": .string("127.0.0.1"), "tcp_port": .int(0), "allow_guest": .bool(true), "network": .int(900),
            ])]
            #expect(await supervisor.reloadConfig(config).startedIDs == ["calls"])
            #expect(await Self.state(of: "calls", in: supervisor) == .running)
            await supervisor.shutdown()
        }
        await port.free()
    }

    @Test("A service is not started later with auto_restart off, or after someone stopped it", arguments: [true, false])
    func staysOff(isStopped: Bool) async throws {
        let port = try await UsedPort()
        let supervisor = Self.supervisor(
            tcpPort: port.number, autoRestart: isStopped, retryDelay: isStopped ? .milliseconds(500) : .milliseconds(10)
        )
        #expect(await supervisor.startConfiguredServices().map(\.started) == [false])
        if isStopped { _ = try await supervisor.stopService(serviceID: "calls") }
        await port.free()
        try await Task.sleep(for: .seconds(1))
        #expect(await Self.state(of: "calls", in: supervisor) == (isStopped ? .stopped : .failed))
        await supervisor.shutdown()
    }
}

#endif
