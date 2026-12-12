import Foundation

/// A closed set of fields for one JSON object: a key the table does not name breaks it, and so
/// does a named field whose value breaks its rule. A field that is absent breaks nothing.
///
/// A type whose `init(from:)` repairs a bad value instead of refusing it declares one beside that
/// initializer. Every check that stands in front of the decoder (a backup being restored, a sync
/// folder's snapshot) asks the same table, so a field added to the type is added in one place.
struct RawJSONSchema: Sendable {
    let fields: [String: RawJSONField]

    /// Nil when `value` is an object that meets the schema. Otherwise the keys that lead to what
    /// broke it: none when `value` is not an object, one for a key the schema does not have or a
    /// field that breaks its rule, more for a field of an object inside.
    ///
    /// A key the schema does not have is reported before any field's value is read.
    func rejectedPath(in value: Any) -> [String]? {
        guard let object = value as? [String: Any] else { return [] }
        if let unknown = object.keys.first(where: { fields[$0] == nil }) { return [unknown] }
        for (key, item) in object {
            if let path = fields[key]?.rejectedPath(item) { return [key] + path }
        }
        return nil
    }

    func accepts(_ value: Any) -> Bool { rejectedPath(in: value) == nil }
}
