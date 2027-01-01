// ConnectionOptions.swift
// AfterTalkCLI
//
// The options that commands share for choosing a network and logging in to a file server.

import AFPProtocol
import AFPSession
import AfterTalkClient
import AppleTalkCore
import ArgumentParser
import Foundation
import Shared

/// The AppleTalk network to use. Each command declares `--transport` itself, because the values differ.
struct AppleTalkLinkOptions: ParsableArguments {
    @Option(name: [.short, .long], help: "Ethernet interface (default: system default route, or all networks for a server)")
    var interface: String?

    @Flag(name: .long, help: "Use zero-privilege LocalTalk over UDP (239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group[:port] (default: 239.192.76.84:1954)")
    var ltoudpGroup: String?

    @Option(name: .long, help: "Remote router for the AURP tunnel, host[:port] (default port: 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP (default: 387)")
    var aurpLocalPort: UInt16?

    @Option(name: .long, help: "TashTalk USB serial device path or 'auto' for the only one (e.g. /dev/cu.usbserial-... or /dev/ttyUSB0)")
    var serialDevice: String?

    /// Whether any option asks for a certain AppleTalk network.
    var isGiven: Bool {
        interface != nil || ltoudp || ltoudpGroup != nil || aurp != nil || serialDevice != nil
    }

    func resolve(transport: String?) throws -> NetworkTransport {
        try asValidationError {
            try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                ltoudpGroup: ltoudpGroup,
                aurp: aurp,
                aurpLocalPort: aurpLocalPort,
                serialDevice: serialDevice,
                transport: transport
            )
        }
    }
}

/// How to reach a file server. The command has `--host` itself, because some need it only at times.
struct AFPConnectionOptions: ParsableArguments {
    static let transports = ["tcp", "ethertalk", "ltoudp", "tashtalk", "aurp"]

    @Option(name: .shortAndLong, help: "TCP port number (default: 548)")
    var port: UInt16 = 548

    @Option(name: .long, help: "Transport: tcp, ethertalk, ltoudp, tashtalk, or aurp (auto-detected from host format)")
    var transport: String?

    @OptionGroup var link: AppleTalkLinkOptions

    @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
    var ltoudpPort: UInt16?

    @Option(name: .long, help: "Local AppleTalk node ID (default: auto)")
    var localNode: UInt8?

    func validate() throws {
        if let transport, !Self.transports.contains(transport.lowercased()) {
            throw ValidationError("Invalid transport '\(transport)'. Use 'tcp', 'ethertalk', 'ltoudp', 'tashtalk', or 'aurp'.")
        }
        if transport?.lowercased() == "aurp", link.aurp == nil, link.interface == nil {
            throw ValidationError("--aurp <peer-host[:387]> is required when using --transport aurp.")
        }
    }

    func endpoint(host: String) throws -> AFPServerEndpoint {
        return try asValidationError {
            try AFPServerEndpoint.resolve(
                host: host,
                port: port,
                interface: link.interface,
                ltoudp: link.ltoudp,
                ltoudpGroup: link.ltoudpGroup,
                ltoudpPort: ltoudpPort,
                aurp: link.aurp,
                aurpLocalPort: link.aurpLocalPort,
                serialDevice: link.serialDevice,
                transport: transport
            )
        }
    }

    /// The network, and a transport that is ready to connect to the server at `host`.
    func makeTransport(host: String, options: GlobalOptions) throws -> (network: NetworkTransport, transport: any AFPTransport) {
        let endpoint = try endpoint(host: host)
        let transport = try options.serviceFactory().createTransport(
            transport: endpoint.transport,
            serverAddress: endpoint.address,
            localNode: localNode
        )
        return (endpoint.transport, transport)
    }
}

/// Who logs in to a file server.
struct AFPLoginOptions: ParsableArguments {
    @Option(name: .shortAndLong, help: "User name for authentication")
    var user: String?

    @Flag(name: .long, help: "Read password from stdin (or set AFTERTALK_PASSWORD)")
    var passwordStdin: Bool = false

    @Flag(name: .shortAndLong, help: "Connect as guest")
    var guest: Bool = false

    /// The password from stdin or the environment, or `nil` when neither has one.
    func givenPassword() async throws -> String? {
        if passwordStdin {
            guard let password = await TerminalHelpers.readPasswordFromStdinAsync() else {
                throw ValidationError("Could not read password from stdin")
            }
            return password
        }
        return ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"]
    }

    /// Explicit input takes priority over the matching saved login. A non-TCP
    /// transport describes a network, not an individual file server.
    func password(for network: NetworkTransport? = nil) async throws -> String {
        if let password = try await givenPassword() { return password }
        if let network, case .tcp = network, let user, !user.isEmpty {
            let saved: String? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: SavedPasswordStore.app.loginPassword(
                        serverKey: network.description, username: user
                    ))
                }
            }
            if let saved { return saved }
        }
        print("Password: ", terminator: "")
        fflush(nil)
        guard let typed = await TerminalHelpers.readPasswordAsync() else {
            throw CLIError.commandFailed("No password given. Type it, or use --password-stdin or AFTERTALK_PASSWORD.")
        }
        return typed
    }
}

extension AFPLoginMethod {
    /// Checks the `--uam` option of a command that changes a password. Guests have none, and DHX2 is not supported.
    static func validate(passwordChangeUAM uam: String?) throws {
        guard let uam else { return }
        guard let method = AFPLoginMethod(name: uam), method != .guest, method != .dhx2 else {
            throw ValidationError("Invalid --uam '\(uam)'. Use 'cleartext', 'randnum', '2way', or 'dhcast128'.")
        }
    }

    /// Checks a `--uam` option.
    static func validate(uam: String?, user: String?) throws {
        guard let uam else { return }
        guard let method = AFPLoginMethod(name: uam) else {
            throw ValidationError("Invalid --uam '\(uam)'. Use 'guest', 'cleartext', 'randnum', '2way', 'dhcast128', or 'dhx2'.")
        }
        if method != .guest && user == nil {
            throw ValidationError("--user is required when specifying --uam '\(uam)'.")
        }
    }
}

/// Runs `body` and reports what it throws as a mistake in the command's options.
private func asValidationError<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as ValidationError {
        throw error
    } catch {
        throw ValidationError(error.localizedDescription)
    }
}
