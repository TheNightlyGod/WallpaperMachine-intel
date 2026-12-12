import XCTest
@testable import WallpaperMachine

/// Depot manifests as Steam's CDN serves them, and Steam's encryption of their names and chunks.
final class SteamDepotManifestTests: XCTestCase {
    private let key = SteamTestDepot.key
    private let iv = SteamTestDepot.iv
    private let appID = SteamTestDepot.appID
    private let manifestID = SteamTestDepot.manifestID

    func testSteamEncryptionRoundTripsAndRejectsTheWrongKey() throws {
        let plain = Data("scene.pkg".utf8)
        let encrypted = try SteamDepotCrypto.encrypt(plain, key: key, iv: iv)
        XCTAssertEqual(try SteamDepotCrypto.decrypt(encrypted, key: key), plain)
        // A wrong key fails the padding or yields other bytes; chunks are caught by their SHA-1.
        XCTAssertNotEqual(try? SteamDepotCrypto.decrypt(encrypted, key: Data(repeating: 9, count: 32)), plain)
        XCTAssertThrowsError(try SteamDepotCrypto.decrypt(Data(count: 5), key: key))
    }

    func testManifestReadsFilesAndDecryptsTheirNames() throws {
        let names = [#"materials\sky.png"#, "project.json"]
        var manifest = try SteamDepotManifest(try SteamTestDepot.manifest(names: names, encrypted: true, chunks: [[], []]))
        XCTAssertTrue(manifest.filenamesEncrypted)
        try manifest.decryptFilenames(key: key)
        XCTAssertEqual(manifest.files.map(\.path), ["materials/sky.png", "project.json"])
        XCTAssertEqual(manifest.depotID, appID)
        XCTAssertEqual(manifest.manifestID, manifestID)
        XCTAssertThrowsError(try SteamDepotManifest(Data([1, 2, 3, 4, 5, 6, 7, 8])))
    }

    /// A manifest read from a plain server is whatever the network path delivered, and a
    /// download takes its figures for the room it checks and makes: one whose figures do not
    /// add up must not parse.
    func testAManifestWhoseFileSizesDoNotFitTogetherDoesNotParse() throws {
        let half: UInt64 = 1 << 63
        func manifest(sizes: [UInt64]) throws -> SteamDepotManifest {
            try SteamDepotManifest(try SteamTestDepot.manifest(names: ["a", "b"], encrypted: false,
                                                               chunks: [[], []], sizes: sizes))
        }
        XCTAssertThrowsError(try manifest(sizes: [half, half]))
        XCTAssertEqual(try manifest(sizes: [half, half - 1]).totalSize, .max)
    }

    func testAManifestWithAChunkPastTheEndOfItsFileDoesNotParse() throws {
        let piece = Data(repeating: 7, count: 10)
        func manifest(size: UInt64, offset: UInt64) throws -> SteamDepotManifest {
            try SteamDepotManifest(try SteamTestDepot.manifest(names: ["a.bin"], encrypted: false,
                                                               chunks: [[(piece, offset)]], sizes: [size]))
        }
        XCTAssertEqual(try manifest(size: 30, offset: 20).files.first?.chunks.count, 1, "a chunk may end where its file ends")
        XCTAssertThrowsError(try manifest(size: 30, offset: 21), "one byte past the end")
        XCTAssertThrowsError(try manifest(size: 1, offset: 1 << 40), "far past the end")
        XCTAssertThrowsError(try manifest(size: .max, offset: .max - 4), "an end that wraps past UInt64.max")
    }
}
