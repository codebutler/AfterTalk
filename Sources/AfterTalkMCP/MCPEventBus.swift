// MCPEventBus.swift
// AfterTalkMCP
//
// Single centralized event bus fanning subsystem state changes out to all
// active MCP server sessions as `notifications/resources/updated` and urgent
// `notifications/message` alerts (e.g., AFP server shutdown banners).

#if !os(WASI)
public import Foundation

/// Typed event published by AfterTalk subsystems onto ``MCPEventBus``.
public enum MCPEvent: Sendable, Equatable {
    /// Indicates that the content of an `aftertalk://` resource has changed.
    case resourceUpdated(uri: String)
    /// Urgent or diagnostic structured log message pushed to MCP clients.
    case logMessage(level: String, logger: String, message: String)
}

/// Centralized actor fanning subsystem updates to all connected MCP sessions.
public actor MCPEventBus {
    private var subscribers: [UUID: AsyncStream<MCPEvent>.Continuation] = [:]

    public init() {}

    /// Subscribes to live ``MCPEvent`` notifications.
    public func subscribe() -> (id: UUID, stream: AsyncStream<MCPEvent>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: MCPEvent.self)
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return (id, stream)
    }

    /// Removes a subscriber cleanly.
    public func unsubscribe(_ id: UUID) {
        if let cont = subscribers.removeValue(forKey: id) {
            cont.finish()
        }
    }

    /// Publishes an event to every active subscriber.
    public func publish(_ event: MCPEvent) {
        for cont in subscribers.values {
            cont.yield(event)
        }
    }

    /// Convenience helper to invalidate one or more `aftertalk://` resource URIs.
    public func notifyResourceUpdated(_ uris: String...) {
        for uri in uris {
            publish(.resourceUpdated(uri: uri))
        }
    }

    /// Convenience helper to broadcast a log/alert event (such as an AFP Attention shutdown notice).
    public func notifyLog(level: String = "notice", logger: String = "aftertalk", message: String) {
        publish(.logMessage(level: level, logger: logger, message: message))
    }
}
#endif
