import XCTest
@testable import WallpaperMachine

/// Chunk handling, content servers and whole Workshop downloads against a scripted Steam.
final class SteamContentClientTests: XCTestCase {
    private let key = SteamTestDepot.key
    private let iv = SteamTestDepot.iv
    private let appID = SteamTestDepot.appID
    private let itemID: UInt64 = 3_521_337_568
    private let manifestID = SteamTestDepot.manifestID

    func testDestinationsStayInsideTheDownloadFolder() throws {
        let root = URL(fileURLWithPath: "/tmp/item")
        XCTAssertEqual(try SteamContentClient.destination(of: "materials/sky.png", in: root).path,
                       "/tmp/item/materials/sky.png")
        for path in ["../escape", "/etc/hosts", "a/../../b", "", "./x"] {
            XCTAssertThrowsError(try SteamContentClient.destination(of: path, in: root), path)
        }
    }

    func testAChunkThatDoesNotMatchItsChecksumIsRejected() throws {
        let data = Data("real content".utf8)
        let chunk = SteamDepotManifest.Chunk(id: SteamDepotCrypto.sha1(Data("other".utf8)), offset: 0,
                                             originalSize: UInt32(data.count), compressedSize: 0)
        let packed = try SteamDepotCrypto.encrypt(PrefixDecompressor.pack(data), key: key, iv: iv)
        XCTAssertThrowsError(try SteamContentClient.unpack(packed, chunk: chunk, key: key, decompressor: PrefixDecompressor()))
    }

    func testDownloadingAWorkshopItemWritesEveryFileFromItsChunks() async throws {
        let steam = try await scriptedDownload()
        defer { steam.cleanUp() }
        let reports = ProgressLog()

        let item = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { done, total in
            reports.add(done, total)
        }

        XCTAssertEqual(item.title, "Lucy")
        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "materials/project.json")), steam.small)
        XCTAssertEqual(reports.last?.done, 3000 + UInt64(steam.small.count))
        XCTAssertEqual(reports.last?.total, 3000 + UInt64(steam.small.count))
        XCTAssertTrue(steam.fetcher.requests.allSatisfy { $0.hasPrefix("depot/") })
        await steam.connection.disconnect()
    }

    func testAnItemOfAnotherAppIsRefusedBeforeAnythingIsFetched() async throws {
        let steam = try await scriptedDownload(itemApp: 480)
        defer { steam.cleanUp() }
        do {
            _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
            XCTFail("expected the refusal")
        } catch {
            XCTAssertEqual(error as? SteamContentClient.Failure, .wrongApp(itemID, app: 480))
        }
        XCTAssertEqual(steam.fetcher.requests, [])
        await steam.connection.disconnect()
    }

    func testADownloadThatDoesNotFitFailsBeforeAnyChunkIsFetched() async throws {
        let steam = try await scriptedDownload(freeSpace: 1024)
        defer { steam.cleanUp() }
        do {
            _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
            XCTFail("expected the refusal")
        } catch {
            guard case .insufficientSpace(let needed, let available)? = error as? SteamContentClient.Failure else {
                return XCTFail("got \(error)")
            }
            XCTAssertEqual(available, 1024)
            XCTAssertGreaterThan(needed, available)
        }
        XCTAssertFalse(steam.fetcher.requests.contains { $0.contains("/chunk/") })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: steam.folder.path), [])
        await steam.connection.disconnect()
    }

    func testAServerThatAnswersAfterAnotherFailedIsTriedFirstFromThenOn() async throws {
        let steam = try await scriptedDownload(servers: [
            #"{"type":"CDN","host":"down.test","https_support":"mandatory"}"#,
            #"{"type":"CDN","host":"cdn.test","https_support":"optional"}"#,
        ], failingHost: "down.test")
        defer { steam.cleanUp() }

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(steam.fetcher.hosts.filter { $0 == "down.test" }.count, 1, "only the manifest tried the failing server")
        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        await steam.connection.disconnect()
    }

    func testCDNTimeoutsIdentifyTheResourceWithoutIncludingTheRequestPath() {
        for (kind, path) in [("manifest", "123/5/987654321"), ("chunk", "abcdef0123456789")] {
            let url = URL(string: "https://cdn.test/depot/42/\(kind)/\(path)")!
            let error = URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "Timeout fetching \(url)"])
            let detail = SteamContentClient.requestFailure(at: url, error: error)
            XCTAssertTrue(detail.contains(kind))
            XCTAssertTrue(detail.contains("cdn.test"))
            XCTAssertTrue(detail.contains(String(URLError.Code.timedOut.rawValue)))
            XCTAssertFalse(detail.contains("depot/"))
            XCTAssertFalse(detail.contains(url.lastPathComponent))
        }
    }

    func testAContentServerIsReachedOverHTTPSUnlessItOffersNone() throws {
        let json = #"""
            {"response":{"servers":[
            {"type":"CDN","host":"a.test","https_support":"mandatory"},
            {"type":"SteamCache","host":"b.test","https_support":"optional"},
            {"type":"CDN","host":"plain.test","https_support":"unavailable"},
            {"type":"CS","host":"cs.test","https_support":"mandatory"},
            {"type":"CDN","host":"c.test"}]}}
            """#
        let servers = try SteamContentClient.contentServers(fromJSON: Data(json.utf8))
        XCTAssertEqual(servers.map(\.base.absoluteString),
                       ["https://a.test/", "https://b.test/", "http://plain.test/", "https://c.test/"])
    }

    /// The directory's whole answer to an address in mainland China, for its cells and for none
    /// (read in December 2026): Steam's partner CDNs there, none of which offers HTTPS.
    func testADirectoryThatListsOnlyServersWithoutHTTPSStillDelivers() async throws {
        let steam = try await scriptedDownload(servers: [
            #"{"type":"CDN","source_id":29,"load":0,"weighted_load":50,"num_entries_in_client_list":1,"host":"st.dl.eccdnx.com","vhost":"st.dl.eccdnx.com","https_support":"unavailable","priority_class":5}"#,
            #"{"type":"CDN","source_id":30,"load":0,"weighted_load":50,"num_entries_in_client_list":1,"host":"dl.steam.clngaa.com","vhost":"dl.steam.clngaa.com","https_support":"unavailable","priority_class":4}"#,
            #"{"type":"CDN","source_id":33,"load":0,"weighted_load":50,"num_entries_in_client_list":1,"host":"xz.pphimalayanrt.com","vhost":"xz.pphimalayanrt.com","https_support":"unavailable","priority_class":5}"#,
        ])
        defer { steam.cleanUp() }

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "materials/project.json")), steam.small)
        XCTAssertEqual(Set(steam.fetcher.urls.map { $0.scheme ?? "" }), ["http"])
        await steam.connection.disconnect()
    }

    func testAServerThatDemandsACDNTokenIsAskedAgainWithTheOneSteamIssues() async throws {
        // Steam's own clients append the token to the address as it is, with or without its "?".
        for issued in ["auth_key=1796-0-0-9f", "?auth_key=1796-0-0-9f"] {
            let steam = try await scriptedDownload(
                servers: [#"{"type":"CDN","host":"auth.test","https_support":"unavailable"}"#],
                cdnTokens: CDNTokenOffice([(issued, Date(timeIntervalSinceNow: 3600))]))
            defer { steam.cleanUp() }
            steam.fetcher.faults["auth.test"] = .demandsToken { _ in "auth_key=1796-0-0-9f" }

            _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

            XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big, issued)
            let asked = try steam.cdnTokenRequests()
            XCTAssertEqual(asked.count, 1, "one token serves the manifest and every chunk")
            XCTAssertEqual(asked.first?.varint(1), UInt64(appID), "the depot")
            XCTAssertEqual(asked.first?.string(2), "auth.test")
            XCTAssertEqual(asked.first?.varint(3), UInt64(appID), "the app")
            XCTAssertEqual(steam.fetcher.urls.filter { $0.query == nil }.count, 1, "only the first request went without it")
            await steam.connection.disconnect()
        }
    }

    func testAServerThatRefusesWhereSteamIssuesNoTokenGivesWayToTheNext() async throws {
        let steam = try await scriptedDownload(servers: [
            #"{"type":"CDN","host":"auth.test","https_support":"unavailable"}"#,
            #"{"type":"CDN","host":"cdn.test","https_support":"mandatory"}"#,
        ])
        defer { steam.cleanUp() }
        steam.fetcher.faults["auth.test"] = .demandsToken { _ in "auth_key=unknown" }

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(try steam.cdnTokenRequests().count, 1)
        XCTAssertEqual(steam.fetcher.hosts.filter { $0 == "auth.test" }.count, 1, "refused once, then left alone")
        await steam.connection.disconnect()
    }

    func testARefusalDespiteTheTokenFailsTheDownloadWithoutCarryingTheToken() async throws {
        let steam = try await scriptedDownload(
            servers: [#"{"type":"CDN","host":"auth.test","https_support":"unavailable"}"#],
            cdnTokens: CDNTokenOffice([("auth_key=stale", Date(timeIntervalSinceNow: 3600))]))
        defer { steam.cleanUp() }
        steam.fetcher.faults["auth.test"] = .demandsToken { _ in "auth_key=current" }
        do {
            _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
            XCTFail("expected the refusal")
        } catch {
            guard case .http(let status, let url)? = error as? SteamContentClient.Failure else { return XCTFail("got \(error)") }
            XCTAssertEqual(status, 403)
            XCTAssertEqual(url.host(), "auth.test")
            XCTAssertNil(url.query)
            XCTAssertFalse(error.localizedDescription.contains("stale"))
        }
        XCTAssertEqual(try steam.cdnTokenRequests().count, 1, "a refused token is not asked for again")
        await steam.connection.disconnect()
    }

    func testACDNTokenPastItsExpiryIsReplaced() async throws {
        let steam = try await scriptedDownload(
            servers: [#"{"type":"CDN","host":"auth.test","https_support":"unavailable"}"#],
            parallelChunks: 1,
            cdnTokens: CDNTokenOffice([("k=first", Date(timeIntervalSinceNow: -60)), ("k=second", Date(timeIntervalSinceNow: 3600))]))
        defer { steam.cleanUp() }
        steam.fetcher.faults["auth.test"] = .demandsToken { $0.contains("/manifest/") ? "k=first" : "k=second" }

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(try steam.cdnTokenRequests().count, 2)
        await steam.connection.disconnect()
    }

    func testAServerBeyondTheFirstThreeGetsItsTurnAfterThePause() async throws {
        let steam = try await scriptedDownload(servers: ["one.test", "two.test", "three.test", "cdn.test"].map(server))
        defer { steam.cleanUp() }
        for host in ["one.test", "two.test", "three.test"] { steam.fetcher.faults[host] = .fails(times: .max) }

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(Array(steam.fetcher.hosts.prefix(4)), ["one.test", "two.test", "three.test", "cdn.test"])
        XCTAssertEqual(Set(steam.fetcher.hosts.dropFirst(4)), ["cdn.test"], "a server that failed is not asked first again")
        XCTAssertEqual(steam.pauses.all, [SteamContentClient.roundPause])
        await steam.connection.disconnect()
    }

    func testServersInPassingTroubleAreAskedAgainAfterThePause() async throws {
        let steam = try await scriptedDownload(servers: ["one.test", "two.test"].map(server))
        defer { steam.cleanUp() }
        steam.fetcher.faults["one.test"] = .fails(times: 1)
        steam.fetcher.faults["two.test"] = .fails(times: 1)

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(Array(steam.fetcher.hosts.prefix(3)), ["one.test", "two.test", "one.test"])
        XCTAssertEqual(steam.pauses.all, [SteamContentClient.roundPause])
        await steam.connection.disconnect()
    }

    func testADownloadFailsOnceEveryRoundOfServersHasFailed() async throws {
        let hosts = ["one.test", "two.test", "three.test", "four.test"]
        let steam = try await scriptedDownload(servers: hosts.map(server))
        defer { steam.cleanUp() }
        for host in hosts { steam.fetcher.faults[host] = .fails(times: .max) }
        do {
            _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
            XCTFail("expected the failure")
        } catch {
            guard case .http(let status, let url)? = error as? SteamContentClient.Failure else { return XCTFail("got \(error)") }
            XCTAssertEqual(status, 503)
            XCTAssertEqual(url.host(), "two.test", "the last server asked")
        }
        XCTAssertEqual(steam.fetcher.hosts, ["one.test", "two.test", "three.test", "four.test", "one.test", "two.test"])
        XCTAssertEqual(steam.pauses.all, [SteamContentClient.roundPause])
        await steam.connection.disconnect()
    }

    /// A network that tampers with plain HTTP, or a server that sends the wrong bytes, costs a
    /// request, not the download.
    func testAChunkThatDoesNotCheckOutIsFetchedFromTheNextServer() async throws {
        let steam = try await scriptedDownload(servers: ["bad.test", "cdn.test"].map(server), parallelChunks: 1)
        defer { steam.cleanUp() }
        steam.fetcher.faults["bad.test"] = .sendsAPage(for: "chunk")

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "materials/project.json")), steam.small)
        let chunksAskedOfIt = steam.fetcher.urls.filter { $0.host() == "bad.test" && $0.pathComponents.contains("chunk") }
        XCTAssertEqual(chunksAskedOfIt.count, 1, "the server that sent it gives way for the chunks that follow")
        XCTAssertEqual(steam.pauses.all, [])
        await steam.connection.disconnect()
    }

    func testAManifestThatDoesNotUnpackIsFetchedFromTheNextServer() async throws {
        let steam = try await scriptedDownload(servers: ["bad.test", "cdn.test"].map(server))
        defer { steam.cleanUp() }
        steam.fetcher.faults["bad.test"] = .sendsAPage(for: "manifest")

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(steam.fetcher.hosts.filter { $0 == "bad.test" }.count, 1)
        await steam.connection.disconnect()
    }

    /// Replaying one genuine chunk at an offset past its file is all a forged manifest needs to
    /// write beyond the room the download checked, so such a manifest is its server's failure.
    func testAManifestThatDoesNotAddUpIsFetchedFromTheNextServer() async throws {
        let steam = try await scriptedDownload(servers: ["bad.test", "cdn.test"].map(server))
        defer { steam.cleanUp() }
        let forged = try SteamTestDepot.manifest(names: ["scene.pkg"], encrypted: true,
                                                 chunks: [[(Data(steam.big.prefix(1000)), 4096)]], sizes: [1])
        steam.fetcher.faults["bad.test"] = .sends(PrefixDecompressor.pack(forged), inPlaceOf: "manifest")

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "scene.pkg")), steam.big)
        XCTAssertEqual(steam.fetcher.hosts.filter { $0 == "bad.test" }.count, 1, "its manifest was refused and nothing more asked of it")
        await steam.connection.disconnect()
    }

    /// Parsing a manifest takes many times its size, so what one unpacks to is bounded before
    /// it is parsed: past the limit it is its server's failure, however well formed.
    func testAManifestThatUnpacksPastTheLimitIsFetchedFromTheNextServer() async throws {
        let steam = try await scriptedDownload(servers: ["bad.test", "cdn.test"].map(server))
        defer { steam.cleanUp() }
        let oversized = try SteamTestDepot.manifest(names: ["other.json"], encrypted: true, chunks: [[(steam.small, 0)]],
                                                    sizes: [UInt64(steam.small.count)],
                                                    paddedTo: SteamContentClient.manifestLimit + 1)
        steam.fetcher.faults["bad.test"] = .sends(PrefixDecompressor.pack(oversized), inPlaceOf: "manifest")

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: steam.folder.path).sorted(), ["materials", "scene.pkg"])
        XCTAssertEqual(steam.fetcher.hosts.filter { $0 == "bad.test" }.count, 1, "its manifest was refused and nothing more asked of it")
        await steam.connection.disconnect()
    }

    func testAManifestThatUnpacksToTheLimitIsTaken() async throws {
        let steam = try await scriptedDownload(servers: ["large.test", "cdn.test"].map(server))
        defer { steam.cleanUp() }
        let largest = try SteamTestDepot.manifest(names: ["other.json"], encrypted: true, chunks: [[(steam.small, 0)]],
                                                  sizes: [UInt64(steam.small.count)],
                                                  paddedTo: SteamContentClient.manifestLimit)
        steam.fetcher.faults["large.test"] = .sends(PrefixDecompressor.pack(largest), inPlaceOf: "manifest")

        _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: steam.folder.path), ["other.json"])
        XCTAssertEqual(try Data(contentsOf: steam.folder.appending(path: "other.json")), steam.small)
        await steam.connection.disconnect()
    }

    func testACancelledRequestAsksNoFurtherServer() async throws {
        let steam = try await scriptedDownload(servers: ["slow.test", "cdn.test"].map(server))
        defer { steam.cleanUp() }
        steam.fetcher.faults["slow.test"] = .stalls
        let download = Task { [itemID, appID] in
            try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
        }
        try await waitUntil { steam.fetcher.hosts == ["slow.test"] }

        download.cancel()

        switch await download.result {
        case .success: XCTFail("a cancelled download delivers nothing")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(steam.fetcher.hosts, ["slow.test"])
        await steam.connection.disconnect()
    }

    func testCancellingEndsTheWaitBetweenRounds() async throws {
        let sleeper = ManualSleeper()
        let steam = try await scriptedDownload(failingHost: "cdn.test", sleep: sleeper.closure)
        defer { steam.cleanUp() }
        let download = Task { [itemID, appID] in
            try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
        }
        try await waitUntil { sleeper.pendingCount == 1 }

        download.cancel()

        switch await download.result {
        case .success: XCTFail("a cancelled download delivers nothing")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(steam.fetcher.hosts, ["cdn.test"], "the second round never began")
        await steam.connection.disconnect()
    }

    /// Steam answers with a zero code for a manifest it does not grant; no server delivers one for it.
    func testAManifestSteamGrantsNoCodeForIsNotAskedOfAnyServer() async throws {
        let steam = try await scriptedDownload(manifestCode: 0)
        defer { steam.cleanUp() }
        do {
            _ = try await steam.client.downloadWorkshopItem(itemID, of: appID, into: steam.folder) { _, _ in }
            XCTFail("expected the refusal")
        } catch {
            guard case .requestFailed? = error as? SteamCMConnection.Failure else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(steam.fetcher.requests, [])
        XCTAssertEqual(steam.pauses.all, [])
        await steam.connection.disconnect()
    }

    func testTheCurrentDepotManifestComesFromTheAppsProductInfo() async throws {
        let api = FakeSteamWebAPI()
        api.serve("ISteamDirectory/GetCMListForConnect/v1/",
                  json: #"{"response":{"serverlist":[{"endpoint":"cm.test:443","type":"websockets"}]}}"#)
        let token = SteamTestToken.token()
        let appInfo = #""appinfo" { "depots" { "431961" { "manifests" { "public" { "gid" "5060075082323178717" } } } } }"#
        let steam = ScriptedCMSocket { [appID] packet in
            switch packet.emsg {
            case SteamCMConnection.EMsg.clientLogon:
                return [ScriptedCMSocket.logOnReply(steamID: token.steamID)]
            case SteamCMConnection.EMsg.clientPICSProductInfoRequest:
                let asked = try? SteamProto.Message(packet.body).messages(2).first?.varint(1)
                var app = SteamProto.Writer()
                app.varint(1, asked ?? 0)
                app.bytes(5, Data(appInfo.utf8) + Data([0]))
                var body = SteamProto.Writer()
                body.message(1, app)
                return asked == UInt64(appID)
                    ? [ScriptedCMSocket.frame(8904, jobTarget: packet.header.fixed64(10), body: body)] : []
            default:
                return []
            }
        }
        let connection = SteamCMConnection(api: api, opener: steam, timeout: .seconds(5))
        try await connection.logOn(with: token, machineName: "Test Mac")
        let client = SteamContentClient(connection: connection, api: api, fetcher: FakeSteamContentFetcher(),
                                        decompressor: PrefixDecompressor())
        let manifest = try await client.currentManifestID(app: appID, depot: 431_961)
        XCTAssertEqual(manifest, 5_060_075_082_323_178_717)
        do {
            _ = try await client.currentManifestID(app: appID, depot: 431_962)
            XCTFail("a depot the product info does not list has no manifest")
        } catch is SteamCMConnection.Failure {}
        await connection.disconnect()
    }

    // MARK: - Fixtures

    private struct ScriptedDownload {
        let client: SteamContentClient
        let connection: SteamCMConnection
        let socket: ScriptedCMSocket
        let fetcher: FakeSteamContentFetcher
        /// The waits between rounds of servers, each over at once unless the test brings its own sleep.
        let pauses: PauseLog
        let folder: URL
        let big: Data
        let small: Data

        func cleanUp() { try? FileManager.default.removeItem(at: folder) }

        /// The CDN token requests Steam received, in order.
        func cdnTokenRequests() throws -> [SteamProto.Message] {
            try socket.sent.filter { $0.header.string(12) == "ContentServerDirectory.GetCDNAuthToken#1" }
                .map { try SteamProto.Message($0.body) }
        }
    }

    /// A content server as Steam's directory lists one.
    private func server(_ host: String) -> String {
        #"{"type":"CDN","host":"\#(host)","https_support":"mandatory"}"#
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A logged-on client for a scripted Steam that offers one Workshop item (of `itemApp`)
    /// with a three-chunk file and a small one, served by `servers`. Steam issues the CDN
    /// tokens of `cdnTokens`, or none, and `manifestCode` as the manifest's request code.
    private func scriptedDownload(
        itemApp: UInt32? = nil, freeSpace: Int64? = nil,
        servers: [String] = [#"{"type":"CDN","host":"cdn.test","https_support":"mandatory"}"#, #"{"type":"CS","host":"skip.test"}"#],
        failingHost: String? = nil, parallelChunks: Int = 2, cdnTokens: CDNTokenOffice? = nil,
        manifestCode: UInt64 = 777, sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) async throws -> ScriptedDownload {
        let big = Data((0..<3000).map { UInt8($0 % 251) })
        let small = Data("{\"title\":\"Lucy\"}".utf8)
        let bigChunks = [big.prefix(1000), big.dropFirst(1000).prefix(1000), big.dropFirst(2000)].map { Data($0) }
        let fetcher = FakeSteamContentFetcher(failingHost: failingHost)
        let manifest = try SteamTestDepot.manifest(
            names: ["scene.pkg", "materials", #"materials\project.json"#], encrypted: true,
            chunks: [bigChunks.enumerated().map { ($0.element, UInt64($0.offset * 1000)) }, [], [(small, 0)]],
            sizes: [3000, 0, UInt64(small.count)], flags: [0, 64, 0])
        fetcher.serve("depot/\(appID)/manifest/\(manifestID)/5/777", PrefixDecompressor.pack(manifest))
        for piece in bigChunks + [small] {
            let id = SteamDepotCrypto.sha1(piece).map { String(format: "%02x", $0) }.joined()
            fetcher.serve("depot/\(appID)/chunk/\(id)", try SteamDepotCrypto.encrypt(PrefixDecompressor.pack(piece), key: key, iv: iv))
        }
        let api = FakeSteamWebAPI()
        api.serve("ISteamDirectory/GetCMListForConnect/v1/",
                  json: #"{"response":{"serverlist":[{"endpoint":"cm.test:443","type":"websockets"}]}}"#)
        api.serve("IContentServerDirectoryService/GetServersForSteamPipe/v1/",
                  json: #"{"response":{"servers":["# + servers.joined(separator: ",") + "]}}")
        let token = SteamTestToken.token()
        let detailsApp = itemApp ?? appID
        let steam = ScriptedCMSocket { [key, appID, itemID, manifestID] packet in
            let job = packet.header.fixed64(10) ?? SteamCMConnection.noJob
            var body = SteamProto.Writer()
            switch (packet.emsg, packet.header.string(12)) {
            case (SteamCMConnection.EMsg.clientLogon, _):
                return [ScriptedCMSocket.logOnReply(steamID: token.steamID)]
            case (_, "PublishedFile.GetDetails#1"):
                var details = SteamProto.Writer()
                details.varint(1, 1)
                details.varint(2, itemID)
                details.varint(5, UInt64(detailsApp))
                details.varint(8, 3000)
                details.fixed64(14, manifestID)
                details.string(16, "Lucy")
                body.message(1, details)
            case (_, "ContentServerDirectory.GetManifestRequestCode#1"):
                body.varint(1, manifestCode)
            case (_, "ContentServerDirectory.GetCDNAuthToken#1"):
                if let token = cdnTokens?.issue() {
                    body.string(1, token.text)
                    body.varint(2, UInt64(token.expires.timeIntervalSince1970))
                }
            case (SteamCMConnection.EMsg.clientGetDepotDecryptionKey, _):
                body.varint(1, 1)
                body.varint(2, UInt64(appID))
                body.bytes(3, key)
                return [ScriptedCMSocket.frame(5439, jobTarget: job, body: body)]
            default:
                return []
            }
            return [ScriptedCMSocket.frame(SteamCMConnection.EMsg.serviceMethodResponse, jobTarget: job, eresult: 1, body: body)]
        }
        let connection = SteamCMConnection(api: api, opener: steam, timeout: .seconds(5))
        try await connection.logOn(with: token, machineName: "Test Mac")
        let pauses = PauseLog()
        let client = SteamContentClient(connection: connection, api: api, fetcher: fetcher,
                                        decompressor: PrefixDecompressor(), parallelChunks: parallelChunks,
                                        freeSpace: { _ in freeSpace ?? .max }, sleep: sleep ?? { pauses.add($0) })
        let folder = FileManager.default.temporaryDirectory.appending(path: "SteamContent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return ScriptedDownload(client: client, connection: connection, socket: steam, fetcher: fetcher, pauses: pauses,
                                folder: folder, big: big, small: small)
    }
}

/// Steam's side of the CDN tokens: issues them in order, the last one from then on.
private final class CDNTokenOffice: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [(text: String, expires: Date)]

    init(_ tokens: [(String, Date)]) {
        self.tokens = tokens.map { (text: $0.0, expires: $0.1) }
    }

    func issue() -> (text: String, expires: Date)? {
        lock.withLock { tokens.count > 1 ? tokens.removeFirst() : tokens.first }
    }
}

private final class PauseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []

    func add(_ duration: Duration) { lock.withLock { durations.append(duration) } }

    var all: [Duration] { lock.withLock { durations } }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(done: UInt64, total: UInt64)] = []

    func add(_ done: UInt64, _ total: UInt64) { lock.withLock { entries.append((done, total)) } }

    var last: (done: UInt64, total: UInt64)? { lock.withLock { entries.last } }
}
