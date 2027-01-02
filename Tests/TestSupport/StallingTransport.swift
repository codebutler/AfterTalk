// StallingTransport.swift
// TestSupport

public import AFPProtocol
public import Foundation

/// A connection to a server that stops answering after ``stall()``, like one that hangs: the connection stays open, and
/// each request ends with an error after 30 seconds, when it is cancelled, or when the connection is closed.
public actor StallingTransport: AFPTransport {
    private let base: any AFPTransport
    private var isStalled = false
    private var waiting: [UUID: Task<Void, any Error>] = [:]

    public init(_ base: any AFPTransport) { self.base = base }

    public func stall() { isStalled = true }
    /// How many requests have no answer.
    public var waitingRequests: Int { waiting.count }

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
        return try await base.sendAFPCommand(commandData)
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
