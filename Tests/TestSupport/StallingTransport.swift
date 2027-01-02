// StallingTransport.swift
// TestSupport

public import AFPProtocol
public import Foundation

/// A connection to a server that stops answering after ``stall()``, like one that hangs: the connection stays open, and
/// each request ends with an error after 30 seconds, when it is cancelled, or when the connection is closed.
public actor StallingTransport: AFPTransport {
    private let base: any AFPTransport
    private var isStalled = false
    private var heldCommand: UInt8?
    private var heldAnswers: [CheckedContinuation<Void, Never>] = []
    private var waiting: [UUID: Task<Void, any Error>] = [:]

    public init(_ base: any AFPTransport) { self.base = base }

    public func stall() { isStalled = true }

    /// Keeps the answers to a command until ``release()``, although the server does what it says. Other commands go on.
    public func holdAnswers(to command: UInt8) { heldCommand = command }
    public func release() {
        heldCommand = nil
        for answer in heldAnswers { answer.resume() }
        heldAnswers = []
    }

    /// How many requests have no answer.
    public var waitingRequests: Int { waiting.count + heldAnswers.count }

    public var maximumWriteSize: Int { get async { await base.maximumWriteSize } }
    public func connect() async throws { try await base.connect() }
    public func disconnect() async {
        for task in waiting.values { task.cancel() }
        await base.disconnect()
    }
    public func getServerStatus() async throws -> Data { try await base.getServerStatus() }
    public func openSession() async throws { try await base.openSession() }
    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await waitWhileStalled()
        let answer = try await base.sendAFPCommand(commandData)
        if let heldCommand, commandData.first == heldCommand { await withCheckedContinuation { heldAnswers.append($0) } }
        return answer
    }
    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await waitWhileStalled()
        return try await base.sendAFPWrite(commandData, writeData: writeData)
    }

    private func waitWhileStalled() async throws {
        guard isStalled else { return }
        let id = UUID()
        let task = Task {
            try await Task.sleep(for: .seconds(30))
            throw DSIError.timeout
        }
        waiting[id] = task
        defer { waiting[id] = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
