// DecodingErrorExplanation.swift
// Utilities
//
// Says what is wrong with a JSON text, and where.

extension DecodingError {
    /// What is wrong and where, such as `services[0]: missing "kind"`. The description from Foundation names neither.
    public var explanation: String {
        func text(_ path: [any CodingKey], _ problem: String) -> String {
            let place = path.reduce("") { place, key in
                if let index = key.intValue { return "\(place)[\(index)]" }
                return place.isEmpty ? key.stringValue : "\(place).\(key.stringValue)"
            }
            return place.isEmpty ? problem : "\(place): \(problem)"
        }
        switch self {
        case .keyNotFound(let key, let context):
            return text(context.codingPath, "missing \"\(key.stringValue)\"")
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return text(context.codingPath, context.debugDescription)
        @unknown default:
            return "invalid data"
        }
    }
}
