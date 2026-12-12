import Foundation
import Network

/// One GET over plain HTTP, for the content servers Steam lists without HTTPS support: its
/// partner CDNs in mainland China, which Steam's own client and SteamCMD read the same way.
/// App Transport Security keeps `URLSession` from such addresses, and the app keeps that
/// protection everywhere else, so the request travels over a TCP connection of its own.
/// Nothing is trusted for having arrived this way: a chunk counts only once it decrypts with
/// the depot key and matches its SHA-1.
struct SteamPlainHTTP: Sendable {
    struct Response: Equatable, Sendable {
        let status: Int
        /// Header fields by lower-cased name.
        let headers: [String: String]
        let body: Data
    }

    /// Far more than a manifest or a chunk (1 MiB at most) takes, so a server cannot fill memory.
    static let responseLimit = 256 << 20

    /// The most interim responses skipped ahead of an answer. What has arrived is parsed anew at
    /// every arrival, so a server must not get to send them without end.
    static let interimLimit = 8

    private let idleTimeout: Duration
    private let watchdog: Watchdog.Start

    /// `idleTimeout` is how long the server may stay silent: the minute `URLSession` allows.
    /// `watchdog` starts the wait for that long: a dispatch timer, or what a test hands in.
    init(idleTimeout: Duration = .seconds(60), watchdog: @escaping Watchdog.Start = Watchdog.timer) {
        self.idleTimeout = idleTimeout
        self.watchdog = watchdog
    }

    /// The server's answer to a GET of `url`, whatever its status; redirects are the caller's.
    func get(_ url: URL) async throws -> Response {
        guard let host = url.host(percentEncoded: false), !host.isEmpty,
              let port = NWEndpoint.Port(rawValue: UInt16(clamping: url.port ?? 80)) else { throw URLError(.badURL) }
        let exchange = Exchange(connection: NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp),
                                request: Self.request(for: url), idleTimeout: idleTimeout, watchdog: watchdog)
        // A paused or cancelled download must not wait for the server or for the timeout.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { exchange.start($0) }
        } onCancel: {
            exchange.cancel()
        }
    }

    /// The request for `url`. It asks the server to close the connection after its answer, so
    /// the end of the connection ends a body that states no length.
    static func request(for url: URL) -> Data {
        var target = url.path(percentEncoded: true)
        if target.isEmpty { target = "/" }
        if let query = url.query(percentEncoded: true), !query.isEmpty { target += "?" + query }
        var host = url.host(percentEncoded: true) ?? ""
        if let port = url.port, port != 80 { host += ":\(port)" }
        return Data("GET \(target) HTTP/1.1\r\nHost: \(host)\r\nAccept: */*\r\nUser-Agent: WallpaperMachine\r\nConnection: close\r\n\r\n".utf8)
    }

    /// The response `buffer` holds, or nil while more of it is to come. `atEnd` says the
    /// server closed the connection, which is also how a body without a stated length ends.
    /// Interim responses ahead of it are skipped, `interimLeft` of them at most.
    static func response(in buffer: Data, atEnd: Bool, interimLeft: Int = interimLimit) throws -> Response? {
        let headEnd = buffer.range(of: Data("\r\n\r\n".utf8))
        // A head that never ends is no response, whether the server closed or keeps sending.
        if headEnd == nil, atEnd || buffer.count >= 64 << 10 { throw URLError(.badServerResponse) }
        guard let headEnd else { return nil }
        let (status, headers) = try head(buffer[..<headEnd.lowerBound])
        // An interim response (1xx) is a head alone, and the answer follows it (RFC 9110, section
        // 15.2). 101 is none: the server leaves HTTP with it, which nothing here asked for, so it
        // stands as the answer and fails like every status but 200.
        if (100..<200).contains(status), status != 101 {
            guard interimLeft > 0 else { throw URLError(.badServerResponse) }
            return try response(in: buffer[headEnd.upperBound...], atEnd: atEnd, interimLeft: interimLeft - 1)
        }
        let body = try body(buffer[headEnd.upperBound...], headers: headers, atEnd: atEnd)
        if body == nil, atEnd { throw URLError(.networkConnectionLost) }
        return body.map { Response(status: status, headers: headers, body: $0) }
    }

    /// The status and the header fields, by lower-cased name, of a response's head.
    private static func head(_ head: Data) throws -> (status: Int, headers: [String: String]) {
        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), statusLine[1].count == 3,
              let status = Int(statusLine[1]) else { throw URLError(.badServerResponse) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return (status, headers)
    }

    /// The body `rest` holds after a head with `headers`, or nil while more of it is to come.
    private static func body(_ rest: Data, headers: [String: String], atEnd: Bool) throws -> Data? {
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            // A chunked body ends with an empty line, so nothing shorter is worth decoding yet.
            return atEnd || rest.suffix(4).elementsEqual(Data("\r\n\r\n".utf8)) ? try unchunked(rest) : nil
        }
        guard let length = headers["content-length"].flatMap({ Int($0) }) else { return atEnd ? Data(rest) : nil }
        guard (0...responseLimit).contains(length) else { throw URLError(.dataLengthExceedsMaximum) }
        return rest.count >= length ? Data(rest.prefix(length)) : nil
    }

    /// The body of a chunked transfer, or nil while its last chunk is still to come.
    private static func unchunked(_ data: Data) throws -> Data? {
        let lineBreak = Data("\r\n".utf8)
        var body = Data()
        var index = data.startIndex
        while let sizeEnd = data[index...].range(of: lineBreak) {
            let digits = String(decoding: data[index..<sizeEnd.lowerBound], as: UTF8.self)
                .prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
            guard let size = Int(digits, radix: 16), (0...responseLimit).contains(size) else {
                throw URLError(.badServerResponse)
            }
            index = sizeEnd.upperBound
            if size == 0 {
                // Trailer fields may follow the last chunk; an empty line ends them.
                let tail = data[index...]
                return tail.starts(with: lineBreak) || tail.range(of: Data("\r\n\r\n".utf8)) != nil ? body : nil
            }
            guard data.endIndex - index >= size + lineBreak.count else { return nil }
            body.append(data[index..<index + size])
            index += size
            guard data[index..<index + lineBreak.count].elementsEqual(lineBreak) else { throw URLError(.badServerResponse) }
            index += lineBreak.count
        }
        return nil
    }

    /// The wait for a server's next sign of life, as its exchange holds it. Both closures are
    /// called on the exchange's queue.
    struct Watchdog {
        /// Begins the wait over, for the whole timeout.
        let restart: () -> Void
        /// Ends the wait: nothing expires after it.
        let cancel: () -> Void

        /// Starts a watchdog that runs `expired` on `queue` once `timeout` has passed without a
        /// restart.
        typealias Start = @Sendable (_ queue: DispatchQueue, _ timeout: Duration, _ expired: @escaping () -> Void) -> Watchdog

        /// One dispatch timer, moved at every restart. A block queued for each arrival could not
        /// be taken back: it would stay queued until its own deadline and keep what it captured
        /// until then. Moving the timer also takes back an expiry that came due while the queue
        /// was busy, so an arrival that is handled just then starts the wait over.
        static func timer(on queue: DispatchQueue, after timeout: Duration, expired: @escaping () -> Void) -> Watchdog {
            let (seconds, attoseconds) = timeout.components
            let interval = DispatchTimeInterval.milliseconds(Int(clamping: seconds * 1000 + attoseconds / 1_000_000_000_000_000))
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler(handler: expired)
            // Scheduled and activated before it is handed out: releasing an inactive source crashes.
            timer.schedule(deadline: .now() + interval)
            timer.activate()
            return Watchdog(restart: { timer.schedule(deadline: .now() + interval) }, cancel: { timer.cancel() })
        }
    }

    /// One request and its response on a connection. Every member is used on `queue` only.
    final class Exchange: @unchecked Sendable {
        private let connection: NWConnection
        private let request: Data
        private let idleTimeout: Duration
        private let startWatchdog: Watchdog.Start
        private let queue = DispatchQueue(label: "app.wallpapermachine.steam-plain-http")
        private var continuation: CheckedContinuation<Response, any Error>?
        private var received = Data()
        private var watchdog: Watchdog?
        private var isConnected = false
        private var isFinished = false

        init(connection: NWConnection, request: Data, idleTimeout: Duration,
             watchdog: @escaping Watchdog.Start = Watchdog.timer) {
            self.connection = connection
            self.request = request
            self.idleTimeout = idleTimeout
            startWatchdog = watchdog
        }

        func start(_ continuation: CheckedContinuation<Response, any Error>) {
            queue.async { [self] in
                // Cancelled before it began.
                guard !isFinished else { return continuation.resume(throwing: CancellationError()) }
                self.continuation = continuation
                connection.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        isConnected = true
                        connection.send(content: request, completion: .contentProcessed { [self] error in
                            if let error { finish(.failure(Self.failure(error, connected: true))) }
                        })
                        receive()
                    case .waiting(let error), .failed(let error):
                        // A connection that waits would try again when the network changes; the
                        // download has other servers to ask instead.
                        finish(.failure(Self.failure(error, connected: isConnected)))
                    default:
                        break
                    }
                }
                restartWatchdog()
                connection.start(queue: queue)
            }
        }

        func cancel() {
            queue.async { [self] in finish(.failure(CancellationError())) }
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [self] data, _, isComplete, error in
                guard !isFinished else { return }
                if let data, !data.isEmpty {
                    received.append(data)
                    restartWatchdog()
                }
                do {
                    guard received.count <= SteamPlainHTTP.responseLimit else { throw URLError(.dataLengthExceedsMaximum) }
                    if let response = try SteamPlainHTTP.response(in: received, atEnd: isComplete || error != nil) {
                        finish(.success(response))
                    } else {
                        receive()
                    }
                } catch {
                    finish(.failure(error))
                }
            }
        }

        /// Starts the wait for the server's next sign of life over. One watchdog serves the whole
        /// exchange: it is started at the first call, restarted at every arrival and cancelled in
        /// `finish`, and it holds the exchange weakly, so that nothing keeps the response read so
        /// far once the request has ended.
        private func restartWatchdog() {
            if let watchdog { return watchdog.restart() }
            watchdog = startWatchdog(queue, idleTimeout) { [weak self] in self?.finish(.failure(URLError(.timedOut))) }
        }

        private func finish(_ result: Result<Response, any Error>) {
            guard !isFinished else { return }
            isFinished = true
            watchdog?.cancel()
            watchdog = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation?.resume(with: result)
            continuation = nil
        }

        /// Reported as `URLSession` reports the same trouble, so the failure reads the same.
        private static func failure(_ error: NWError, connected: Bool) -> URLError {
            if case .dns = error { return URLError(.cannotFindHost) }
            return URLError(connected ? .networkConnectionLost : .cannotConnectToHost)
        }
    }
}
