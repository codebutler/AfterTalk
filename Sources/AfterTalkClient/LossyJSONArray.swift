// LossyJSONArray.swift
// AfterTalkClient
//
// Decodes a saved list so that one record that cannot be read does not lose the others.

import Foundation

/// Decodes a JSON array element by element.
///
/// Decoding the array as a whole fails if any element is invalid. For a saved list, that would
/// show an empty list, and the next save would erase every record.
enum LossyJSONArray {
    /// One element, or `nil` if it does not decode.
    private struct Element<T: Decodable>: Decodable {
        let value: T?

        init(from decoder: any Decoder) throws {
            value = try? T(from: decoder)
        }
    }

    /// - Returns: The elements that decode, in order, and how many did not. Data that is not a
    ///   JSON array counts as one unreadable element.
    static func decode<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        using decoder: JSONDecoder
    ) -> (elements: [T], unreadableCount: Int) {
        guard let all = try? decoder.decode([Element<T>].self, from: data) else { return ([], 1) }
        let elements = all.compactMap(\.value)
        return (elements, all.count - elements.count)
    }

    /// Copies `url` to a new sibling file, for a list whose next save drops unreadable records.
    static func keepOriginal(of url: URL) {
        let copy = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).unreadable-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.copyItem(at: url, to: copy)
    }
}
