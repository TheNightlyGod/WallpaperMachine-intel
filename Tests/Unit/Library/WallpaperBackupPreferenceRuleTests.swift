import Foundation
import XCTest
@testable import WallpaperMachine

/// What each kind of rule takes a preference's value for, and whose error refuses it.
final class WallpaperBackupPreferenceRuleTests: XCTestCase {
    private struct StoreRefusal: Error, Equatable {}

    private struct Record: Decodable, Equatable {
        var name: String
    }

    private let bytes = Data(#"{"name":"Calm"}"#.utf8)

    func testAValueRuleAsksItsField() throws {
        let rule = WallpaperBackupPreferenceRule.value("WallpaperMachine.flag", .bool)

        XCTAssertEqual(rule.key, "WallpaperMachine.flag")
        XCTAssertTrue(try rule.accepts(true))
        XCTAssertFalse(try rule.accepts(NSNumber(value: 1)))
        XCTAssertFalse(try rule.accepts(Data("true".utf8)))
    }

    func testAnArchiveRuleHandsItsStoreTheBytesAndNothingElse() throws {
        let expected = bytes
        let rule = WallpaperBackupPreferenceRule.archive("WallpaperMachine.archive") { data in
            guard data == expected else { throw StoreRefusal() }
        }

        XCTAssertTrue(try rule.accepts(bytes))
        XCTAssertFalse(try rule.accepts("text"), "the store is not asked about a value that is not bytes")
        XCTAssertFalse(try rule.accepts(["name": "Calm"]))
    }

    func testAnArchiveRuleLetsTheStoresOwnErrorThrough() {
        let rule = WallpaperBackupPreferenceRule.archive("WallpaperMachine.archive") { _ in throw StoreRefusal() }

        XCTAssertThrowsError(try rule.accepts(bytes)) { XCTAssertEqual($0 as? StoreRefusal, StoreRefusal()) }
    }

    func testAJSONRuleDecodesFirstAndThenJudgesTheRecordWithItsBytes() throws {
        let expected = bytes
        let rule = WallpaperBackupPreferenceRule.json("WallpaperMachine.record", Record.self) { record, data in
            record == Record(name: "Calm") && data == expected
        }
        let refusing = WallpaperBackupPreferenceRule.json("WallpaperMachine.record", Record.self) { _, _ in false }

        XCTAssertTrue(try rule.accepts(bytes))
        XCTAssertFalse(try rule.accepts(Data(#"{"name":"Storm"}"#.utf8)))
        XCTAssertFalse(try refusing.accepts(bytes))
        XCTAssertFalse(try rule.accepts(#"{"name":"Calm"}"#), "text is not decoded")
    }

    func testAJSONRuleLetsTheDecodersAndTheOwnersErrorsThrough() {
        let throwing = WallpaperBackupPreferenceRule.json("WallpaperMachine.record", Record.self) { _, _ in throw StoreRefusal() }

        XCTAssertThrowsError(try throwing.accepts(Data(#"{"title":"Calm"}"#.utf8)), "the decoder refuses before the record is judged") {
            XCTAssertTrue($0 is DecodingError, "\($0)")
        }
        XCTAssertThrowsError(try throwing.accepts(bytes)) { XCTAssertEqual($0 as? StoreRefusal, StoreRefusal()) }
    }
}
