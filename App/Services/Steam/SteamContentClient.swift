import Foundation

/// Unpacks a decrypted chunk or manifest. The app uses the Rust bridge, which has the zstd
/// and LZMA decoders macOS lacks; tests substitute their own.
protocol SteamContentDecompressing: Sendable {
    func decompress(_ data: Data) throws -> Data
}

struct BridgeSteamContentDecompressor: SteamContentDecompressing {
    func decompress(_ data: Data) throws -> Data {
        try decompressSteamContent(data: data)
    }
}

/// GETs against Steam's CDN. Injected so tests never reach the network.
protocol SteamContentFetching: Sendable {
    func fetch(_ url: URL) async throws -> Data
}

/// Steam's CDN as the app reaches it: HTTPS through `URLSession`, and a server that offers
/// none through `SteamPlainHTTP`.
struct URLSessionSteamContentFetcher: SteamContentFetching {
    static let redirectLimit = 5

    private let session: URLSession
    private let plain: SteamPlainHTTP

    init(session: URLSession = .shared, plain: SteamPlainHTTP = SteamPlainHTTP()) {
        self.session = session
        self.plain = plain
    }

    func fetch(_ url: URL) async throws -> Data {
        var url = url
        // `URLSession` follows an HTTPS server's redirects itself; a plain server's are followed here.
        for _ in 0...Self.redirectLimit {
            guard url.scheme?.lowercased() == "http" else {
                let (data, response) = try await session.data(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else { throw SteamContentClient.Failure.http(status: status, url: url) }
                return data
            }
            let response = try await plain.get(url)
            if response.status == 200 { return response.body }
            // A redirect may change the host and the port and nothing else. Steam's partner CDNs
            // redirect to an edge node with the path and the query as they came; a redirect that
            // could change those too would let whoever answers for a plain server choose what the
            // app asks of an address they also choose.
            guard [301, 302, 303, 307, 308].contains(response.status), let location = response.headers["location"],
                  let next = URL(string: location, relativeTo: url)?.absoluteURL, next.scheme?.lowercased() == "http",
                  next.path(percentEncoded: true) == url.path(percentEncoded: true),
                  next.query(percentEncoded: true) == url.query(percentEncoded: true) else {
                throw SteamContentClient.Failure.http(status: response.status, url: url)
            }
            url = next
        }
        throw URLError(.httpTooManyRedirects)
    }
}

/// A Workshop item as the download needs it.
struct SteamPublishedFile: Sendable, Equatable {
    let id: UInt64
    /// Steam's EResult for this item: 1 when it is available.
    let result: Int32
    let title: String
    let appID: UInt32
    /// The depot manifest that holds the item's files; 0 for items served as one plain file.
    let manifestID: UInt64
    let fileURL: String?
    let size: UInt64
    let timeUpdated: Date?
}

/// Downloads depot content (Workshop items, the scene-resources depot) for a session that is
/// logged on to Steam: details and keys come from the connection manager, bytes from the CDN.
actor SteamContentClient {
    enum Failure: LocalizedError, Equatable {
        case itemUnavailable(UInt64, eresult: Int32)
        case notDepotContent(UInt64)
        case noContentServers
        case http(status: Int, url: URL)
        case unsafePath(String)
        case chunkMismatch(String)
        case wrongApp(UInt64, app: UInt32)
        case insufficientSpace(needed: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .wrongApp(let id, let app): "Workshop item \(id) belongs to app \(app), not the one asked for"
            case .insufficientSpace(let needed, let available): "Not enough free space (\(needed) bytes needed, \(available) available)"
            case .itemUnavailable(let id, let eresult): "Workshop item \(id) is not available (EResult \(eresult))"
            case .notDepotContent(let id): "Workshop item \(id) has no Steam depot content"
            case .noContentServers: "Steam listed no content server"
            case .http(_, let url): SteamContentClient.requestFailure(at: url, error: self)
            case .unsafePath(let path): "Steam listed a file outside the download folder: \(path)"
            case .chunkMismatch(let id): "A downloaded piece did not match Steam's checksum (\(id))"
            }
        }
    }

    /// What a refused request names in `SteamCMConnection.Failure.requestFailed`.
    static let itemDetailsMethod = "PublishedFile.GetDetails#1"
    static let depotKeyRequest = "the depot key"

    struct ContentServer: Sendable, Equatable {
        let base: URL
    }

    /// A manifest or a chunk is asked of up to `serversPerRound` content servers, `rounds` times
    /// over with `roundPause` in between, before the download fails.
    static let serversPerRound = 3
    static let rounds = 2
    static let roundPause: Duration = .seconds(2)

    /// What Steam answered when asked for the CDN token of a depot on a host.
    private struct CDNToken {
        /// The query a request carries; nil where Steam issues none.
        let query: String?
        let expires: Date
    }

    private let connection: SteamCMConnection
    private let api: any SteamWebAPI
    private let fetcher: any SteamContentFetching
    private let decompressor: any SteamContentDecompressing
    private let parallelChunks: Int
    private let freeSpace: @Sendable (URL) -> Int64?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var depotKeys: [UInt32: Data] = [:]
    private var servers: [ContentServer] = []
    private var cdnTokens: [String: CDNToken] = [:]

    init(connection: SteamCMConnection,
         api: any SteamWebAPI = URLSessionSteamWebAPI(),
         fetcher: any SteamContentFetching = URLSessionSteamContentFetcher(),
         decompressor: any SteamContentDecompressing = BridgeSteamContentDecompressor(),
         parallelChunks: Int = 6,
         freeSpace: @escaping @Sendable (URL) -> Int64? = WorkshopDownloader.systemFreeSpace,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.connection = connection
        self.freeSpace = freeSpace
        self.sleep = sleep
        self.api = api
        self.fetcher = fetcher
        self.decompressor = decompressor
        self.parallelChunks = max(parallelChunks, 1)
    }

    func publishedFile(_ id: UInt64) async throws -> SteamPublishedFile {
        var request = SteamProto.Writer()
        request.fixed64(1, id)
        let response = try await connection.serviceMethod(Self.itemDetailsMethod, request.data)
        guard let details = try response.messages(1).first(where: { $0.varint(2) == id }) else {
            throw Failure.itemUnavailable(id, eresult: 9)
        }
        let updated = details.varint(20).flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        return SteamPublishedFile(
            id: id, result: details.int32(1) ?? 2, title: details.string(16) ?? "",
            appID: UInt32(truncatingIfNeeded: details.varint(5) ?? 0), manifestID: details.fixed64(14) ?? 0,
            fileURL: details.string(10).flatMap { $0.isEmpty ? nil : $0 }, size: details.varint(8) ?? 0,
            timeUpdated: updated)
    }

    /// Downloads a Workshop item of `app` into `directory`, which must exist and be empty. An
    /// item of any other app is refused: ids can come from author-written files (a preset's base).
    func downloadWorkshopItem(_ id: UInt64, of app: UInt32, into directory: URL,
                              progress: @escaping @Sendable (_ done: UInt64, _ total: UInt64) -> Void) async throws -> SteamPublishedFile {
        let item = try await publishedFile(id)
        guard item.result == 1 else { throw Failure.itemUnavailable(id, eresult: item.result) }
        guard item.appID == app else { throw Failure.wrongApp(id, app: item.appID) }
        guard item.manifestID != 0 else { throw Failure.notDepotContent(id) }
        // Workshop content lives in a depot named after the app that consumes it.
        let manifest = try await manifest(app: item.appID, depot: item.appID, manifestID: item.manifestID)
        try await download(manifest, app: item.appID, depot: item.appID, into: directory, progress: progress)
        return item
    }

    /// Downloads the current public version of a depot (such as Wallpaper Engine's shared
    /// scene resources) into `directory`.
    func downloadDepot(app: UInt32, depot: UInt32, branch: String = "public", into directory: URL,
                       progress: @escaping @Sendable (_ done: UInt64, _ total: UInt64) -> Void) async throws -> UInt64 {
        let manifestID = try await currentManifestID(app: app, depot: depot, branch: branch)
        let manifest = try await manifest(app: app, depot: depot, manifestID: manifestID, branch: branch)
        try await download(manifest, app: app, depot: depot, into: directory, progress: progress)
        return manifestID
    }

    /// The manifest a branch of a depot currently points at, from the app's product info (PICS).
    func currentManifestID(app: UInt32, depot: UInt32, branch: String = "public") async throws -> UInt64 {
        var appRequest = SteamProto.Writer()
        appRequest.varint(1, UInt64(app))
        var request = SteamProto.Writer()
        request.message(2, appRequest)
        request.bool(3, false)
        let response = try await connection.request(SteamCMConnection.EMsg.clientPICSProductInfoRequest, request.data,
                                                    what: "the app's product info")
        guard let info = try response.messages(1).first(where: { $0.varint(1) == UInt64(app) }),
              let buffer = info.bytes(5), let text = String(data: buffer, encoding: .utf8) else {
            throw SteamCMConnection.Failure.requestFailed("the app's product info", eresult: 9)
        }
        let gid = try SteamKeyValues.parse(text)["appinfo"]?["depots"]?[String(depot)]?["manifests"]?[branch]
        // Older product info lists the id directly; newer wraps it as { "gid" … }.
        guard let id = (gid?["gid"]?.string ?? gid?.string).flatMap(UInt64.init) else {
            throw SteamCMConnection.Failure.requestFailed("depot \(depot)'s \(branch) manifest", eresult: 9)
        }
        return id
    }

    func depotKey(app: UInt32, depot: UInt32) async throws -> Data {
        if let key = depotKeys[depot] { return key }
        var request = SteamProto.Writer()
        request.varint(1, UInt64(depot))
        request.varint(2, UInt64(app))
        let response = try await connection.request(SteamCMConnection.EMsg.clientGetDepotDecryptionKey, request.data,
                                                    what: Self.depotKeyRequest)
        let eresult = response.int32(1) ?? 2
        guard eresult == 1, let key = response.bytes(3) else {
            throw SteamCMConnection.Failure.requestFailed(Self.depotKeyRequest, eresult: eresult)
        }
        depotKeys[depot] = key
        return key
    }

    /// The most a manifest may unpack to. A manifest spends about 150 bytes on a file and 45 on
    /// a chunk, so one of roughly 50,000 files or of 180 GB of content stays under this, far
    /// beyond any Workshop item. It is no higher because parsing takes many times a manifest's
    /// size, keeping a value for every field and a `File` for every entry: the costliest
    /// manifests found, 8 MiB of empty entries (two bytes each, 4 million files) and 8 MiB of
    /// entries with one empty chunk each, measured 673 and 675 MiB. That is the order of the
    /// decoder's own cap of 512 MiB, which a hostile server can make the decoder fill anyway.
    static let manifestLimit = 8 << 20

    func manifest(app: UInt32, depot: UInt32, manifestID: UInt64, branch: String = "public") async throws -> SteamDepotManifest {
        // The key comes first although only encrypted names and the chunks need it: Steam gives
        // it only to an account that owns the app, so a refusal says so before anything else.
        let key = try await depotKey(app: app, depot: depot)
        var request = SteamProto.Writer()
        request.varint(1, UInt64(app))
        request.varint(2, UInt64(depot))
        request.varint(3, manifestID)
        request.string(4, branch)
        let code = try await connection.serviceMethod("ContentServerDirectory.GetManifestRequestCode#1", request.data)
        // Steam answers a manifest it does not grant with a zero code, which no server takes.
        guard let requestCode = code.varint(1), requestCode != 0 else {
            throw SteamCMConnection.Failure.requestFailed("the manifest request code", eresult: 2)
        }
        return try await fetchFromAnyServer("depot/\(depot)/manifest/\(manifestID)/5/\(requestCode)", app: app,
                                            depot: depot) { [decompressor] packed in
            let unpacked = try decompressor.decompress(packed)
            guard unpacked.count <= Self.manifestLimit else {
                throw SteamProto.DecodingError(reason: "manifest of \(unpacked.count) bytes")
            }
            var manifest = try SteamDepotManifest(unpacked)
            if manifest.filenamesEncrypted {
                try manifest.decryptFilenames(key: key)
            }
            return manifest
        }
    }

    /// Writes every file of `manifest` under `directory`, fetching up to `parallelChunks`
    /// chunks at a time. Nothing is written outside `directory`.
    func download(_ manifest: SteamDepotManifest, app: UInt32, depot: UInt32, into directory: URL,
                  progress: @escaping @Sendable (_ done: UInt64, _ total: UInt64) -> Void) async throws {
        let key = try await depotKey(app: app, depot: depot)
        let root = directory.standardizedFileURL
        // The same allowance a SteamCMD download gets, from the manifest's exact size.
        let measure = freeSpace
        if let needed = WorkshopDownloader.requiredFreeBytes(
               expected: Int64(clamping: manifest.totalSize), alreadyStaged: 0, installingAssets: false),
           let available = await Task.detached(priority: .utility, operation: { measure(root) }).value,
           available < needed {
            throw Failure.insufficientSpace(needed: needed, available: available)
        }
        let fileManager = FileManager.default
        var pieces: [(file: URL, chunk: SteamDepotManifest.Chunk)] = []
        for file in manifest.files {
            let destination = try Self.destination(of: file.path, in: root)
            if file.isDirectory {
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
                continue
            }
            if file.linkTarget != nil {
                AppLog.info("Steam depot \(depot): skipped link \(file.path)")
                continue
            }
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fileManager.createFile(atPath: destination.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
            }
            let handle = try FileHandle(forWritingTo: destination)
            try handle.truncate(atOffset: file.size)
            try handle.close()
            pieces += file.chunks.map { (destination, $0) }
        }

        let total = manifest.totalSize
        var done: UInt64 = 0
        progress(0, total)
        try await withThrowingTaskGroup(of: (URL, SteamDepotManifest.Chunk, Data).self) { group in
            var next = pieces.makeIterator()
            func addNext() async {
                guard let piece = next.next() else { return }
                group.addTask { [self] in
                    (piece.file, piece.chunk, try await chunk(piece.chunk, app: app, depot: depot, key: key))
                }
            }
            for _ in 0..<parallelChunks { await addNext() }
            while let (file, chunk, data) = try await group.next() {
                let handle = try FileHandle(forWritingTo: file)
                try handle.seek(toOffset: chunk.offset)
                try handle.write(contentsOf: data)
                try handle.close()
                done += UInt64(data.count)
                progress(done, total)
                await addNext()
            }
        }
    }

    /// Fetches one chunk and returns its verified, unpacked bytes.
    nonisolated func chunk(_ chunk: SteamDepotManifest.Chunk, app: UInt32, depot: UInt32, key: Data) async throws -> Data {
        try await fetchFromAnyServer("depot/\(depot)/chunk/\(chunk.hexID)", app: app, depot: depot) { [decompressor] packed in
            try Self.unpack(packed, chunk: chunk, key: key, decompressor: decompressor)
        }
    }

    /// Decrypts, unpacks and verifies one chunk.
    static func unpack(_ packed: Data, chunk: SteamDepotManifest.Chunk, key: Data,
                       decompressor: any SteamContentDecompressing) throws -> Data {
        let data = try decompressor.decompress(try SteamDepotCrypto.decrypt(packed, key: key))
        guard data.count == Int(chunk.originalSize), SteamDepotCrypto.sha1(data) == chunk.id else {
            throw Failure.chunkMismatch(chunk.hexID)
        }
        return data
    }

    /// Resolves a depot path under `root`, refusing anything that would land outside it.
    static func destination(of path: String, in root: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !path.hasPrefix("/"), !components.isEmpty,
              components.allSatisfy({ $0 != ".." && $0 != "." }) else { throw Failure.unsafePath(path) }
        let destination = components.reduce(root) { $0.appending(path: String($1)) }.standardizedFileURL
        guard destination.path.hasPrefix(root.path + "/") else { throw Failure.unsafePath(path) }
        return destination
    }

    // MARK: - Content servers

    static func requestFailure(at url: URL, error: any Error) -> String {
        let kind = url.pathComponents.contains("manifest") ? "manifest" : "chunk"
        let reason: String
        if case Failure.http(let status, _) = error {
            reason = "HTTP \(status)"
        } else {
            let failure = error as NSError
            reason = "\(failure.domain) \(failure.code)"
        }
        return "Steam content server \(url.host() ?? "?") failed to deliver the \(kind) (\(reason))"
    }

    /// Asks one content server after another for `path` until one delivers what `accept` takes:
    /// up to `serversPerRound` of them, and as many again after a pause, so that neither a bad
    /// server nor a moment of trouble fails the download. A server that fails, or whose answer
    /// does not check out, goes to the back of the list for every request that follows.
    /// Nonisolated, so chunks are decrypted and unpacked in parallel rather than one at a time
    /// on the actor.
    private nonisolated func fetchFromAnyServer<Content: Sendable>(
        _ path: String, app: UInt32, depot: UInt32, accept: @Sendable (Data) throws -> Content
    ) async throws -> Content {
        var lastError: any Error = Failure.noContentServers
        for round in 0..<Self.rounds {
            if round > 0 { try await sleep(Self.roundPause) }
            var asked: [ContentServer] = []
            while asked.count < Self.serversPerRound, let server = try await contentServer(notIn: asked) {
                asked.append(server)
                let url = server.base.appending(path: path)
                do {
                    return try accept(try await fetch(url, app: app, depot: depot))
                } catch {
                    // A paused or cancelled download asks no further server.
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    lastError = error
                    await moveToBack(server)
                    AppLog.debug(Self.requestFailure(at: url, error: error))
                }
            }
        }
        throw lastError
    }

    /// The first listed server that is not among `asked`.
    private func contentServer(notIn asked: [ContentServer]) async throws -> ContentServer? {
        try await contentServers().first { !asked.contains($0) }
    }

    private func moveToBack(_ server: ContentServer) {
        guard let index = servers.firstIndex(of: server) else { return }
        servers.append(servers.remove(at: index))
    }

    /// Fetches `url` from its content server, with the CDN token Steam issued for the depot
    /// there. A server that answers 403 to a request without one is asked again with a token:
    /// Steam's partner CDNs in mainland China refuse requests that carry none.
    private func fetch(_ url: URL, app: UInt32, depot: UInt32) async throws -> Data {
        func get(_ token: String?) async throws -> Data {
            do {
                return try await fetcher.fetch(Self.address(url, token: token))
            } catch Failure.http(let status, _) {
                // Failures are logged and shown, so theirs is the address without its token.
                throw Failure.http(status: status, url: url)
            }
        }
        let host = url.host() ?? ""
        let held = cdnTokens["\(depot) \(host)"].flatMap { $0.expires > Date() ? $0 : nil }
        do {
            return try await get(held?.query)
        } catch Failure.http(status: 403, url: _) where held == nil {
            guard let token = try await cdnToken(app: app, depot: depot, host: host) else {
                throw Failure.http(status: 403, url: url)
            }
            return try await get(token)
        }
    }

    /// Asks Steam for the CDN token of a depot on a host and keeps the answer until it expires;
    /// nil where Steam issues none, which is everywhere but those CDNs.
    private func cdnToken(app: UInt32, depot: UInt32, host: String) async throws -> String? {
        var request = SteamProto.Writer()
        request.varint(1, UInt64(depot))
        request.string(2, host)
        request.varint(3, UInt64(app))
        let response = try await connection.serviceMethod("ContentServerDirectory.GetCDNAuthToken#1", request.data)
        // Steam's own clients append the token to the address as it is, with or without its "?".
        let text = response.string(1) ?? ""
        let query = text.hasPrefix("?") ? String(text.dropFirst()) : text
        let expires = response.varint(2).flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        cdnTokens["\(depot) \(host)"] = CDNToken(query: query.isEmpty ? nil : query, expires: expires ?? .distantFuture)
        return query.isEmpty ? nil : query
    }

    /// `url` with a CDN token as its query.
    static func address(_ url: URL, token: String?) -> URL {
        guard let token, let tokened = URL(string: url.absoluteString + "?" + token) else { return url }
        return tokened
    }

    private func contentServers() async throws -> [ContentServer] {
        if !servers.isEmpty { return servers }
        let cell = await connection.cellID
        let data = try await api.json("IContentServerDirectoryService/GetServersForSteamPipe/v1/",
                                      query: [URLQueryItem(name: "cell_id", value: String(cell))])
        servers = try Self.contentServers(fromJSON: data)
        guard !servers.isEmpty else { throw Failure.noContentServers }
        return servers
    }

    static func contentServers(fromJSON data: Data) throws -> [ContentServer] {
        struct Directory: Decodable {
            struct Response: Decodable { let servers: [Server] }
            struct Server: Decodable {
                let type: String
                let host: String
                let https_support: String?
            }
            let response: Response
        }
        return try JSONDecoder().decode(Directory.self, from: data).response.servers.compactMap { server in
            guard server.type == "CDN" || server.type == "SteamCache" else { return nil }
            // HTTPS wherever a server offers it. Steam's partner CDNs in mainland China offer
            // none, and the directory lists nothing else to an address there.
            let scheme = server.https_support == "unavailable" ? "http" : "https"
            return URL(string: "\(scheme)://\(server.host)/").map(ContentServer.init)
        }
    }
}
