// AftCommand.swift
// AfterTalkCLITests
//
// Runs the built `aft` executable the way a person does in a terminal.

#if !os(WASI)

import Dispatch
import Foundation
import Synchronization
import TestSupport
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What one finished `aft` command printed, and its exit code.
struct CommandResult: Sendable, CustomTestStringConvertible {
    let arguments: [String]
    let exitCode: Int32
    let output: String
    let errorOutput: String

    var testDescription: String {
        "aft \(arguments.joined(separator: " ")) exited with \(exitCode)\n\(output)\(errorOutput)"
    }
}

/// One person's computer: an empty home folder, and the `aft` commands run from it.
struct AftComputer: Sendable {
    /// The home folder and working directory of every command.
    let home: URL

    init(_ label: String) throws {
        home = try makeTempDir("aft-cli-\(label)")
    }

    func remove() {
        try? FileManager.default.removeItem(at: home)
    }

    /// Creates a folder in the home folder.
    func folder(_ name: String) throws -> URL {
        let url = home.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs one command to its end.
    @discardableResult
    func aft(
        _ arguments: [String],
        environment: [String: String] = [:],
        input: String = "",
        timeout: Duration = .seconds(60)
    ) async throws -> CommandResult {
        let running = try start(arguments, environment: environment, input: input)
        return try await running.result(timeout: timeout)
    }

    /// Starts a command that keeps running, such as a server. With `nil` as its `input` it waits for
    /// input that never comes, as in a terminal where nobody types.
    func start(
        _ arguments: [String],
        environment: [String: String] = [:],
        input: String? = ""
    ) throws -> RunningCommand {
        // A finished test must not leave traces of the developer's own settings in the result, and
        // must not send anything to the internet.
        var variables = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("AFTERTALK_") && !$0.key.hasPrefix("XDG_")
        }
        variables["HOME"] = home.path
        variables["CFFIXED_USER_HOME"] = home.path
        variables["AFTERTALK_NO_TELEMETRY"] = "1"
        variables["AFTERTALK_NO_CRASH_REPORTS"] = "1"
        variables["AFTERTALK_NO_UPDATE_CHECK"] = "1"
        variables["TERM"] = "dumb"
        variables.merge(environment) { _, new in new }
        return try RunningCommand(arguments, environment: variables, directory: home, input: input)
    }

    /// Runs `body` while a server command runs, then stops the server the way Ctrl+C or a service
    /// manager does. `isReady` is asked again until it is true. `exitCode` is what the server must
    /// end with; nil if that does not matter.
    func whileRunning<T>(
        _ arguments: [String],
        environment: [String: String] = [:],
        input: String? = "",
        exitCode: Int32? = 0,
        isReady: () async throws -> Bool,
        body: () async throws -> T
    ) async throws -> T {
        let server = try start(arguments, environment: environment, input: input)
        do {
            let deadline = ContinuousClock.now + .seconds(45)
            while try await !isReady() {
                if server.hasExited || ContinuousClock.now > deadline {
                    let result = try await server.stop()
                    throw AftFailure("The server did not start: \(result.testDescription)")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let value = try await body()
            let result = try await server.stop()
            if let exitCode {
                #expect(result.exitCode == exitCode, "The server should end cleanly. \(result.testDescription)")
            }
            return value
        } catch {
            if server.hasExited, let result = try? await server.result(timeout: .seconds(1)) {
                Issue.record("The server ended by itself. \(result.testDescription)")
            }
            _ = try? await server.stop()
            throw error
        }
    }
}

struct AftFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// The exit code of a process, for any number of waiting tasks.
private final class ExitCode: Sendable {
    private struct State {
        var code: Int32?
        var waiters: [CheckedContinuation<Int32, Never>] = []
    }

    private let state = Mutex(State())

    var current: Int32? { state.withLock { $0.code } }

    func set(_ code: Int32) {
        let waiters = state.withLock { state in
            state.code = code
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: code) }
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let code = state.withLock { state in
                if state.code == nil { state.waiters.append(continuation) }
                return state.code
            }
            if let code { continuation.resume(returning: code) }
        }
    }
}

/// An `aft` process. Its output goes to files, so a full pipe cannot block it and no thread waits.
final class RunningCommand: Sendable {
    private let arguments: [String]
    private let files: URL
    private let exit = ExitCode()
    private let processID: pid_t
    /// Stays open as long as this command, when it has no input.
    private let terminal = Pipe()

    fileprivate init(_ arguments: [String], environment: [String: String], directory: URL, input: String?) throws {
        self.arguments = arguments
        files = try makeTempDir("aft-cli-output")
        let names = ["in", "out", "err"].map(files.appendingPathComponent)
        try Data((input ?? "").utf8).write(to: names[0])
        try Data().write(to: names[1])
        try Data().write(to: names[2])

        let process = Process()
        process.executableURL = try Self.executable()
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        if input == nil {
            process.standardInput = terminal
        } else {
            process.standardInput = try FileHandle(forReadingFrom: names[0])
        }
        process.standardOutput = try FileHandle(forWritingTo: names[1])
        process.standardError = try FileHandle(forWritingTo: names[2])
        process.terminationHandler = { [exit] in exit.set($0.terminationStatus) }
        try process.run()
        processID = process.processIdentifier
    }

    var hasExited: Bool { exit.current != nil }

    /// Everything printed until now.
    var output: String {
        (try? String(contentsOf: files.appendingPathComponent("out"), encoding: .utf8)) ?? ""
    }

    /// Waits for the command to end by itself. One that takes longer than `timeout` is killed, and
    /// that is an error.
    func result(timeout: Duration) async throws -> CommandResult {
        let killer = Task { [self] in
            try await Task.sleep(for: timeout)
            send(SIGKILL)
        }
        let started = ContinuousClock.now
        let code = await exit.wait()
        killer.cancel()
        let result = collect(code)
        if ContinuousClock.now - started >= timeout {
            throw AftFailure("Killed after \(timeout): \(result.testDescription)")
        }
        return result
    }

    /// Asks a running command to end, as Ctrl+C or a service manager does.
    func stop() async throws -> CommandResult {
        send(SIGTERM)
        return try await result(timeout: .seconds(20))
    }

    /// Presses Ctrl-C.
    func interrupt() { send(SIGINT) }

    private func send(_ signal: Int32) {
        guard !hasExited else { return }
        kill(processID, signal)
    }

    private func collect(_ code: Int32) -> CommandResult {
        let errors = (try? String(contentsOf: files.appendingPathComponent("err"), encoding: .utf8)) ?? ""
        let result = CommandResult(arguments: arguments, exitCode: code, output: output, errorOutput: errors)
        try? FileManager.default.removeItem(at: files)
        return result
    }

    /// `aft` from the build that this test is part of. SwiftPM puts it beside the test bundle.
    private static func executable() throws -> URL {
        let starts = [Bundle(for: RunningCommand.self).bundleURL, Bundle.main.bundleURL]
            + [Bundle.main.executableURL].compactMap(\.self)
        for start in starts {
            var directory = start
            for _ in 0..<5 {
                let candidate = directory.appendingPathComponent("aft")
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                    return candidate
                }
                directory.deleteLastPathComponent()
            }
        }
        throw AftFailure("No built `aft` near \(starts.map(\.path)). Build the package first.")
    }
}

/// True when a server accepts TCP connections on this computer's `port`.
func accepts(port: UInt16) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            let accepted = withLoopbackSocket(kind: streamSocket, port: port) { descriptor, address, length in
                connect(descriptor, address, length) == 0
            }
            continuation.resume(returning: accepted)
        }
    }
}

#if canImport(Glibc)
private let streamSocket = Int32(SOCK_STREAM.rawValue)
private let datagramSocket = Int32(SOCK_DGRAM.rawValue)
#else
private let streamSocket = SOCK_STREAM
private let datagramSocket = SOCK_DGRAM
#endif

/// Runs `body` with a new socket and the address 127.0.0.1:`port`.
private func withLoopbackSocket(
    kind: Int32,
    port: UInt16,
    _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool
) -> Bool {
    let descriptor = socket(AF_INET, kind, 0)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
    return withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
}

/// The ports that ``unusedPort()`` has given to tests of this process.
private let givenPorts = Mutex(Set<UInt16>())

/// A TCP or UDP port on this computer that nothing uses now.
///
/// No test gets a port that another one got before. That one's server may not have started yet, and then both would
/// use the same port: the second server fails to start, and its test talks to the first.
///
/// The range is below the ones that Linux and macOS take ports for outgoing connections from, so no
/// other connection gets the port before the server does.
func unusedPort() throws -> UInt16 {
    for _ in 0..<200 {
        let port = UInt16.random(in: 20000..<30000)
        let isFree = [streamSocket, datagramSocket].allSatisfy { kind in
            withLoopbackSocket(kind: kind, port: port) { bind($0, $1, $2) == 0 }
        }
        if isFree, givenPorts.withLock({ $0.insert(port).inserted }) { return port }
    }
    throw AftFailure("No unused port")
}

#endif
