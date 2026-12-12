import Foundation
import XCTest
@testable import WallpaperMachine

/// The strict rules a file from outside has to meet field by field, and where a schema says the
/// first broken one is.
final class RawJSONSchemaTests: XCTestCase {
    private enum Flavor: String {
        case sweet, sour
    }

    private struct FieldRow {
        let label: String
        let field: RawJSONField
        let accepted: [Any]
        let refused: [Any]
    }

    private static let inner = RawJSONSchema(fields: ["on": .bool])

    private static let outer = RawJSONSchema(fields: [
        "name": .string { !$0.isEmpty },
        "count": RawJSONField.integer { $0 >= 0 }.nullable,
        "inner": RawJSONField.object(inner).nullable,
    ])

    private static let fieldRows: [FieldRow] = [
        FieldRow(label: "a Boolean", field: .bool, accepted: [true, false], refused: [1, 0, "true", NSNull()]),
        FieldRow(label: "a choice", field: .choice(Flavor.self), accepted: ["sweet", "sour"],
                 refused: ["bitter", "Sweet", "", 1, true, NSNull()]),
        FieldRow(label: "a whole number from 1 to 5", field: .integer { (1...5).contains($0) }, accepted: [1, 5, 3.0],
                 refused: [0, 6, 3.5, true, "3", NSNull()]),
        FieldRow(label: "a number from 0 to 1", field: .number { (0...1).contains($0) }, accepted: [0, 0.5, 1, NSNumber(value: 1)],
                 refused: [1.5, -0.5, true, "0.5", Double.nan, Double.infinity, NSNull()]),
        FieldRow(label: "a string of at most three characters", field: .string { $0.count <= 3 }, accepted: ["", "abc"],
                 refused: ["abcd", 7, ["a"], NSNull()]),
        FieldRow(label: "a list of at most two strings", field: .strings { $0.count <= 2 }, accepted: [[String](), ["a", "b"]],
                 refused: [["a", "b", "c"], [1], ["a", 1] as [Any], "a", NSNull()]),
        FieldRow(label: "a Boolean or null", field: RawJSONField.bool.nullable, accepted: [true, NSNull()], refused: [1, "true"]),
        FieldRow(label: "an object", field: .object(inner), accepted: [[String: Any](), ["on": true]],
                 refused: [["on": 1], ["off": true], [true], NSNull()]),
    ]

    func testEachRuleTakesItsOwnKindOfValueAndNoOther() {
        for row in Self.fieldRows {
            for value in row.accepted {
                XCTAssertTrue(row.field.accepts(value), "\(row.label) takes \(value)")
            }
            for value in row.refused {
                XCTAssertFalse(row.field.accepts(value), "\(row.label) refuses \(value)")
            }
        }
    }

    func testASchemaNamesTheKeysThatLeadToWhatBrokeIt() {
        let rows: [(label: String, value: Any, path: [String]?)] = [
            ("every field right", ["name": "a", "count": 2, "inner": ["on": true]], nil),
            ("no field at all", [String: Any](), nil),
            ("null where the rule allows it", ["count": NSNull(), "inner": NSNull()], nil),
            ("a list instead of an object", ["name"], []),
            ("a key the schema does not have", ["title": "a"], ["title"]),
            ("a field that breaks its rule", ["name": ""], ["name"]),
            ("null where the rule does not allow it", ["name": NSNull()], ["name"]),
            ("a field of the object inside", ["inner": ["on": 1]], ["inner", "on"]),
            ("a key the object inside does not have", ["inner": ["off": true]], ["inner", "off"]),
            ("a number where the object inside belongs", ["inner": 5], ["inner"]),
            ("an unknown key beside a field that breaks its rule", ["name": "", "title": "a"], ["title"]),
        ]
        for row in rows {
            XCTAssertEqual(Self.outer.rejectedPath(in: row.value), row.path, row.label)
            XCTAssertEqual(Self.outer.accepts(row.value), row.path == nil, row.label)
        }
    }
}
