import Foundation
import XCTest
@testable import WallpaperMachine

/// What `StrictJSONValue` reads from the values a property list or `JSONSerialization` hands
/// over, where `true` and `1` are the same class.
final class StrictJSONValueTests: XCTestCase {
    private struct Row {
        let label: String
        let value: Any?
        var bool: Bool?
        var number: Double?
        var integer: Int?
    }

    /// A reading a row leaves out is nil: the value is not that.
    private static let rows: [Row] = [
        Row(label: "true", value: true, bool: true),
        Row(label: "false", value: false, bool: false),
        Row(label: "an NSNumber made from true", value: NSNumber(value: true), bool: true),
        Row(label: "kCFBooleanFalse", value: kCFBooleanFalse, bool: false),
        Row(label: "1", value: 1, number: 1, integer: 1),
        Row(label: "0", value: 0, number: 0, integer: 0),
        Row(label: "an NSNumber made from 1", value: NSNumber(value: 1), number: 1, integer: 1),
        Row(label: "-2", value: -2, number: -2, integer: -2),
        Row(label: "3.0", value: 3.0, number: 3, integer: 3),
        Row(label: "3.5", value: 3.5, number: 3.5),
        Row(label: "a Float", value: Float(2.5), number: 2.5),
        Row(label: "a UInt8", value: UInt8(7), number: 7, integer: 7),
        Row(label: "the largest Int", value: Int.max, number: Double(Int.max), integer: .max),
        Row(label: "the smallest Int", value: Int.min, number: Double(Int.min), integer: .min),
        Row(label: "one past the largest Int", value: UInt64(1) << 63, number: 9_223_372_036_854_775_808),
        Row(label: "1e300", value: 1e300, number: 1e300),
        Row(label: "infinity", value: Double.infinity),
        Row(label: "minus infinity", value: -Double.infinity),
        Row(label: "NaN", value: Double.nan),
        Row(label: "the text 1", value: "1"),
        Row(label: "the text true", value: "true"),
        Row(label: "a list", value: [1]),
        Row(label: "null", value: NSNull()),
        Row(label: "nothing", value: nil),
    ]

    func testEachValueReadsAsTheTableSays() {
        for row in Self.rows {
            XCTAssertEqual(StrictJSONValue.bool(row.value), row.bool, "as a Boolean: \(row.label)")
            XCTAssertEqual(StrictJSONValue.number(row.value), row.number, "as a number: \(row.label)")
            XCTAssertEqual(StrictJSONValue.integer(row.value), row.integer, "as a whole number: \(row.label)")
        }
    }

    func testWhatJSONSerializationReadsKeepsBooleansAndNumbersApart() throws {
        let json = Data(#"[true,false,1,0,1.0,1.5,null,"1"]"#.utf8)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [Any])

        XCTAssertEqual(values.map { StrictJSONValue.bool($0) }, [true, false, nil, nil, nil, nil, nil, nil])
        XCTAssertEqual(values.map { StrictJSONValue.number($0) }, [nil, nil, 1, 0, 1, 1.5, nil, nil])
        XCTAssertEqual(values.map { StrictJSONValue.integer($0) }, [nil, nil, 1, 0, 1, nil, nil, nil])
    }

    func testWhatAPropertyListReadsKeepsBooleansAndNumbersApart() throws {
        let stored: [String: Any] = ["flag": true, "count": 1, "ratio": 0.5]
        let data = try PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0)
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let keys = ["flag", "count", "ratio"]

        XCTAssertEqual(keys.map { StrictJSONValue.bool(values[$0]) }, [true, nil, nil])
        XCTAssertEqual(keys.map { StrictJSONValue.number(values[$0]) }, [nil, 1, 0.5])
        XCTAssertEqual(keys.map { StrictJSONValue.integer(values[$0]) }, [nil, 1, nil])
    }
}
