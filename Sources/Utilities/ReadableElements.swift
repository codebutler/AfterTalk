/// The elements of an encoded array that can be decoded. The others are left out instead of failing the whole
/// array, for lists whose entries come from different senders.
public struct ReadableElements<Element: Decodable>: Decodable {
    public let elements: [Element]

    private struct Entry: Decodable {
        let element: Element?

        init(from decoder: any Decoder) {
            element = try? Element(from: decoder)
        }
    }

    public init(from decoder: any Decoder) throws {
        elements = try [Entry](from: decoder).compactMap(\.element)
    }
}

extension ReadableElements: Sendable where Element: Sendable {}
