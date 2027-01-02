// StoredSettings.swift
// AfterTalkGUI
//
// Saves a service's settings as one JSON object in the app's preferences.

import Foundation

/// The settings a service keeps between launches: each one listed once, with the name it is
/// stored under and the property that holds it.
///
/// A setting that is missing or no longer readable keeps the value it has. Passwords never go
/// here; services keep them in the Keychain (`GUIKeychain`).
@MainActor
struct StoredSettings<Service: AnyObject> {
    struct Field {
        fileprivate let name: String
        fileprivate let read: @MainActor (Service) -> any Encodable
        fileprivate let restore: @MainActor (Service, Data, JSONDecoder) -> Void
    }

    /// Preferences key of the stored object.
    let key: String
    let fields: [Field]

    func save(_ service: Service, to defaults: UserDefaults = .standard) {
        var object: [String: AnyEncodable] = [:]
        for field in fields { object[field.name] = AnyEncodable(value: field.read(service)) }
        guard let data = try? JSONEncoder().encode(object) else { return }
        defaults.set(data, forKey: key)
    }

    /// Whether settings were stored before.
    func areStored(in defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: key) != nil
    }

    /// - Returns: whether settings were stored before.
    @discardableResult
    func load(into service: Service, from defaults: UserDefaults = .standard) -> Bool {
        guard let data = defaults.data(forKey: key) else { return false }
        for field in fields {
            let decoder = JSONDecoder()
            decoder.userInfo[.settingName] = field.name
            field.restore(service, data, decoder)
        }
        return true
    }
}

extension StoredSettings.Field {
    /// A setting stored just as the property holds it.
    @MainActor
    static func value<Value: Codable>(
        _ name: String, _ property: ReferenceWritableKeyPath<Service, Value>
    ) -> Self {
        .value(name, get: { $0[keyPath: property] }, set: { $0[keyPath: property] = $1 })
    }

    /// A text setting where an empty stored text means "use the default".
    @MainActor
    static func nonEmpty(_ name: String, _ property: ReferenceWritableKeyPath<Service, String>) -> Self {
        .value(name, get: { $0[keyPath: property] }, set: { if !$1.isEmpty { $0[keyPath: property] = $1 } })
    }

    /// A setting that is converted or checked on its way in or out.
    @MainActor
    static func value<Value: Codable>(
        _ name: String,
        get: @escaping @MainActor (Service) -> Value,
        set: @escaping @MainActor (Service, Value) -> Void
    ) -> Self {
        Self(
            name: name,
            read: { get($0) },
            restore: { service, data, decoder in
                guard let stored = try? decoder.decode(StoredMember<Value>.self, from: data) else { return }
                set(service, stored.value)
            }
        )
    }
}

/// Encodes a value whose type is not known at compile time.
private struct AnyEncodable: Encodable {
    let value: any Encodable

    func encode(to encoder: any Encoder) throws {
        try value.encode(to: encoder)
    }
}

private extension CodingUserInfoKey {
    static let settingName = CodingUserInfoKey(rawValue: "settingName")!
}

/// One member of the stored object, chosen by the decoder's `settingName`.
private struct StoredMember<Value: Decodable>: Decodable {
    let value: Value

    private struct Name: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: any Decoder) throws {
        let name = Name(stringValue: decoder.userInfo[.settingName] as? String ?? "")
        value = try decoder.container(keyedBy: Name.self).decode(Value.self, forKey: name)
    }
}
