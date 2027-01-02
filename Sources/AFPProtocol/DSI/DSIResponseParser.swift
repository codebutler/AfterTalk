// DSIResponseParser.swift
// AfterTalk
//
// Pure functions for parsing DSI protocol responses
// These functions are network-independent and fully testable

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Reads the replies of the Data Stream Interface.
public enum DSIResponseParser {

    // MARK: - Open Session Response

    /// Result from parsing an OpenSession response
    public struct OpenSessionResult: Sendable, Equatable {
        public let serverQuantum: UInt32
        /// The largest request the server explicitly advertised (option 0x00), or nil if omitted.
        public let requestQuantum: UInt32?
        public let attentionQuantum: UInt32
        public let sessionID: UInt32

        public init(
            serverQuantum: UInt32 = 65536,
            attentionQuantum: UInt32,
            sessionID: UInt32,
            requestQuantum: UInt32? = nil
        ) {
            self.serverQuantum = requestQuantum ?? serverQuantum
            self.requestQuantum = requestQuantum
            self.attentionQuantum = attentionQuantum
            self.sessionID = sessionID
        }
    }

    /// Parse OpenSession response options
    /// - Parameter payload: Response payload data
    /// - Returns: Parsed session parameters
    public static func parseOpenSessionResponse(_ payload: Data) -> OpenSessionResult {
        var serverQuantum: UInt32 = 65536  // Default per DSI spec
        var requestQuantum: UInt32?
        var attentionQuantum: UInt32 = 1024  // Default
        var sessionID: UInt32 = 0

        payload.withParserSpan { input in
            while !input.isEmpty {
                guard let optionType = try? UInt8(parsing: &input),
                      let optionLength = try? UInt8(parsing: &input) else {
                    break
                }

                // Truncated TLV option: break immediately instead of looping forever
                guard input.count >= Int(optionLength) else {
                    break
                }

                switch optionType {
                case 0x00:  // Server Request Quantum (per DSI spec)
                    if optionLength == 4 {
                        if let q = try? UInt32(parsingBigEndian: &input) {
                            requestQuantum = q
                            serverQuantum = q
                        }
                    } else {
                        _ = try? Data(parsing: &input, byteCount: Int(optionLength))
                    }
                case 0x01:  // Attention Quantum
                    if optionLength == 4 {
                        attentionQuantum = (try? UInt32(parsingBigEndian: &input)) ?? 1024
                    } else {
                        _ = try? Data(parsing: &input, byteCount: Int(optionLength))
                    }
                case 0x02:  // Server Session ID (AFP 3.1+)
                    if optionLength == 4 {
                        sessionID = (try? UInt32(parsingBigEndian: &input)) ?? 0
                    } else {
                        _ = try? Data(parsing: &input, byteCount: Int(optionLength))
                    }
                default:
                    // Skip unknown options
                    _ = try? Data(parsing: &input, byteCount: Int(optionLength))
                }
            }
        }

        return OpenSessionResult(
            serverQuantum: serverQuantum,
            attentionQuantum: attentionQuantum,
            sessionID: sessionID,
            requestQuantum: requestQuantum
        )
    }

    // MARK: - Attention Flags

    /// Attention flags from DSIAttention packets (AFP spec: upper 4 bits are flags, lower 12 bits are countdown/status)
    public struct AttentionFlags: OptionSet, Sendable {
        public let rawValue: UInt16

        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        /// Bit 15: Server is shutting down
        public static let serverShutdown = AttentionFlags(rawValue: 0x8000)
        /// Bit 14: Server crash / unexpected shutdown
        public static let serverCrash = AttentionFlags(rawValue: 0x4000)
        /// Bit 13: Server has a message for the user (fetch via FPGetSrvrMsg)
        public static let serverMessage = AttentionFlags(rawValue: 0x2000)
        /// Bit 12: Do not reconnect (per AFP spec; also aliased as `serverDisconnect`)
        public static let dontReconnect = AttentionFlags(rawValue: 0x1000)
        /// Alias for bit 12 (disconnect / do not reconnect)
        public static let serverDisconnect = AttentionFlags(rawValue: 0x1000)

        /// Lower 12 bits: minutes until shutdown (0x0FFF indicates shutdown cancelled when `.serverShutdown` is set)
        public var shutdownMinutes: UInt16 {
            return rawValue & 0x0FFF
        }

        /// Whether the attention packet cancels a previously announced shutdown (`0x8FFF`, `0x9FFF`, `0xAFFF`, `0xBFFF`).
        ///
        /// Spec: *AFP Version 2.1* p. 12; verified against `AppleShare Client 3.8.8` (`DRVR 41 @ 0x103e`):
        /// the `0x0FFF` sentinel is only a shutdown/disconnect cancellation when bit 15 (`0x8000`) is also set.
        public var isShutdownCancelled: Bool {
            return contains(.serverShutdown) && (rawValue & 0x0FFF) == 0x0FFF
        }

        /// Whether this is an AFP 2.2+ Server Notification (`0x3001`, upper nibble `0x3` with notify bit 0 set).
        ///
        /// Verified against `AppleShare Client 3.8.8` (`DRVR 41 @ 0x0cde` → `FUN_0000282e`): triggers
        /// volume/directory cache invalidation without issuing `FPGetSrvrMsg`.
        public var isServerNotification: Bool {
            return (rawValue & 0xF000) == 0x3000 && (rawValue & 0x0001) != 0
        }

        /// Check if this represents a shutdown notification
        public var isShutdownNotification: Bool {
            return contains(.serverShutdown) || contains(.serverCrash)
        }
    }

    /// Parse attention payload to extract flags
    /// - Parameter payload: Attention packet payload (at least 2 bytes)
    /// - Returns: Parsed attention flags, or empty flags if payload too short
    public static func parseAttentionFlags(_ payload: Data) -> AttentionFlags {
        guard payload.count >= 2 else {
            return []
        }

        let rawFlags = UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1])
        return AttentionFlags(rawValue: rawFlags)
    }

    /// Describe attention flags as human-readable strings
    public static func describeAttentionFlags(_ flags: AttentionFlags) -> [String] {
        var descriptions: [String] = []

        if flags.contains(.serverShutdown) {
            if flags.isShutdownCancelled {
                descriptions.append("Server shutdown cancelled")
            } else {
                descriptions.append("Server shutting down (\(flags.shutdownMinutes) min)")
            }
        }
        if flags.contains(.serverCrash) {
            descriptions.append("Server going down for maintenance")
        }
        if flags.contains(.serverMessage) {
            descriptions.append("Server message available")
        }
        if flags.contains(.dontReconnect) {
            descriptions.append("Disconnect requested (do not reconnect)")
        }

        return descriptions
    }
}
