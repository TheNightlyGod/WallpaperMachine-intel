import AppKit
import CryptoKit
import XCTest
@testable import WallpaperMachine

/// The file name a poster gets from its display, its original and its frame.
final class PosterNameTests: XCTestCase {
    private static let sonoma = DesktopPicture(
        url: URL(fileURLWithPath: "/Users/Shared/Wallpapers/Sonoma.heic"),
        scaling: Int(NSImageScaling.scaleProportionallyUpOrDown.rawValue), allowClipping: true, fill: [0, 0, 0, 1])

    /// The names the ledger gave these posters before the name had a type of its own, with one
    /// thing changed at a time from the first row.
    private static let names: [(changed: String, display: String, original: DesktopPicture, frame: UInt8, name: String)]
        = {
        func changing(_ change: (inout DesktopPicture) -> Void) -> DesktopPicture {
            var picture = sonoma
            change(&picture)
            return picture
        }
        return [
            ("nothing", "1", sonoma, 1, "poster-8ef0b6cd6e26a3c45bf1bf6b807b727e659980d6ac5569cb1d2fd1389af93eb1.jpg"),
            ("the display", "2", sonoma, 1, "poster-9afad0288857a51b6f43cfd8279bab8f2398da8dc3a2b62e859e365cb2d0064d.jpg"),
            ("the frame", "1", sonoma, 2, "poster-d2904f63da3964230c7ed3b47bad9ad24e02ff08c66c1ff7a73f51ec0b81ef5d.jpg"),
            ("the original's file", "1", changing { $0.url = URL(fileURLWithPath: "/Users/Shared/Wallpapers/Beach.jpg") }, 1,
             "poster-62096bf319740b7536c2aeb967daebc3a078061e0bf43b9e27cd78e2a55564cb.jpg"),
            ("the original's scaling", "1", changing { $0.scaling = Int(NSImageScaling.scaleNone.rawValue) }, 1,
             "poster-524f95bc749af1f1bf2151973c299a81fe100453c7547354a01dcdbd234d455e.jpg"),
            ("the original's clipping", "1", changing { $0.allowClipping = false }, 1,
             "poster-57a056db9fdfedcd179b00832e5f1ba19336d7393d7ee15c146f40de1a9aaa93.jpg"),
            ("the original's fill", "1", changing { $0.fill = [] }, 1,
             "poster-3ff024cd644609a455205c9cb56f458b4fca731e73b7bb4e1b1c3a92876116f9.jpg"),
            ("the original's native options", "1", changing { $0.nativeOptions = Data([1, 2, 3]) }, 1,
             "poster-dbf37c9fc7e499384e1b1f5da28a9c4544aafc338dca140e1f1b2033d230b21a.jpg"),
        ]
    }()

    /// The hash of a one-byte frame, as the ledger takes it once per display.
    private static func digest(_ frame: UInt8) -> Data { Data(SHA256.hash(data: Data([frame]))) }

    func testANameIsTheOneTheLedgerGaveTheSamePoster() throws {
        for row in Self.names {
            let name = try PosterName.make(display: row.display, original: row.original, digest: Self.digest(row.frame))
            XCTAssertEqual(name, row.name, "changed: \(row.changed)")
        }
    }

    func testEveryCombinationOfDisplayOriginalAndFrameHasANameOfItsOwn() throws {
        var beach = Self.sonoma
        beach.url = URL(fileURLWithPath: "/Users/Shared/Wallpapers/Beach.jpg")
        let combinations: [(String, DesktopPicture, UInt8)] = ["1", "2"].flatMap { display in
            [Self.sonoma, beach].flatMap { original in [UInt8(1), 2].map { (display, original, $0) } }
        }
        var names: Set<String> = []
        for (display, original, frame) in combinations {
            let name = try PosterName.make(display: display, original: original, digest: Self.digest(frame))
            XCTAssertEqual(try PosterName.make(display: display, original: original, digest: Self.digest(frame)), name,
                           "the same poster, the same name")
            XCTAssertTrue(name.hasPrefix("poster-") && name.hasSuffix("." + DesktopPosterEncoder.fileExtension), name)
            names.insert(name)
        }
        XCTAssertEqual(names.count, combinations.count, "a name never stands for two posters")
    }

    func testAnOriginalThatCannotBeWrittenAsJSONGetsNoName() {
        var original = Self.sonoma
        original.fill = [.nan, 0, 0, 1]
        XCTAssertThrowsError(try PosterName.make(display: "1", original: original, digest: Self.digest(1)))
    }
}
