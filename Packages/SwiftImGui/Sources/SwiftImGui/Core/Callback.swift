import CImGui

// MARK: - InputTextCallbackData

/// Swift-friendly wrapper around `ImGuiInputTextCallbackData`.
///
/// Provides safe access to the callback data fields and helper methods
/// without requiring callers to work with raw pointers.
public struct InputTextCallbackData {
    /// The underlying ImGui callback data pointer.
    public let rawPointer: UnsafeMutablePointer<ImGuiInputTextCallbackData>

    /// Creates a wrapper around the raw ImGui callback data.
    public init(rawPointer: UnsafeMutablePointer<ImGuiInputTextCallbackData>) {
        self.rawPointer = rawPointer
    }

    // MARK: - Read-only properties

    /// The specific callback event flag that triggered this callback.
    public var eventFlag: ImGuiInputTextFlags {
        rawPointer.pointee.EventFlag
    }

    /// The full set of flags passed to `InputText`.
    public var flags: ImGuiInputTextFlags {
        rawPointer.pointee.Flags
    }

    /// The key that triggered a Completion or History callback.
    public var eventKey: ImGuiKey {
        rawPointer.pointee.EventKey
    }

    /// The buffer size in bytes (capacity + 1 for null terminator).
    public var bufSize: Int32 {
        rawPointer.pointee.BufSize
    }

    // MARK: - Read-write properties

    /// The character input for CharFilter callbacks.
    /// Set to zero to discard the character.
    public var eventChar: ImWchar {
        get { rawPointer.pointee.EventChar }
        nonmutating set { rawPointer.pointee.EventChar = newValue }
    }

    /// The current cursor position within the text buffer.
    public var cursorPos: Int32 {
        get { rawPointer.pointee.CursorPos }
        nonmutating set { rawPointer.pointee.CursorPos = newValue }
    }

    /// The start of the current selection range.
    public var selectionStart: Int32 {
        get { rawPointer.pointee.SelectionStart }
        nonmutating set { rawPointer.pointee.SelectionStart = newValue }
    }

    /// The end of the current selection range.
    public var selectionEnd: Int32 {
        get { rawPointer.pointee.SelectionEnd }
        nonmutating set { rawPointer.pointee.SelectionEnd = newValue }
    }

    /// The current text in the buffer as a Swift `String`.
    public var buf: String {
        guard let ptr = rawPointer.pointee.Buf else { return "" }
        return String(cString: ptr)
    }

    /// The length of the text in the buffer (in bytes), excluding null terminator.
    public var bufTextLen: Int32 {
        get { rawPointer.pointee.BufTextLen }
        nonmutating set { rawPointer.pointee.BufTextLen = newValue }
    }

    /// Whether the buffer has been modified. Set to `true` after modifying `Buf` directly.
    public var bufDirty: Bool {
        get { rawPointer.pointee.BufDirty }
        nonmutating set { rawPointer.pointee.BufDirty = newValue }
    }

    // MARK: - Helper methods

    /// Deletes characters from the buffer at the given position.
    /// - Parameters:
    ///   - pos: The byte position to start deleting from.
    ///   - count: The number of bytes to delete.
    public func deleteChars(pos: Int32, count: Int32) {
        rawPointer.pointee.DeleteChars(pos, count)
    }

    /// Inserts text into the buffer at the given position.
    /// - Parameters:
    ///   - pos: The byte position to insert at.
    ///   - text: The text to insert.
    public func insertChars(pos: Int32, text: String) {
        text.withCString { cStr in
            rawPointer.pointee.InsertChars(pos, cStr, nil)
        }
    }

    /// Selects all text in the buffer.
    public func selectAll() {
        rawPointer.pointee.SelectAll()
    }

    /// Clears the current selection.
    public func clearSelection() {
        rawPointer.pointee.ClearSelection()
    }

    /// Whether any text is currently selected.
    public var hasSelection: Bool {
        rawPointer.pointee.HasSelection()
    }
}

// MARK: - InputTextCallbackContext

/// Type-erased callback context that bridges a Swift closure to a C function pointer.
///
/// Stores the Swift closure on the heap so it can be passed through ImGui's `void* user_data`
/// parameter. A C-compatible trampoline function retrieves the context and invokes the closure.
public final class InputTextCallbackContext {
    /// The Swift closure to invoke when ImGui triggers the callback.
    public let handler: (InputTextCallbackData) -> Int32

    /// Creates a callback context wrapping the given handler closure.
    /// - Parameter handler: A closure that receives callback data and returns an `Int32` status.
    public init(_ handler: @escaping (InputTextCallbackData) -> Int32) {
        self.handler = handler
    }
}

// MARK: - Trampoline

/// C-compatible trampoline function that bridges ImGui callbacks to Swift closures.
///
/// This function is passed as the `ImGuiInputTextCallback` to ImGui. It extracts the
/// `InputTextCallbackContext` from `UserData` and invokes the stored Swift closure.
///
/// - Parameter data: The raw ImGui callback data pointer.
/// - Returns: The result from the Swift closure, or 0 if the data is invalid.
public func inputTextTrampoline(_ data: UnsafeMutablePointer<ImGuiInputTextCallbackData>?) -> Int32 {
    guard let data = data,
          let userData = data.pointee.UserData else { return 0 }
    let context = Unmanaged<InputTextCallbackContext>.fromOpaque(userData).takeUnretainedValue()
    return context.handler(InputTextCallbackData(rawPointer: data))
}
