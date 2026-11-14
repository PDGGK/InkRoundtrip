import Foundation
import Network

/// Minimal HTTP/1.1 client over a plain TCP connection (Network.framework).
///
/// Why not URLSession: App Transport Security applies to URLSession and blocks plain `http://` to LAN
/// IP addresses unless the Info.plist exceptions are honoured, and Swift Playgrounds' manifest cannot set
/// NSAllowsArbitraryLoads. ATS does not apply to Network.framework, so this always reaches server.py.
/// The local network permission still applies (and is reported clearly when it is missing).
struct HTTPResponse: Sendable {
    let status: Int
    /// Header names in lower case.
    let headers: [String: String]
    let body: Data
}

enum RawHTTPError: Error {
    case badURL
    case timedOut
    /// iOS says this app may not reach the local network (Local Network privacy). The string is the raw error.
    case localNetworkDenied(String)
    /// "Network is down" towards a LAN address while the iPad has a network interface: often a missing
    /// Local Network permission, but iOS did not say so explicitly. The string is the raw error.
    case maybeLocalNetworkDenied(String)
    case network(NWError)
    case badResponse
}

enum RawHTTP {
    static func send(_ method: String, url: URL, headers: [String: String] = [:], body: Data? = nil,
                     timeout: Double) async throws -> HTTPResponse {
        guard url.scheme?.lowercased() == "http", let host = url.host, !host.isEmpty else {
            throw RawHTTPError.badURL
        }
        let portNumber = url.port ?? 80
        guard portNumber > 0 && portNumber < 65536, let port = NWEndpoint.Port(rawValue: UInt16(portNumber)) else {
            throw RawHTTPError.badURL
        }
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query {
            path += "?" + query
        }
        let payload = body ?? Data()
        var head = "\(method) \(path) HTTP/1.1\r\n"
        head += "Host: \(host):\(portNumber)\r\n"
        head += "Connection: close\r\n"
        head += "Content-Length: \(payload.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        var request = Data(head.utf8)
        request.append(payload)

        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let exchange = Exchange(connection: connection, request: request, localTarget: isLocalHost(host))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, Error>) in
                exchange.start(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            exchange.finish(.failure(CancellationError()))
        }
    }
}

extension RawHTTP {
    /// Private / link-local / loopback IPv4, unique-local or link-local IPv6, or a .local name.
    static func isLocalHostName(_ host: String) -> Bool {
        return isLocalHost(host)
    }
}

private func isLocalHost(_ host: String) -> Bool {
    let h = host.lowercased()
    if h.hasSuffix(".local") || h == "localhost" {
        return true
    }
    let parts = h.split(separator: ".").compactMap { Int($0) }
    if parts.count == 4 {
        let a = parts[0], b = parts[1]
        return a == 10 || a == 127 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 169 && b == 254)
    }
    return h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd")
}

/// One request/response on one connection. All callbacks run on `queue`; `finish` may be called from
/// anywhere and resumes the continuation exactly once.
private final class Exchange: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let queue = DispatchQueue(label: "inkroundtrip.rawhttp")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPResponse, Error>? = nil
    private var done = false
    private var buffer = Data()
    private let localTarget: Bool
    /// Why the connection is waiting right now (cleared once it is ready); reported if the
    /// request times out while still waiting.
    private var waitingError: Error? = nil

    init(connection: NWConnection, request: Data, localTarget: Bool) {
        self.connection = connection
        self.request = request
        self.localTarget = localTarget
    }

    func start(continuation: CheckedContinuation<HTTPResponse, Error>, timeout: Double) {
        lock.lock()
        if done {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.waitingError = nil   // a later timeout is a timeout, not the old waiting reason
                self.sendRequest()
            case .waiting(let error):
                // Refused = nothing listening: fail now. Anything else (no path yet, the Local Network
                // prompt still on screen, Wi-Fi coming up): keep waiting until this request's own timeout;
                // NWConnection retries by itself when the path changes (e.g. the user taps Allow).
                if case .posix(let code) = error, code == .ECONNREFUSED {
                    self.finish(.failure(self.classify(error)))
                } else {
                    self.waitingError = self.classify(error)
                }
            case .failed(let error):
                self.finish(.failure(self.classify(error)))
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self else { return }
            self.finish(.failure(self.waitingError ?? RawHTTPError.timedOut))
        }
    }

    private func classify(_ error: NWError) -> Error {
        let path = connection.currentPath
        // Only these two are iOS explicitly saying "Local Network permission".
        if let reason = path?.unsatisfiedReason, reason == .localNetworkDenied {
            return RawHTTPError.localNetworkDenied(error.debugDescription)
        }
        if case .dns(let code) = error, code == -65570 {   // kDNSServiceErr_PolicyDenied
            return RawHTTPError.localNetworkDenied(error.debugDescription)
        }
        // "Network is down" towards a LAN address while the iPad does have an interface: a likely, not a
        // certain, sign of the missing permission (this is what the iPad reported before).
        if case .posix(let code) = error, code == .ENETDOWN, localTarget,
           let path = path, !path.availableInterfaces.isEmpty {
            return RawHTTPError.maybeLocalNetworkDenied(error.debugDescription)
        }
        return RawHTTPError.network(error)
    }

    private func sendRequest() {
        connection.send(content: request, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                self.finish(.failure(self.classify(error)))
                return
            }
            self.receive()
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
            }
            do {
                if let response = try self.parse(final: false) {
                    self.finish(.success(response))
                    return
                }
                if isComplete {
                    if let response = try self.parse(final: true) {
                        self.finish(.success(response))
                    } else {
                        self.finish(.failure(RawHTTPError.badResponse))   // closed before the end
                    }
                    return
                }
            } catch {
                self.finish(.failure(RawHTTPError.badResponse))
                return
            }
            if let error = error {
                self.finish(.failure(self.classify(error)))
                return
            }
            self.receive()
        }
    }

    private static let crlf = Data("\r\n".utf8)
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let maxHeader = 64 * 1024
    private static let maxBody = 64 * 1024 * 1024

    /// A complete response, nil if more bytes are needed, or throws if this is not HTTP we can read.
    /// `final` = the server closed the connection. Message length per RFC 9112 section 6.3:
    /// 1xx are skipped, 204/304 have no body, then chunked, then Content-Length, then until close.
    private func parse(final: Bool) throws -> HTTPResponse? {
        while true {
            guard let range = buffer.range(of: Self.headerEnd) else {
                if buffer.count > Self.maxHeader {
                    throw RawHTTPError.badResponse
                }
                return nil
            }
            // ISO Latin 1 decodes any byte sequence, so a header is never "not text".
            guard let headText = String(data: buffer.subdata(in: buffer.startIndex..<range.lowerBound),
                                        encoding: .isoLatin1) else {
                throw RawHTTPError.badResponse
            }
            var lines = headText.components(separatedBy: "\r\n")
            let statusLine = lines.removeFirst()
            let parts = statusLine.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), parts[1].count == 3,
                  let status = Int(parts[1]), status >= 100 else {
                throw RawHTTPError.badResponse
            }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
            let bodyStart = range.upperBound
            if status < 200 {
                // 100 Continue / 103 Early Hints: an interim response; the real one follows.
                guard status != 101 else { throw RawHTTPError.badResponse }
                buffer.removeSubrange(buffer.startIndex..<bodyStart)
                continue
            }
            if status == 204 || status == 304 {
                return HTTPResponse(status: status, headers: headers, body: Data())
            }
            if let coding = headers["transfer-encoding"] {
                guard coding.lowercased() == "chunked" else { throw RawHTTPError.badResponse }
                guard let body = try decodeChunked(from: bodyStart) else { return nil }
                return HTTPResponse(status: status, headers: headers, body: body)
            }
            if let lengthText = headers["content-length"] {
                guard !lengthText.isEmpty, lengthText.utf8.count <= 12,
                      lengthText.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                      let length = Int(lengthText), length <= Self.maxBody else {
                    throw RawHTTPError.badResponse
                }
                guard buffer.endIndex - bodyStart >= length else { return nil }
                return HTTPResponse(status: status, headers: headers,
                                    body: buffer.subdata(in: bodyStart..<(bodyStart + length)))
            }
            guard final else { return nil }   // no length: the body runs until the server closes
            return HTTPResponse(status: status, headers: headers, body: buffer.subdata(in: bodyStart..<buffer.endIndex))
        }
    }

    /// Chunked transfer coding (RFC 9112 section 7.1): hex size [; extensions] CRLF, data CRLF, ...,
    /// 0 CRLF, trailer lines, CRLF. nil = not all of it has arrived yet.
    private func decodeChunked(from start: Data.Index) throws -> Data? {
        var pos = start
        var body = Data()
        while true {
            guard let lineEnd = buffer.range(of: Self.crlf, in: pos..<buffer.endIndex) else {
                if buffer.endIndex - pos > 4096 { throw RawHTTPError.badResponse }
                return nil
            }
            guard let line = String(data: buffer.subdata(in: pos..<lineEnd.lowerBound), encoding: .isoLatin1) else {
                throw RawHTTPError.badResponse
            }
            let sizeText = (line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                .trimmingCharacters(in: .whitespaces)
            guard !sizeText.isEmpty, sizeText.count <= 15, sizeText.allSatisfy({ $0.isHexDigit }),
                  let size = Int(sizeText, radix: 16) else {
                throw RawHTTPError.badResponse
            }
            pos = lineEnd.upperBound
            if size == 0 {
                // Trailer fields, then an empty line.
                while true {
                    guard let end = buffer.range(of: Self.crlf, in: pos..<buffer.endIndex) else {
                        return nil
                    }
                    if end.lowerBound == pos {
                        return body
                    }
                    pos = end.upperBound
                }
            }
            guard body.count + size <= Self.maxBody else { throw RawHTTPError.badResponse }
            guard buffer.endIndex - pos >= size + 2 else { return nil }
            body.append(buffer.subdata(in: pos..<(pos + size)))
            pos += size
            guard buffer.subdata(in: pos..<(pos + 2)) == Self.crlf else { throw RawHTTPError.badResponse }
            pos += 2
        }
    }

    func finish(_ result: Result<HTTPResponse, Error>) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        connection.stateUpdateHandler = nil
        connection.cancel()
        switch result {
        case .success(let response):
            continuation?.resume(returning: response)
        case .failure(let error):
            continuation?.resume(throwing: error)
        }
    }
}
