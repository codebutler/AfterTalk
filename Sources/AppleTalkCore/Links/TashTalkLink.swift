// TashTalkLink.swift
// AppleTalkCore
//
// A real LocalTalk cable on a TashTalk adapter.

/// The LocalTalk cable at a TashTalk adapter, which is a serial device.
public struct TashTalkLink: AppleTalkLink {
    public static let typeName = "tashtalk"
    public static let name = "TashTalk"
    public static let cableName = "LocalTalk (TashTalk)"

    /// The path of the serial device, or ``TashTalkConstants/autoDeviceToken``.
    public let device: String

    public init(device: String) { self.device = device }

    public init?(interface: String) {
        guard let device = TashTalkConstants.parseSpec(interface) else { return nil }
        self.init(device: device)
    }

    public init(options: AppleTalkLinkSettings) {
        let text = options.serialDevice ?? options.interface ?? TashTalkConstants.autoDeviceToken
        self.init(
            device: TashTalkConstants.isAutoSpec(text)
                ? TashTalkConstants.autoDeviceToken : TashTalkConstants.parseSpec(text) ?? text
        )
    }

    public static func isNamed(by interface: String) -> Bool { TashTalkConstants.isTashTalkInterface(interface) }

    public static func isChosen(by options: AppleTalkLinkSettings) -> Bool { options.serialDevice != nil }

    public var interface: String { TashTalkConstants.interfaceString(device: device) }
    public var detail: String? { TashTalkConstants.shortDeviceName(for: device) }
    public var shortTitle: String { Self.name }

    #if !os(WASI)
    public func makeIO(socket: UInt8, isServerNode: Bool, preferredNode: UInt8?) -> any AppleTalkDatagramIO {
        TashTalkService(devicePath: device, isServerNode: isServerNode, preferredNode: preferredNode)
    }
    #endif
}
