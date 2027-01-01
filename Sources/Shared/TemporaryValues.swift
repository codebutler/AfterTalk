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
    private struct Entry {
        var original: String?
        var users: Int
    }

    private let entries = Mutex<[String: Entry]>([:])

    public init() {}

    /// Replaces the value of `key`. Call ``end(_:restore:)`` or ``keep(_:value:)`` later.
    public func begin(_ key: String, load: () -> String?, store: () -> Void) {
        entries.withLock { entries in
            entries[key, default: Entry(original: nil, users: 0)].users += 1
            if entries[key]?.users == 1 { entries[key]?.original = load() }
            store()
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
    public func keep(_ key: String, value: String) {
        entries.withLock { entries in
            guard var entry = entries[key] else { return }
            entry.users -= 1
            entry.original = value
            entries[key] = entry.users > 0 ? entry : nil
        }
    }
}
#endif
