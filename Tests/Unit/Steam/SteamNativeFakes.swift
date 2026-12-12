import Foundation
@testable import WallpaperMachine

/// Stands in for api.steampowered.com: answers protobuf calls by method name, in order,
/// and JSON GETs by path.
final class FakeSteamWebAPI: SteamWebAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String: [Result<Data, any Error>]] = [:]
    private var json: [String: Data] = [:]
    private var recorded: [(method: String, request: Data)] = []
    private var held: Set<String> = []
    private var jsonRequests: [(path: String, query: [URLQueryItem])] = []

    /// The JSON GETs made, with their queries, in order.
    var jsonCalls: [(path: String, query: [URLQueryItem])] { lock.withLock { jsonRequests } }
    private var parked: [String: CheckedContinuation<Void, Never>] = [:]

    /// Calls of `method` wait, once they arrive, until `release(_:)`.
    func hold(_ method: String) { lock.withLock { _ = held.insert(method) } }

    /// Whether a call of `method` arrived and is waiting.
    func isWaiting(_ method: String) -> Bool { lock.withLock { parked[method] != nil } }

    func release(_ method: String) {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            held.remove(method)
            return parked.removeValue(forKey: method)
        }
        waiting?.resume()
    }

    func reply(_ method: String, _ message: SteamProto.Writer) {
        lock.withLock { replies[method, default: []].append(.success(message.data)) }
    }

    func fail(_ method: String, eresult: Int32) {
        lock.withLock {
            replies[method, default: []].append(.failure(SteamWebAPIError(method: method, status: 200, eresult: eresult)))
        }
    }

    func serve(_ path: String, json text: String) {
        lock.withLock { json[path] = Data(text.utf8) }
    }

    var calls: [(method: String, request: SteamProto.Message)] {
        lock.withLock { recorded.map { ($0.method, try! SteamProto.Message($0.request)) } }
    }

    func call(_ service: String, _ method: String, request: Data) async throws -> SteamProto.Message {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waits = lock.withLock { () -> Bool in
                guard held.contains(method) else { return false }
                parked[method] = continuation
                return true
            }
            if !waits { continuation.resume() }
        }
        let next: Result<Data, any Error>? = lock.withLock {
            recorded.append((method, request))
            return replies[method]?.isEmpty == false ? replies[method]!.removeFirst() : nil
        }
        guard let next else { throw SteamWebAPIError(method: method, status: 404, eresult: nil) }
        return try SteamProto.Message(try next.get())
    }

    func json(_ path: String, query: [URLQueryItem]) async throws -> Data {
        guard let data = lock.withLock({ () -> Data? in
            jsonRequests.append((path, query))
            return json[path]
        }) else {
            throw SteamWebAPIError(method: path, status: 404, eresult: nil)
        }
        return data
    }
}

/// A connection manager in a box: every frame the client sends is decoded and handed to
/// `respond`, whose replies are delivered back as frames.
final class ScriptedCMSocket: SteamCMSocket, SteamCMSocketOpening, @unchecked Sendable {
    typealias Responder = @Sendable (SteamCMConnection.Packet) -> [Data]

    private let lock = NSLock()
    private let respond: Responder
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var sentPackets: [SteamCMConnection.Packet] = []
    private var iterator: AsyncStream<Data>.Iterator
    private var closed = false

    init(respond: @escaping Responder) {
        self.respond = respond
        (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        iterator = stream.makeAsyncIterator()
    }

    var sent: [SteamCMConnection.Packet] { lock.withLock { sentPackets } }

    var isClosed: Bool { lock.withLock { closed } }

    func open(endpoint: String) async throws -> any SteamCMSocket { self }

    func send(_ data: Data) async throws {
        for packet in try SteamCMConnection.packets(in: data) {
            lock.withLock { sentPackets.append(packet) }
            for reply in respond(packet) { continuation.yield(reply) }
        }
    }

    func receive() async throws -> Data {
        var iterator = lock.withLock { self.iterator }
        guard let data = await iterator.next() else { throw CancellationError() }
        lock.withLock { self.iterator = iterator }
        return data
    }

    func close() {
        lock.withLock { closed = true }
        continuation.finish()
    }

    /// A reply frame as Steam would send it.
    static func frame(_ emsg: UInt32, steamID: UInt64 = 0, sessionID: Int32 = 0, jobTarget: UInt64? = nil,
                      eresult: Int32? = nil, body: SteamProto.Writer) -> Data {
        var header = SteamProto.Writer()
        header.fixed64(1, steamID)
        header.varint(2, UInt64(UInt32(bitPattern: sessionID)))
        if let jobTarget { header.fixed64(11, jobTarget) }
        if let eresult { header.varint(13, UInt64(UInt32(bitPattern: eresult))) }
        var data = Data()
        withUnsafeBytes(of: (emsg | SteamCMConnection.protobufFlag).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(header.data.count).littleEndian) { data.append(contentsOf: $0) }
        return data + header.data + body.data
    }

    /// A logon reply accepting the session, or refusing it with `eresult`.
    static func logOnReply(eresult: Int32 = 1, steamID: UInt64, cellID: UInt64 = 0) -> Data {
        var body = SteamProto.Writer()
        body.varint(1, UInt64(UInt32(bitPattern: eresult)))
        body.varint(3, 9)
        body.varint(7, cellID)
        return frame(SteamCMConnection.EMsg.clientLogOnResponse, steamID: steamID, sessionID: 42, body: body)
    }
}

final class FakeSteamContentFetcher: SteamContentFetching, @unchecked Sendable {
    /// What a content server does in place of serving what it holds.
    enum Fault {
        /// Refuses (403) every request whose query is not the CDN token named for its path.
        case demandsToken(@Sendable (_ path: String) -> String)
        /// Fails its next `times` requests with `status`, as a server in passing trouble does.
        case fails(status: Int = 503, times: Int)
        /// Answers every request for a manifest or for a chunk, whichever is named, with these
        /// bytes in place of the content.
        case sends(Data, inPlaceOf: String)
        /// Never answers; a request ends when its task is cancelled, as `URLSession` ends one.
        case stalls

        /// A web page in place of the content, as a network that tampers with plain HTTP sends.
        static func sendsAPage(for kind: String) -> Fault {
            .sends(Data("<html>Blocked</html>".utf8), inPlaceOf: kind)
        }

        /// The status the server refuses `url` with, or nil when it answers.
        func refusal(of url: URL) -> Int? {
            switch self {
            case .demandsToken(let token):
                return url.query(percentEncoded: true) == token(String(url.path.dropFirst())) ? nil : 403
            case .fails(let status, _):
                return status
            case .sends, .stalls:
                return nil
            }
        }
    }

    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var requested: [URL] = []
    private var behaviors: [String: Fault]

    /// Every request to `failingHost` fails the way an unhealthy content server would.
    init(failingHost: String? = nil) {
        behaviors = failingHost.map { [$0: .fails(times: .max)] } ?? [:]
    }

    func serve(_ path: String, _ data: Data) { lock.withLock { files[path] = data } }

    /// The fault of each host that has one, by host name.
    var faults: [String: Fault] {
        get { lock.withLock { behaviors } }
        set { lock.withLock { behaviors = newValue } }
    }

    /// Every address asked for, in order.
    var urls: [URL] { lock.withLock { requested } }

    var requests: [String] { urls.map { String($0.path.dropFirst()) } }

    var hosts: [String] { urls.map { $0.host() ?? "" } }

    func fetch(_ url: URL) async throws -> Data {
        let (fault, data) = record(url)
        if case .stalls? = fault {
            try? await Task.sleep(for: .seconds(3600))
            throw URLError(.cancelled)
        }
        if let status = fault?.refusal(of: url) { throw SteamContentClient.Failure.http(status: status, url: url) }
        guard let data else { throw SteamContentClient.Failure.http(status: 404, url: url) }
        return data
    }

    /// Notes the request and returns the fault its host answers with, if any, and the bytes
    /// the host has for it.
    private func record(_ url: URL) -> (Fault?, Data?) {
        lock.withLock {
            requested.append(url)
            let host = url.host() ?? ""
            let fault = behaviors[host]
            if case .fails(let status, let times)? = fault {
                behaviors[host] = times > 1 ? .fails(status: status, times: times - 1) : nil
            }
            if case .sends(let data, let kind)? = fault, url.pathComponents.contains(kind) {
                return (fault, data)
            }
            return (fault, files[String(url.path.dropFirst())])
        }
    }
}

/// Stands in for the Rust decoder: test content is "packed" by prefixing `PACK`.
struct PrefixDecompressor: SteamContentDecompressing {
    static func pack(_ data: Data) -> Data { Data("PACK".utf8) + data }

    func decompress(_ data: Data) throws -> Data {
        guard data.starts(with: Data("PACK".utf8)) else { throw SteamProto.DecodingError(reason: "not packed") }
        return data.dropFirst(4)
    }
}

enum SteamTestToken {
    /// An unsigned JWT with the claims Steam puts in a refresh token.
    static func jwt(steamID: UInt64 = 76_561_198_000_000_001, audiences: [String] = ["client", "web", "renew", "derive"],
                    expires: Date = Date(timeIntervalSinceNow: 3600)) -> String {
        func base64URL(_ object: Any) -> String {
            try! JSONSerialization.data(withJSONObject: object).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let claims: [String: Any] = ["sub": String(steamID), "aud": audiences, "exp": expires.timeIntervalSince1970]
        return "\(base64URL(["alg": "EdDSA", "typ": "JWT"])).\(base64URL(claims)).c2ln"
    }

    static func token(steamID: UInt64 = 76_561_198_000_000_001) -> SteamRefreshToken {
        try! SteamRefreshToken(jwt(steamID: steamID), accountName: "tester")
    }
}

/// The depot the scripted Steam serves, with its key and its manifests in Steam's sectioned format.
enum SteamTestDepot {
    static let key = Data((0..<32).map { UInt8($0) })
    static let iv = Data((100..<116).map { UInt8($0) })
    static let appID: UInt32 = 431_960
    static let manifestID: UInt64 = 6_161_419_052_622_875_408

    /// A depot manifest. `chunks[i]` lists each chunk of file `i` with its offset, and
    /// `paddedTo` makes the manifest that many bytes in all.
    static func manifest(names: [String], encrypted: Bool, chunks: [[(Data, UInt64)]],
                         sizes: [UInt64]? = nil, flags: [UInt32]? = nil, paddedTo total: Int? = nil) throws -> Data {
        var payload = SteamProto.Writer()
        for (index, name) in names.enumerated() {
            var mapping = SteamProto.Writer()
            let stored = encrypted
                ? try SteamDepotCrypto.encrypt(Data(name.utf8) + Data([0]), key: key, iv: iv).base64EncodedString()
                : name
            mapping.string(1, stored)
            mapping.varint(2, sizes?[index] ?? 0)
            mapping.varint(3, UInt64(flags?[index] ?? 0))
            for (data, offset) in chunks[index] {
                var chunk = SteamProto.Writer()
                chunk.bytes(1, SteamDepotCrypto.sha1(data))
                chunk.varint(3, offset)
                chunk.varint(4, UInt64(data.count))
                chunk.varint(5, UInt64(data.count))
                mapping.message(6, chunk)
            }
            payload.message(1, mapping)
        }
        var metadata = SteamProto.Writer()
        metadata.varint(1, UInt64(appID))
        metadata.varint(2, manifestID)
        metadata.bool(4, encrypted)
        var sections = [(SteamDepotManifest.payloadMagic, payload.data), (SteamDepotManifest.metadataMagic, metadata.data)]
        if let total {
            // Steam signs a manifest in a section of its own, which the app does not read.
            let size = sections.reduce(4) { $0 + 8 + $1.1.count }
            sections.append((SteamDepotManifest.signatureMagic, Data(count: total - size - 8)))
        }
        var data = Data()
        for (magic, section) in sections {
            withUnsafeBytes(of: magic.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(section.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(section)
        }
        withUnsafeBytes(of: SteamDepotManifest.endMagic.littleEndian) { data.append(contentsOf: $0) }
        return data
    }
}
