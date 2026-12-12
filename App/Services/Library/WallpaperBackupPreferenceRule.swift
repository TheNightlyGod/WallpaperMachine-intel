import Foundation

/// One preference a backup may carry, and what its value has to be before a restore writes it.
/// A key is allowed because it has a rule, so the list of keys and their checks cannot drift
/// apart.
struct WallpaperBackupPreferenceRule: Sendable {
    let key: String
    /// False refuses the value with the backup's own failure. An error thrown by the store or
    /// the decoder that owns the value refuses it too, and reaches the caller as it was thrown.
    let accepts: @Sendable (Any) throws -> Bool

    /// A preference stored as a plain value: a Boolean, a number, text, a list or a record.
    static func value(_ key: String, _ field: RawJSONField) -> Self {
        Self(key: key) { field.accepts($0) }
    }

    /// A store's own archive, checked by the store.
    static func archive(_ key: String, _ validate: @escaping @Sendable (Data) throws -> Void) -> Self {
        Self(key: key) { value in
            guard let data = value as? Data else { return false }
            try validate(data)
            return true
        }
    }

    /// JSON that has to decode as `Record` first. `accepts` then judges the record, and may read
    /// the bytes again for what the decoder let pass.
    static func json<Record: Decodable>(
        _ key: String, _: Record.Type, _ accepts: @escaping @Sendable (Record, Data) throws -> Bool
    ) -> Self {
        Self(key: key) { value in
            guard let data = value as? Data else { return false }
            return try accepts(JSONDecoder().decode(Record.self, from: data), data)
        }
    }
}
