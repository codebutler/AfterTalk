import CImGui

/// Styles that are made from a plain font while drawing, as QuickDraw does.
public struct TextLook: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let bold = TextLook(rawValue: 1)
    public static let italic = TextLook(rawValue: 2)
    public static let underline = TextLook(rawValue: 4)

    /// Draws a line of text. It is as wide as without the styles.
    ///
    /// - Parameter width: How wide the text is, for the line below it. Measured if it is left out.
    public func draw(
        _ text: String, font: UnsafeMutablePointer<ImFont>, size: Float, at position: ImVec2, color: ImU32, width: Float? = nil,
        on drawList: UnsafeMutablePointer<ImDrawList>
    ) {
        text.withCString {
            CImGui_AddStyledText(drawList, font, size, position.x, position.y, color, $0, contains(.bold), contains(.italic))
        }
        if contains(.underline), !text.allSatisfy({ $0 == " " }) {
            let y = position.y + size - 1, width = width ?? font.pointee.CalcTextSizeA(size, .greatestFiniteMagnitude, 0, text).x
            // Not `ImDrawList.AddLine`: its default argument, used in this module, crashes the browser build's compiler.
            CImGui_DrawListAddLine(drawList, position.x, y, position.x + width, y, color, contains(.bold) ? 1.5 : 1)
        }
    }
}
