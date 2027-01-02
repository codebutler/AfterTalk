// ChatCommand.swift
// AfterTalkCLI
//
// Chat rooms that classic Macs join with GlobalTalk Chat (`aft chat`).

import AfterTalkChat
import AFPProtocol
import AFPSession
import AppleTalkCore
import ArgumentParser
import Foundation
import Shared
import Utilities

struct ChatCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "chat",
        abstract: "Chat rooms for classic Macs with GlobalTalk Chat (System 7 to Mac OS 9)",
        subcommands: [Serve.self, Rooms.self, Join.self, Send.self]
    )

    @OptionGroup var root: AFTCommand

    /// The network to use.
    struct Network: ParsableArguments {
        @Option(name: [.short, .long], help: "Interface name (e.g. en0, vmenet0), 'ltoudp', 'ltoudp://group:port', or 'aurp://host:port'")
        var interface: String?

        @Option(name: .long, help: "Transport: ethertalk, ltoudp, or aurp")
        var transport: String?

        func resolve() throws -> NetworkTransport {
            let interface = interface?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            do {
                return try AppleTalkDatagramOpener.resolveTransport(
                    interface: interface.isEmpty ? nil : interface,
                    transport: transport?.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }
    }

    /// The network for the room, if not all.
    struct ServerNetwork: ParsableArguments {
        @Option(name: [.short, .long], help: "Serve only this network: an interface name (e.g. en0, vmenet0), 'ltoudp', 'ltoudp://group:port', or 'aurp://host:port' (default: all networks of this computer)")
        var interface: String?

        @Option(name: .long, help: "Serve only this transport: ethertalk, ltoudp, or aurp")
        var transport: String?
    }

    /// Who writes in the room.
    struct Computer: ParsableArguments {
        @Option(name: .long, help: "Name of this computer, under which you write (default: the name of the system)")
        var computerName: String = ComputerName.system

        var nickname: String { ChatServerConfiguration.nickname(forComputer: computerName) }
    }

    /// A room on the network and who to be there.
    struct Visit: ParsableArguments {
        @Argument(help: "The room's name, or its AppleTalk address (net.node.socket)")
        var room: String

        @OptionGroup var computer: Computer

        @Option(name: .long, help: "AppleTalk zone of the room (default: '*')")
        var zone: String = "*"

        func address(using client: AppleTalkClient) async throws -> AppleTalkAddress {
            if let address = try? AddressParser.parseAddress(room), address.socket != 0 { return address }
            guard let found = try await client.lookUp(object: room, type: GlobalTalkChat.nbpType, zone: zone).first else {
                throw ValidationError("No chat room '\(room)' found in zone '\(zone)' on \(client.interface).")
            }
            return AppleTalkAddress(network: found.network, node: found.node, socket: found.socket)
        }
    }

    // MARK: - aft chat serve

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Open a chat room and show what people write",
            discussion: "With --join you can write in the room, one message per line. '/me waves' tells what you do, and '/picture photo.png' sends a picture."
        )

        @OptionGroup var parent: ChatCommand
        @OptionGroup var network: ServerNetwork

        @Option(name: .long, help: "The room's name (default: host name, at most 26 characters)")
        var name: String?

        @Flag(name: .long, help: "Take part under the name of this computer. Without it, this computer only hosts the room.")
        var join: Bool = false

        @OptionGroup var computer: Computer

        @Option(name: .long, help: "AppleTalk zone of the room (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "Static DDP socket (default: a free one)")
        var socket: UInt8?

        private func roomConfiguration() throws -> ChatServerConfiguration {
            do {
                var configuration = try ChatServerConfiguration(
                    roomName: name ?? ChatServerConfiguration.defaultRoomName(), zone: zone,
                    nickname: join ? computer.nickname : nil, socket: socket
                )
                configuration.computerName = computer.computerName
                return configuration
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }

        func validate() throws { _ = try roomConfiguration() }

        func run() async throws {
            let options = parent.root.globalOptions
            options.configureLogging()
            let config = try roomConfiguration()
            let networks = try options.networks(interface: network.interface, transport: network.transport)
            let shutdown = ShutdownSignal()
            let server = ChatServer(on: networks, configuration: config) { event in
                if case .line(let line) = event { show(line) }
            }
            try await server.start()
            printAtOnce("Chat room '\(config.roomName)' is open.")
            printAtOnce("Join it on a Mac with GlobalTalk Chat, or with 'aft chat join'. Press Ctrl+C to stop.")
            let following = Task { await ServedNetworks.follow({ await server.snapshot().networks }, show: printAtOnce) }
            if config.nickname != nil {
                Task {
                    while let line = await TerminalHelpers.readLineAsync() {
                        let command = "/picture "
                        do {
                            if line.hasPrefix(command) {
                                let path = line.dropFirst(command.count).trimmingCharacters(in: .whitespaces)
                                try await server.visit(showing: ChatPicture(path: (path as NSString).expandingTildeInPath))
                            } else {
                                try await server.post(line)
                            }
                        } catch {
                            complain(error)
                        }
                    }
                }
            }
            await CLIServerTelemetry.withHeartbeat { await shutdown.wait() }
            following.cancel()
            await server.stop()
        }
    }

    // MARK: - aft chat rooms

    struct Rooms: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rooms", abstract: "List the chat rooms on the network")

        @OptionGroup var parent: ChatCommand
        @OptionGroup var network: Network

        @Option(name: .long, help: "AppleTalk zone to look in (default: '*')")
        var zone: String = "*"

        func run() async throws {
            let rooms = try await withClient(parent, network) { client in
                try await client.lookUp(type: GlobalTalkChat.nbpType, zone: zone)
            }
            if rooms.isEmpty { print("No chat rooms found.") }
            for room in rooms { printLine("\(room.object)@\(room.zone) (\(room.network).\(room.node).\(room.socket))") }
        }
    }

    // MARK: - aft chat join

    struct Join: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "join",
            abstract: "Take part in a chat room",
            discussion: "Write one message per line. '/me waves' tells what you do. Leave with Ctrl+D or Ctrl+C."
        )

        @OptionGroup var parent: ChatCommand
        @OptionGroup var network: Network
        @OptionGroup var visit: Visit

        func run() async throws {
            let shutdown = ShutdownSignal()
            try await withClient(parent, network) { client in
                let chat = ChatClient(io: client.io, socket: client.socket, room: try await visit.address(using: client))
                let lines = try await chat.join(as: visit.computer.nickname)
                printAtOnce("Joined \(visit.room). Here now: \(await chat.users.filter { $0.presence == .online }.map(\.nickname).joined(separator: ", "))")
                // Whatever ends first ends the visit: the room, the input or a signal.
                let ended = AsyncThrowingStream<Void, any Error> { continuation in
                    let tasks = [
                        Task {
                            do {
                                for try await line in lines { show(line) }
                                continuation.finish()
                            } catch {
                                continuation.finish(throwing: error)
                            }
                        },
                        Task {
                            while let line = await TerminalHelpers.readLineAsync() {
                                do { try await chat.send(line) } catch { complain(error) }
                            }
                            continuation.finish()
                        },
                        Task {
                            await shutdown.wait()
                            continuation.finish()
                        },
                    ]
                    continuation.onTermination = { _ in for task in tasks { task.cancel() } }
                }
                do {
                    for try await _ in ended {}
                } catch {
                    await chat.leave()
                    throw error
                }
                await chat.leave()
            }
        }
    }

    // MARK: - aft chat send

    struct Send: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "send", abstract: "Send one message to a chat room and leave")

        @OptionGroup var parent: ChatCommand
        @OptionGroup var network: Network
        @OptionGroup var visit: Visit

        @Argument(help: "The message")
        var message: String

        func run() async throws {
            try await withClient(parent, network) { client in
                let chat = ChatClient(io: client.io, socket: client.socket, room: try await visit.address(using: client))
                _ = try await chat.join(as: visit.computer.nickname)
                do {
                    try await chat.send(message)
                } catch {
                    await chat.leave()
                    throw error
                }
                await chat.leave()
            }
            print("Sent.")
        }
    }
}

/// Opens the network for one of the commands that visit rooms.
private func withClient<Result>(
    _ command: ChatCommand, _ network: ChatCommand.Network, _ body: (AppleTalkClient) async throws -> Result
) async throws -> Result {
    let options = command.root.globalOptions
    options.configureLogging()
    return try await withAppleTalkClient(
        transport: try network.resolve(), mode: options.mode, replySocket: UInt8.random(in: 0x80...0xFD),
        receiveInterface: options.receiveInterface, body
    )
}

/// Prints a line of the room with its time.
private func show(_ line: ChatLine) {
    printAtOnce("[\(line.date.formatted(date: .omitted, time: .shortened))] \(line.summary)")
}

/// Prints a line without C's output buffer. `fflush(nil)` would flush all files, and wait for ever for
/// standard input, which belongs to the thread that waits for the next message.
///
/// A line that cannot be written, as on a full disk, is lost: the room matters more than its log.
/// `write(_:)` without `contentsOf` would end the program.
func printAtOnce(_ line: String) {
    try? FileHandle.standardOutput.write(contentsOf: Data((line.sanitizedForDisplay() + "\n").utf8))
}

func complain(_ error: any Error) {
    // Its description in Foundation's words has no text.
    let text = (error as? ValidationError)?.message ?? error.localizedDescription
    FileHandle.standardError.write(Data("\(text)\n".utf8))
}
