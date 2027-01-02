// RemoteKeyboardKeys.swift
// AfterTalkGUI
//
// The keys without a printed character that are passed on to a Mac under control.

import CImGui
import Utilities

/// Navigation and editing keys with their codes on a Mac keyboard (*Inside Macintosh: Macintosh Toolbox
/// Essentials*, Figure 2-10, and the character codes of `Events.h`).
@MainActor
enum RemoteKeyboardKeys {
    typealias Code = ClassicMacADBKeyCode

    static let all: [(key: ImGuiKey, code: UInt8, character: UInt8)] = [
        (ImGuiKey_Enter, Code.returnKey, 0x0D),
        (ImGuiKey_KeypadEnter, Code.kpEnter, 0x03),
        (ImGuiKey_Backspace, Code.delete, 0x08),
        (ImGuiKey_Delete, Code.forwardDelete, 0x7F),
        (ImGuiKey_Tab, Code.tab, 0x09),
        (ImGuiKey_Escape, Code.escape, 0x1B),
        (ImGuiKey_Home, Code.home, 0x01),
        (ImGuiKey_End, Code.end, 0x04),
        (ImGuiKey_PageUp, Code.pageUp, 0x0B),
        (ImGuiKey_PageDown, Code.pageDown, 0x0C),
        (ImGuiKey_LeftArrow, Code.leftArrow, 0x1C),
        (ImGuiKey_RightArrow, Code.rightArrow, 0x1D),
        (ImGuiKey_UpArrow, Code.upArrow, 0x1E),
        (ImGuiKey_DownArrow, Code.downArrow, 0x1F),
    ]
}
