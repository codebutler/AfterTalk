// XPCLogMessage.swift
// AfterTalk
//
// Simple log message - just captures Logger output

#if os(macOS)
public import Foundation

/// Log message capturing os.log output from AfterTalkHelper
@objc(XPCLogMessage)
public final class XPCLogMessage: NSObject, NSSecureCoding, @unchecked Sendable {
    public static var supportsSecureCoding: Bool { true }

    @objc public let timestamp: Date
    @objc public let level: String      // debug, info, error, fault
    @objc public let category: String   // e.g. "handler", "main"
    @objc public let message: String

    public init(level: String, category: String, message: String) {
        self.timestamp = Date()
        self.level = level
        self.category = category
        self.message = message
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard let timestamp = coder.decodeObject(of: NSDate.self, forKey: "timestamp") as? Date,
              let level = coder.decodeObject(of: NSString.self, forKey: "level") as? String,
              let category = coder.decodeObject(of: NSString.self, forKey: "category") as? String,
              let message = coder.decodeObject(of: NSString.self, forKey: "message") as? String
        else {
            return nil
        }
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(timestamp as NSDate, forKey: "timestamp")
        coder.encode(level as NSString, forKey: "level")
        coder.encode(category as NSString, forKey: "category")
        coder.encode(message as NSString, forKey: "message")
    }
}
#endif
