import CImGui

/// Framework-managed tracker for the currently focused `Window` and the most recently
/// focused non-palette window.
///
/// Updated automatically by `Window.render()`, preventing floating toolbars/palettes
/// (`Window(..., isPalette: true)`) from stealing document focus from menus and actions.
@MainActor
public final class WindowFocusTracker {
    public static let shared = WindowFocusTracker()

    /// Name/ID of the window focused during the most recent completed frame.
    public private(set) var focusedWindowName: String?

    /// Name/ID of the most recently focused non-palette window.
    public private(set) var lastNonPaletteWindowName: String?

    private var frameFocusedWindow: String?

    public func beginFrame() {
        frameFocusedWindow = nil
    }

    public func recordFocus(windowName: String, isPalette: Bool) {
        frameFocusedWindow = windowName
        focusedWindowName = windowName
        if !isPalette {
            lastNonPaletteWindowName = windowName
        }
    }

    public func endFrame() {
        if let frameFocusedWindow {
            focusedWindowName = frameFocusedWindow
        }
    }
}
