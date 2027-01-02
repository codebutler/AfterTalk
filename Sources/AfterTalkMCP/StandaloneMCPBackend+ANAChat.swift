// StandaloneMCPBackend+ANAChat.swift
// AfterTalkMCP
//
// Text chat with the person at a Mac (`ana_chat`, opcodes `0x0035` and `0x0036`).

#if !os(WASI)
import AppleNetworkAssistant
import Foundation
public import MCP

extension StandaloneMCPBackend {
    public func anaChat(
        action: String,
        target: String?,
        anaSessionID: String?,
        message: String?,
        adminName: String?,
        sinceSequence: UInt64?,
        waitSeconds: Double?,
        disconnectSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let lowerAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveAdmin = {
            let trimmed = adminName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "AfterTalk" : trimmed
        }()
        let cursor = sinceSequence ?? 0
        let waitDurationSecs = max(0.0, min(waitSeconds ?? 0.0, 30.0))

        switch lowerAction {
        case "start":
            let (managed, _, isNew) = try await acquireANASession(
                target: target,
                anaSessionID: anaSessionID,
                transport: transport,
                credentials: credentials,
                timeoutSeconds: timeoutSeconds,
                keepSession: true
            )
            do {
                let chat: ANAChatSession
                if let existing = anaSessions[managed.id]?.activeChat, await existing.state == .active {
                    chat = existing
                } else {
                    chat = try await managed.session.startTextChat(adminName: effectiveAdmin)
                    anaSessions[managed.id]?.activeChat = chat
                }
                var sentMessages: [ANAChatMessage] = []
                if let initial = message, !initial.isEmpty {
                    sentMessages = try await chat.sendMessage(initial)
                }
                if waitDurationSecs > 0 {
                    await waitForRemoteChatActivity(chat: chat, sinceSequence: cursor, maxSeconds: waitDurationSecs)
                }
                return await encodeANAChatSnapshot(
                    action: lowerAction,
                    managed: managed,
                    chat: chat,
                    sinceSequence: cursor,
                    sent: sentMessages
                )
            } catch {
                if isNew {
                    await endANASession(managed)
                }
                throw error
            }

        case "send":
            guard let msgText = message, !msgText.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("Action 'send' requires a non-empty 'message'.")
            }
            let (managed, _, isNew) = try await acquireANASession(
                target: target,
                anaSessionID: anaSessionID,
                transport: transport,
                credentials: credentials,
                timeoutSeconds: timeoutSeconds,
                keepSession: true
            )
            do {
                let chat: ANAChatSession
                if let existing = anaSessions[managed.id]?.activeChat, await existing.state == .active {
                    chat = existing
                } else {
                    chat = try await managed.session.startTextChat(adminName: effectiveAdmin)
                    anaSessions[managed.id]?.activeChat = chat
                }
                let baselineSeq = await chat.messages.last?.sequence ?? cursor
                let sentMessages = try await chat.sendMessage(msgText)
                if waitDurationSecs > 0 {
                    let afterSentSeq = sentMessages.last?.sequence ?? baselineSeq
                    await waitForRemoteChatActivity(chat: chat, sinceSequence: afterSentSeq, maxSeconds: waitDurationSecs)
                }
                return await encodeANAChatSnapshot(
                    action: lowerAction,
                    managed: managed,
                    chat: chat,
                    sinceSequence: cursor,
                    sent: sentMessages
                )
            } catch {
                if isNew {
                    await endANASession(managed)
                }
                throw error
            }

        case "read":
            guard let sid = anaSessionID, !sid.isEmpty,
                  let managed = anaSessions[sid],
                  let chat = managed.activeChat else {
                throw AfterTalkMCPError.invalidArgument("No active Text Chat for ana_session_id '\(anaSessionID ?? "")'. Call ana_chat with action='start' first.")
            }
            anaSessions[sid]?.lastUsed = Date()
            if waitDurationSecs > 0 {
                await waitForRemoteChatActivity(chat: chat, sinceSequence: cursor, maxSeconds: waitDurationSecs)
            }
            return await encodeANAChatSnapshot(
                action: lowerAction,
                managed: managed,
                chat: chat,
                sinceSequence: cursor,
                sent: nil
            )

        case "close":
            guard let sid = anaSessionID, !sid.isEmpty,
                  let managed = anaSessions[sid] else {
                return .object([
                    "ok": .bool(true),
                    "action": .string("close"),
                    "closed": .bool(false),
                    "ana_session_id": .string(anaSessionID ?? ""),
                ])
            }
            let chat = managed.activeChat
            if let chat {
                await chat.close()
                anaSessions[sid]?.activeChat = nil
            }
            let snapshot: Value
            if let chat {
                snapshot = await encodeANAChatSnapshot(
                    action: lowerAction,
                    managed: managed,
                    chat: chat,
                    sinceSequence: cursor,
                    sent: nil
                )
            } else {
                snapshot = .object([
                    "ok": .bool(true),
                    "action": .string("close"),
                    "ana_session_id": .string(sid),
                    "target": .string(managed.target),
                    "state": .string(ANAChatState.closed.rawValue),
                ])
            }
            if disconnectSession {
                _ = await closeANASession(id: sid)
            }
            return snapshot

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown ana_chat action '\(action)'. Expected start, send, read, or close.")
        }
    }

    private func waitForRemoteChatActivity(
        chat: ANAChatSession,
        sinceSequence: UInt64,
        maxSeconds: Double
    ) async {
        let deadline = ContinuousClock.now.advanced(by: MCPArgument.duration(seconds: maxSeconds, minimumMilliseconds: 50))
        let initialDraft = await chat.peerLiveText
        while ContinuousClock.now < deadline {
            let state = await chat.state
            let msgs = await chat.messages
            let hasNewRemote = msgs.contains { $0.sequence > sinceSequence && $0.sender == .remote }
            if hasNewRemote || state != .active {
                return
            }
            let draft = await chat.peerLiveText
            if !draft.isEmpty && draft != initialDraft {
                try? await Task.sleep(for: .milliseconds(150))
                if await chat.messages.contains(where: { $0.sequence > sinceSequence && $0.sender == .remote }) {
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func encodeANAChatSnapshot(
        action: String,
        managed: ManagedANASession,
        chat: ANAChatSession,
        sinceSequence: UInt64,
        sent: [ANAChatMessage]?
    ) async -> Value {
        let state = await chat.state
        let allMessages = await chat.messages
        let filtered = allMessages.filter { $0.sequence > sinceSequence }
        let peerDraft = await chat.peerLiveText
        let localLine = await chat.localLiveText
        let closeReason = await chat.closeReason
        let rxKeepalives = await chat.receivedKeepaliveCount
        let txKeepalives = await chat.sentKeepaliveCount

        let iso = ISO8601DateFormatter()
        let encodedMessages: [Value] = filtered.map { msg in
            .object([
                "sequence": .int(Int(msg.sequence)),
                "sender": .string(msg.sender.rawValue),
                "text": .string(msg.text),
                "timestamp": .string(iso.string(from: msg.timestamp)),
            ])
        }

        var obj: [String: Value] = [
            "ok": .bool(true),
            "action": .string(action),
            "ana_session_id": .string(managed.id),
            "target": .string(managed.target),
            "transport": .string(managed.transportType),
            "workstation_name": .string(chat.workstationName),
            "admin_name": .string(chat.adminName),
            "state": .string(state.rawValue),
            "peer_typing": .string(peerDraft),
            "local_live_line": .string(localLine),
            "messages": .array(encodedMessages),
            "message_count": .int(encodedMessages.count),
            "total_message_count": .int(allMessages.count),
            "last_sequence": .int(Int(allMessages.last?.sequence ?? 0)),
            "received_keepalives": .int(rxKeepalives),
            "sent_keepalives": .int(txKeepalives),
        ]
        if let closeReason {
            obj["close_reason"] = .string(closeReason.rawValue)
        }
        if let sent {
            obj["sent"] = .array(sent.map { .string($0.text) })
        }
        return .object(obj)
    }
}
#endif
