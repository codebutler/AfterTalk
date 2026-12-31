// AppleScriptCommand.swift
// AfterTalkGUI
//
// Arguments for /usr/bin/osascript.

#if !os(WASI)

/// Arguments for `/usr/bin/osascript`, for scripts that work with text from elsewhere.
///
/// The script itself never changes. Texts are passed after it, and the script reads them from the
/// `argv` of its `run` handler (osascript(1)), so there is nothing to quote.
enum AppleScriptCommand {
    /// Shows a notification.
    /// - Parameter title: Must not start with "-", which osascript would take for an option.
    static func notification(title: String, body: String) -> [String] {
        arguments(script: "display notification (item 2 of argv) with title (item 1 of argv)", texts: [title, body])
    }

    /// Runs a shell command as administrator, after macOS has asked for a password.
    static func administratorShell(_ command: String) -> [String] {
        arguments(script: "do shell script (item 1 of argv) with administrator privileges", texts: [command])
    }

    private static func arguments(script: String, texts: [String]) -> [String] {
        ["-e", "on run argv", "-e", script, "-e", "end run"] + texts
    }
}

#endif
