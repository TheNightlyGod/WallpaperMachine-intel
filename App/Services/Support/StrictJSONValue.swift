import CoreFoundation
import Foundation

/// Reads a value that came out of `JSONSerialization` or a property list, where a Boolean and a
/// number are both `NSNumber` and a plain cast takes one for the other: `true as? Int` is 1 and
/// `1 as? Bool` is true.
///
/// A file from outside must not pass `1` where the app stores `true`, nor the reverse, so the
/// checks that stand in front of the stores (a backup being restored, a sync folder's snapshot)
/// read every Boolean and number through here.
enum StrictJSONValue {
    /// The Boolean, or nil for anything else, a number included.
    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// The finite number, or nil for anything else, a Boolean included.
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite
        else { return nil }
        return number.doubleValue
    }

    /// The whole number, or nil for anything else: a Boolean, a fraction, a number too large for
    /// an `Int`.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, let double = Self.number(number), double == Double(number.intValue)
        else { return nil }
        return number.intValue
    }
}
