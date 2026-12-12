import Foundation

/// The strict rule one raw value has to meet where a lenient reader would quietly put a default
/// in its place: a field of a JSON object before a `Decodable` initializer reads it, or a
/// preference as a property list hands it back.
struct RawJSONField: Sendable {
    /// Nil when the value meets the rule. Otherwise where it broke: no keys for the value itself,
    /// or the keys that lead to the field inside it that broke.
    let rejectedPath: @Sendable (Any) -> [String]?

    func accepts(_ value: Any) -> Bool { rejectedPath(value) == nil }

    /// A Boolean, never a number.
    static let bool = RawJSONField(accepts: { StrictJSONValue.bool($0) != nil })

    /// The raw value of one of `Choice`'s cases.
    static func choice<Choice: RawRepresentable>(_: Choice.Type) -> RawJSONField where Choice.RawValue == String {
        RawJSONField(accepts: { ($0 as? String).flatMap(Choice.init(rawValue:)) != nil })
    }

    /// A whole number, never a Boolean, that `accepts` allows.
    static func integer(_ accepts: @escaping @Sendable (Int) -> Bool) -> RawJSONField {
        RawJSONField(accepts: { StrictJSONValue.integer($0).map(accepts) ?? false })
    }

    /// A finite number, never a Boolean, that `accepts` allows.
    static func number(_ accepts: @escaping @Sendable (Double) -> Bool) -> RawJSONField {
        RawJSONField(accepts: { StrictJSONValue.number($0).map(accepts) ?? false })
    }

    static func string(_ accepts: @escaping @Sendable (String) -> Bool) -> RawJSONField {
        RawJSONField(accepts: { ($0 as? String).map(accepts) ?? false })
    }

    /// A list of nothing but strings that `accepts` allows.
    static func strings(_ accepts: @escaping @Sendable ([String]) -> Bool) -> RawJSONField {
        RawJSONField(accepts: { ($0 as? [String]).map(accepts) ?? false })
    }

    /// An object that meets `schema`. What breaks it is reported with the keys that lead there.
    static func object(_ schema: RawJSONSchema) -> RawJSONField {
        RawJSONField(rejectedPath: { schema.rejectedPath(in: $0) })
    }

    /// The same rule, also met by an explicit `null`.
    var nullable: RawJSONField {
        RawJSONField(rejectedPath: { [rejectedPath] in $0 is NSNull ? nil : rejectedPath($0) })
    }
}

extension RawJSONField {
    /// A rule that is one question about the value.
    init(accepts: @escaping @Sendable (Any) -> Bool) {
        self.init(rejectedPath: { accepts($0) ? nil : [] })
    }
}
