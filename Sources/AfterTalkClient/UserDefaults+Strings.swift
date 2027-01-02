// UserDefaults+Strings.swift
// AfterTalkClient

public import Foundation

/// Lists of strings in `UserDefaults`, as JSON. In the browser version `UserDefaults` crashes when it is given an array.
extension UserDefaults {
    public func setStrings(_ strings: [String], forKey key: String) {
        guard let data = try? JSONEncoder().encode(strings) else { return }
        set(data, forKey: key)
    }

    /// The list that `setStrings` saved, or nil.
    public func strings(forKey key: String) -> [String]? {
        data(forKey: key).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
    }
}
