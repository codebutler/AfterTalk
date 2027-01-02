// TemporaryValues.swift
// Shared
//
// Values that replace stored ones for a while, such as the passwords in the Keychain during a mount.

#if !os(WASI)
import Synchronization

/// Remembers what was stored before the first of several users replaced it, and gives it back after the last one.
///
/// If each user put back what it found, the second would find the value of the first, and store that for good.
public final class TemporaryValues: Sendable {
    /// A value that is replaced for now, and how many users replaced it.
    private struct Entry {
        var original: String?
        var current: String
        var users: Int
    }

    private let entries = Mutex<[String: Entry]>([:])

    public init() {}

    /// Replaces the value of `key`. Call ``end(_:restore:)`` or ``keep(_:)`` later.
    ///
    /// - Returns: `false`, with nothing changed, while another user needs a different value there.
    public func begin(_ key: String, value: String, load: () -> String?, store: () -> Void) -> Bool {
        entries.withLock { entries in
            if let entry = entries[key] {
                guard entry.current == value else { return false }
                entries[key]?.users += 1
            } else {
                entries[key] = Entry(original: load(), current: value, users: 1)
                store()
            }
            return true
        }
    }

    /// Ends one use. After the last, `restore` gets the value from before the first, `nil` if there was none.
    public func end(_ key: String, restore: (String?) -> Void) {
        entries.withLock { entries in
            guard var entry = entries[key] else { return }
            entry.users -= 1
            entries[key] = entry.users > 0 ? entry : nil
            if entry.users == 0 { restore(entry.original) }
        }
    }

    /// Ends one use whose value stays for good, also after the other uses end.
    public func keep(_ key: String) {
        entries.withLock { entries in
            guard var entry = entries[key] else { return }
            entry.users -= 1
            entry.original = entry.current
            entries[key] = entry.users > 0 ? entry : nil
        }
    }
}
#endif
