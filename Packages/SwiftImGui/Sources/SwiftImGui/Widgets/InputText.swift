import CImGui
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WASILibc)
import WASILibc
#endif

/// Calls `body` with a C buffer that holds `string`, and clears the buffer before freeing it.
///
/// - Parameters:
///   - bufferSize: How many bytes the user can fill, with the zero at the end. A longer `string` gets a
///     larger buffer: the field writes its buffer back with the first change, so what doesn't fit would be lost.
///   - body: Gets the buffer and its size.
func withUTF8InputBuffer<R>(
    _ string: String,
    bufferSize: Int,
    _ body: (UnsafeMutablePointer<CChar>, Int) -> R
) -> R {
    let bytes = Array(string.utf8)
    let size = max(1, bufferSize, bytes.count + 1)
    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: size)
    defer {
        CImGui_SecureZero(buffer, size)
        buffer.deallocate()
    }
    buffer.initialize(repeating: 0, count: size)
    bytes.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        memcpy(buffer, base, raw.count)
    }
    return body(buffer, size)
}

// MARK: - InputText

/// A single-line text input widget backed by a `Binding<String>`.
///
/// Handles String-to-C buffer conversion internally. The buffer is allocated to `bufferSize`
/// bytes, the current string is copied in, ImGui edits in-place, and the result is written
/// back to the binding.
public struct InputText: UIComponent {
    /// A stretch of the text and how it looks.
    public struct Run {
        let text: String
        let look: TextLook
        let color: ImU32?

        /// - Parameter color: `nil` for the usual color of text.
        public init(_ text: String, look: TextLook = [], color: ImU32? = nil) {
            (self.text, self.look, self.color) = (text, look, color)
        }
    }

    private let label: String
    private let text: Binding<String>
    private var bufferSize: Int
    private var flags: ImGuiInputTextFlags
    private var onChange: ((String) -> Void)?
    private var onSubmit: (() -> Void)?
    private var callback: ((InputTextCallbackData) -> Int32)?
    private var runs: ((String) -> [Run])?

    /// Creates a single-line text input.
    /// - Parameters:
    ///   - label: The widget label (also used as ImGui ID).
    ///   - text: A binding to the string value.
    ///   - bufferSize: Maximum buffer size in bytes (default 4096, enough for a path).
    ///   - flags: ImGui input text flags.
    public init(_ label: String, text: Binding<String>, bufferSize: Int = 4096, flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.text = text
        self.bufferSize = bufferSize
        self.flags = flags
    }

    /// Sets the internal buffer size.
    public func bufferSize(_ size: Int) -> InputText {
        var copy = self; copy.bufferSize = size; return copy
    }

    /// Sets the input text flags.
    public func flags(_ flags: ImGuiInputTextFlags) -> InputText {
        var copy = self; copy.flags = flags; return copy
    }

    /// Called when the text value changes.
    public func onChange(_ handler: @escaping (String) -> Void) -> InputText {
        var copy = self; copy.onChange = handler; return copy
    }

    /// Called when the user presses Enter/Return while this input is focused.
    public func onSubmit(_ handler: @escaping () -> Void) -> InputText {
        var copy = self; copy.onSubmit = handler; return copy
    }

    /// Sets a raw callback that is invoked by ImGui during text input processing.
    ///
    /// The callback receives an `InputTextCallbackData` and returns an `Int32` status code.
    /// You must also set the appropriate `ImGuiInputTextFlags_Callback*` flags for the
    /// callback to fire, or use one of the convenience modifiers instead.
    ///
    /// - Parameter handler: The callback closure.
    public func callback(_ handler: @escaping (InputTextCallbackData) -> Int32) -> InputText {
        var copy = self; copy.callback = handler; return copy
    }

    /// Adds a character filter callback. Return `true` to accept the character, `false` to reject it.
    ///
    /// Automatically adds `ImGuiInputTextFlags_CallbackCharFilter` to the flags.
    public func onCharFilter(_ filter: @escaping (ImWchar) -> Bool) -> InputText {
        var copy = self
        copy.flags |= Int32(ImGuiInputTextFlags_CallbackCharFilter.rawValue)
        let existingCallback = copy.callback
        copy.callback = { data in
            if data.eventFlag == Int32(ImGuiInputTextFlags_CallbackCharFilter.rawValue) {
                if !filter(data.eventChar) {
                    data.eventChar = 0
                    return 1
                }
            }
            return existingCallback?(data) ?? 0
        }
        return copy
    }

    /// Adds a completion callback, invoked when the user presses TAB.
    ///
    /// Automatically adds `ImGuiInputTextFlags_CallbackCompletion` to the flags.
    public func onCompletion(_ handler: @escaping (InputTextCallbackData) -> Void) -> InputText {
        var copy = self
        copy.flags |= Int32(ImGuiInputTextFlags_CallbackCompletion.rawValue)
        let existingCallback = copy.callback
        copy.callback = { data in
            if data.eventFlag == Int32(ImGuiInputTextFlags_CallbackCompletion.rawValue) {
                handler(data)
            }
            return existingCallback?(data) ?? 0
        }
        return copy
    }

    /// Adds a history callback, invoked when the user presses Up/Down arrows.
    ///
    /// Automatically adds `ImGuiInputTextFlags_CallbackHistory` to the flags.
    public func onHistory(_ handler: @escaping (InputTextCallbackData) -> Void) -> InputText {
        var copy = self
        copy.flags |= Int32(ImGuiInputTextFlags_CallbackHistory.rawValue)
        let existingCallback = copy.callback
        copy.callback = { data in
            if data.eventFlag == Int32(ImGuiInputTextFlags_CallbackHistory.rawValue) {
                handler(data)
            }
            return existingCallback?(data) ?? 0
        }
        return copy
    }

    /// Adds a callback that fires on every frame while the input is active.
    ///
    /// Automatically adds `ImGuiInputTextFlags_CallbackAlways` to the flags.
    public func onAlways(_ handler: @escaping (InputTextCallbackData) -> Void) -> InputText {
        var copy = self
        copy.flags |= Int32(ImGuiInputTextFlags_CallbackAlways.rawValue)
        let existingCallback = copy.callback
        copy.callback = { data in
            if data.eventFlag == Int32(ImGuiInputTextFlags_CallbackAlways.rawValue) {
                handler(data)
            }
            return existingCallback?(data) ?? 0
        }
        return copy
    }

    /// Shows the text with styles. Gives the whole text in stretches, or nothing if all of it is plain.
    public func styled(_ runs: @escaping (String) -> [Run]) -> InputText {
        var copy = self; copy.runs = runs; return copy
    }

    /// Dear ImGui draws a field in one color, so it leaves the text out, and this puts it in the same place.
    private func draw(_ runs: [Run], color: ImU32) {
        guard let drawList = ImGui.GetWindowDrawList(), let font = ImGui.GetFont() else { return }
        let size = ImGui.GetFontSize(), padding = ImGui.GetStyle().pointee.FramePadding
        let from = ImGui.GetItemRectMin(), to = ImGui.GetItemRectMax()
        var x = from.x + padding.x - CImGui_InputTextScrollX(ImGui.GetItemID())
        drawList.pointee.PushClipRect(ImVec2(from.x + 3, from.y), ImVec2(to.x - 3, to.y), true)
        for run in runs {
            // Not `CalcTextSize`, which rounds up, so that the cursor and clicks would be beside the letters.
            let width = font.pointee.CalcTextSizeA(size, .greatestFiniteMagnitude, 0, run.text, nil, nil).x
            run.look.draw(
                run.text, font: font, size: size, at: ImVec2(x, from.y + padding.y), color: run.color ?? color, width: width,
                on: drawList
            )
            x += width
        }
        drawList.pointee.PopClipRect()
    }

    public func render() {
        let currentValue = text.value
        let padY = ImGui.GetStyle().pointee.FramePadding.y
        ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(5.0, padY))
        defer { ImGui.PopStyleVar(1) }
        let isStyled = runs.map { !$0(currentValue).isEmpty } ?? false
        let color = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1)
        if isStyled { ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), 0 as ImU32) }
        defer {
            if isStyled {
                ImGui.PopStyleColor(1)
                if let runs = runs?(text.value) { draw(runs.isEmpty ? [Run(text.value)] : runs, color: color) }
            }
        }
        let result: (Bool, String?) = withUTF8InputBuffer(currentValue, bufferSize: bufferSize) { buffer, safeSize in
            let changed: Bool
            if let callback = callback {
                let context = InputTextCallbackContext(callback)
                let userDataPtr = Unmanaged.passUnretained(context).toOpaque()
                changed = withExtendedLifetime(context) {
                    ImGui.InputText(label, buffer, safeSize, flags, inputTextTrampoline, userDataPtr)
                }
            } else {
                changed = ImGui.InputText(label, buffer, safeSize, flags, nil, nil)
            }
            return (changed, changed ? String(cString: buffer) : nil)
        }

        if result.0, let newValue = result.1, newValue != currentValue {
            text.value = newValue
            onChange?(newValue)
        }
        if (ImGui.IsItemFocused() || ImGui.IsItemDeactivatedAfterEdit()),
           (ImGui.IsKeyPressed(ImGuiKey_Enter, false) || ImGui.IsKeyPressed(ImGuiKey_KeypadEnter, false)) {
            if let onSubmit {
                MainActor.assumeIsolated {
                    KeyboardNavState.shared.markEnterConsumed()
                }
                onSubmit()
            } else {
                MainActor.assumeIsolated {
                    KeyboardNavState.shared.markSingleLineInputSubmittedWithoutHandler()
                }
            }
        }
    }
}

// MARK: - InputTextMultiline

/// A multi-line text input widget backed by a `Binding<String>`.
public struct InputTextMultiline: UIComponent {
    private let label: String
    private let hint: String
    private let text: Binding<String>
    private var bufferSize: Int
    private var size: ImVec2
    private var flags: ImGuiInputTextFlags
    private var onChange: ((String) -> Void)?
    private var callback: ((InputTextCallbackData) -> Int32)?

    /// Creates a multi-line text input.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - hint: Placeholder text shown while the text is empty.
    ///   - text: A binding to the string value.
    ///   - bufferSize: Maximum buffer size in bytes (default 1024).
    ///   - size: The widget size (default 0,0 = auto).
    ///   - flags: ImGui input text flags.
    public init(_ label: String, hint: String = "", text: Binding<String>, bufferSize: Int = 1024, size: ImVec2 = ImVec2(0, 0), flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.hint = hint
        self.text = text
        self.bufferSize = bufferSize
        self.size = size
        self.flags = flags
    }

    /// Sets the internal buffer size.
    public func bufferSize(_ size: Int) -> InputTextMultiline {
        var copy = self; copy.bufferSize = size; return copy
    }

    /// Sets the widget size.
    public func size(_ size: ImVec2) -> InputTextMultiline {
        var copy = self; copy.size = size; return copy
    }

    /// Sets the input text flags.
    public func flags(_ flags: ImGuiInputTextFlags) -> InputTextMultiline {
        var copy = self; copy.flags = flags; return copy
    }

    /// Called when the text value changes.
    public func onChange(_ handler: @escaping (String) -> Void) -> InputTextMultiline {
        var copy = self; copy.onChange = handler; return copy
    }

    /// Sets a raw callback that is invoked by ImGui during text input processing.
    public func callback(_ handler: @escaping (InputTextCallbackData) -> Int32) -> InputTextMultiline {
        var copy = self; copy.callback = handler; return copy
    }

    public func render() {
        let currentValue = text.value
        let padY = ImGui.GetStyle().pointee.FramePadding.y
        ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(5.0, padY))
        defer { ImGui.PopStyleVar(1) }
        let origin = ImGui.GetCursorScreenPos()
        defer {
            if text.value.isEmpty && !hint.isEmpty { drawHint(at: origin) }
        }
        let result: (Bool, String?) = withUTF8InputBuffer(currentValue, bufferSize: bufferSize) { buffer, safeSize in
            let changed: Bool
            if let callback = callback {
                let context = InputTextCallbackContext(callback)
                let userDataPtr = Unmanaged.passUnretained(context).toOpaque()
                changed = withExtendedLifetime(context) {
                    ImGui.InputTextMultiline(label, buffer, safeSize, size, flags, inputTextTrampoline, userDataPtr)
                }
            } else {
                changed = ImGui.InputTextMultiline(label, buffer, safeSize, size, flags, nil, nil)
            }
            return (changed, changed ? String(cString: buffer) : nil)
        }

        if result.0, let newValue = result.1, newValue != currentValue {
            text.value = newValue
            onChange?(newValue)
        }
    }

    /// Dear ImGui has placeholder text for single-line fields only.
    private func drawHint(at origin: ImVec2) {
        let padding = ImGui.GetStyle().pointee.FramePadding
        let color = ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
        guard let drawList = ImGui.GetWindowDrawList() else { return }
        hint.withCString {
            drawList.pointee.AddText(
                ImVec2((origin.x + padding.x).rounded(), (origin.y + padding.y).rounded()), color, $0, nil
            )
        }
    }
}

// MARK: - InputTextWithHint

/// A single-line text input with placeholder hint text.
public struct InputTextWithHint: UIComponent {
    private let label: String
    private let hint: String
    private let text: Binding<String>
    private var bufferSize: Int
    private var flags: ImGuiInputTextFlags
    private var onChange: ((String) -> Void)?
    private var onSubmit: (() -> Void)?
    private var callback: ((InputTextCallbackData) -> Int32)?

    /// Creates a single-line text input with a hint.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - hint: Placeholder text shown when the input is empty.
    ///   - text: A binding to the string value.
    ///   - bufferSize: Maximum buffer size in bytes (default 4096, enough for a path).
    ///   - flags: ImGui input text flags.
    public init(_ label: String, hint: String, text: Binding<String>, bufferSize: Int = 4096, flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.hint = hint
        self.text = text
        self.bufferSize = bufferSize
        self.flags = flags
    }

    /// Sets the internal buffer size.
    public func bufferSize(_ size: Int) -> InputTextWithHint {
        var copy = self; copy.bufferSize = size; return copy
    }

    /// Sets the input text flags.
    public func flags(_ flags: ImGuiInputTextFlags) -> InputTextWithHint {
        var copy = self; copy.flags = flags; return copy
    }

    /// Called when the text value changes.
    public func onChange(_ handler: @escaping (String) -> Void) -> InputTextWithHint {
        var copy = self; copy.onChange = handler; return copy
    }

    /// Called when the user presses Enter/Return while this input is focused.
    public func onSubmit(_ handler: @escaping () -> Void) -> InputTextWithHint {
        var copy = self; copy.onSubmit = handler; return copy
    }

    /// Sets a raw callback that is invoked by ImGui during text input processing.
    public func callback(_ handler: @escaping (InputTextCallbackData) -> Int32) -> InputTextWithHint {
        var copy = self; copy.callback = handler; return copy
    }

    public func render() {
        let currentValue = text.value
        let padY = ImGui.GetStyle().pointee.FramePadding.y
        ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(5.0, padY))
        defer { ImGui.PopStyleVar(1) }
        let result: (Bool, String?) = withUTF8InputBuffer(currentValue, bufferSize: bufferSize) { buffer, safeSize in
            let changed: Bool
            if let callback = callback {
                let context = InputTextCallbackContext(callback)
                let userDataPtr = Unmanaged.passUnretained(context).toOpaque()
                changed = withExtendedLifetime(context) {
                    ImGui.InputTextWithHint(label, hint, buffer, safeSize, flags, inputTextTrampoline, userDataPtr)
                }
            } else {
                changed = ImGui.InputTextWithHint(label, hint, buffer, safeSize, flags, nil, nil)
            }
            return (changed, changed ? String(cString: buffer) : nil)
        }

        if result.0, let newValue = result.1, newValue != currentValue {
            text.value = newValue
            onChange?(newValue)
        }
        if (ImGui.IsItemFocused() || ImGui.IsItemDeactivatedAfterEdit()),
           (ImGui.IsKeyPressed(ImGuiKey_Enter, false) || ImGui.IsKeyPressed(ImGuiKey_KeypadEnter, false)) {
            if let onSubmit {
                MainActor.assumeIsolated {
                    KeyboardNavState.shared.markEnterConsumed()
                }
                onSubmit()
            } else {
                MainActor.assumeIsolated {
                    KeyboardNavState.shared.markSingleLineInputSubmittedWithoutHandler()
                }
            }
        }
    }
}
