import CryptoKit
import Foundation

enum APIError: LocalizedError {
    case unreachable, unpaired, server(String)
    var errorDescription: String? {
        switch self {
        case .unreachable: return "Can't reach your Mac. Check that it's on and that both are online."
        case .unpaired: return "This phone is no longer paired with the Mac."
        case .server(let s): return s.prefix(1).uppercased() + s.dropFirst()
        }
    }
}

/// Talks to the bridge on the Mac. Only the certificate seen at pairing is
/// accepted for it, so nobody on the network can stand in between.
final class API: NSObject, URLSessionDelegate {
    private(set) var pairing: Pairing
    private var session: URLSession!
    private let lock = NSLock()
    private var current: URL?
    private var search: Task<URL?, Never>?

    init(_ p: Pairing) {
        pairing = p
        super.init()
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 40
        c.timeoutIntervalForResource = 1800
        c.waitsForConnectivity = false
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }

    func shutDown() { session.invalidateAndCancel() }

    func urlSession(_ s: URLSession, didReceive ch: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust = ch.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return (.performDefaultHandling, nil) }
        let print = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        if print == pairing.f { return (.useCredential, URLCredential(trust: trust)) }
        // Only an address you set up yourself, like a tunnel, may have a
        // certificate of its own. At home or on Tailscale it must be the Mac's.
        let host = ch.protectionSpace.host
        let direct = host.hasSuffix(".local") || host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        return direct ? (.cancelAuthenticationChallenge, nil) : (.performDefaultHandling, nil)
    }

    // MARK: finding the Mac

    /// The Mac's addresses change between home Wi-Fi and elsewhere, so all
    /// known ones are tried at once and the first to answer wins.
    func locate(fresh: Bool = false) async -> URL? {
        let task: Task<URL?, Never> = lock.withLock {
            if fresh { current = nil }
            if let c = current { return Task { c } }
            if let s = search { return s }
            let t = Task { [self] in
                let found = await race()
                lock.withLock { current = found; search = nil }
                return found
            }
            search = t
            return t
        }
        return await task.value
    }

    private func race() async -> URL? {
        await withTaskGroup(of: URL?.self) { g in
            for s in Set(pairing.u) {
                guard let base = URL(string: s), base.scheme == "https" else { continue }
                g.addTask { [self] in
                    var r = request(base, "ping")
                    r.timeoutInterval = 6
                    guard let (_, res) = try? await session.data(for: r), let h = res as? HTTPURLResponse, h.statusCode == 200 || h.statusCode == 401 else { return nil }
                    return base
                }
            }
            for await u in g where u != nil { g.cancelAll(); return u }
            return nil
        }
    }

    /// Remembers addresses the Mac reports, keeping older ones as fallbacks.
    func learn(_ urls: [String]) {
        var all = urls
        for u in pairing.u where !all.contains(u) { all.append(u) }
        all = Array(all.prefix(12))
        guard all != pairing.u else { return }
        pairing.u = all
        pairing.save()
    }

    // MARK: requests

    private func request(_ base: URL, _ path: String, _ query: [String: String] = [:]) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent("v1/" + path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            c.queryItems = query.map { URLQueryItem(name: $0, value: $1) }
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var r = URLRequest(url: c.url!)
        r.setValue("Bearer " + pairing.t, forHTTPHeaderField: "Authorization")
        return r
    }

    /// Runs a request, looking for the Mac again once if its address stopped
    /// working. Every call is safe to repeat.
    private func perform<T>(_ path: String, _ query: [String: String], _ run: (URLRequest) async throws -> (T, URLResponse), setup: (inout URLRequest) -> Void = { _ in }) async throws -> (T, HTTPURLResponse) {
        for attempt in 0...1 {
            guard let base = await locate(fresh: attempt > 0) else { throw APIError.unreachable }
            var r = request(base, path, query)
            setup(&r)
            do {
                let (v, res) = try await run(r)
                guard let h = res as? HTTPURLResponse else { throw APIError.unreachable }
                if h.statusCode == 401 { throw APIError.unpaired }
                return (v, h)
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                if attempt == 1 { throw APIError.unreachable }
            }
        }
        throw APIError.unreachable
    }

    private func decode<T: Decodable>(_ d: Data, _ h: HTTPURLResponse) throws -> T {
        guard h.statusCode == 200 else { throw Self.failure(d) }
        return try JSONDecoder().decode(T.self, from: d)
    }

    private static func failure(_ d: Data) -> APIError {
        .server((try? JSONDecoder().decode([String: String].self, from: d))?["error"] ?? "Something went wrong on the Mac.")
    }

    func get<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        let (d, h) = try await perform(path, query) { try await self.session.data(for: $0) }
        return try decode(d, h)
    }

    func post<T: Decodable>(_ path: String, _ body: some Encodable) async throws -> T {
        let b = try JSONEncoder().encode(body)
        let (d, h) = try await perform(path, [:], { try await self.session.upload(for: $0, from: b) }) {
            $0.httpMethod = "POST"
            $0.timeoutInterval = 130
        }
        return try decode(d, h)
    }

    func photo(_ jid: String, _ b: Data) async throws {
        let (d, h) = try await perform("photo", ["jid": jid], { try await self.session.upload(for: $0, from: b) }) { $0.httpMethod = "POST"; $0.timeoutInterval = 90 }
        let _: OK = try decode(d, h)
    }

    struct OK: Codable { var ok: Bool? }

    /// Fire an action and only care whether it worked.
    func act(_ path: String, _ body: [String: JSON]) async throws { let _: OK = try await post(path, body) }

    func upload<T: Decodable>(_ q: SendRequest, file: URL, progress: @escaping (Double) -> Void) async throws -> T {
        let m = try JSONEncoder().encode(q).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let watch = Progress(progress)
        let (d, h) = try await perform("upload", ["m": m], { try await self.session.upload(for: $0, fromFile: file, delegate: watch) }) {
            $0.httpMethod = "POST"
            $0.timeoutInterval = 600
        }
        return try decode(d, h)
    }

    /// Downloads to a file and returns false if there is nothing to fetch.
    func download(_ path: String, _ query: [String: String], to dest: URL) async throws -> Bool {
        let (tmp, h) = try await perform(path, query) { try await self.session.download(for: $0) } setup: { $0.timeoutInterval = 300 }
        defer { try? FileManager.default.removeItem(at: tmp) }
        if h.statusCode == 204 { return false }
        guard h.statusCode == 200 else { throw Self.failure((try? Data(contentsOf: tmp)) ?? Data()) }
        _ = try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return true
    }

    func socket(hidden: Bool) async -> URLSessionWebSocketTask? {
        guard let base = await locate() else { return nil }
        var r = request(base, "socket", hidden ? ["hidden": "1"] : [:])
        r.timeoutInterval = 15
        let t = session.webSocketTask(with: r)
        t.maximumMessageSize = 16 << 20
        return t
    }

    /// A call's sound and picture get their own connection, so chats don't hold them up.
    func callSocket(_ id: String) async -> URLSessionWebSocketTask? {
        guard let base = await locate() else { return nil }
        let t = session.webSocketTask(with: request(base, "call/media", ["id": id]))
        t.maximumMessageSize = 4 << 20
        return t
    }

    private final class Progress: NSObject, URLSessionTaskDelegate {
        let f: (Double) -> Void
        init(_ f: @escaping (Double) -> Void) { self.f = f }
        func urlSession(_ s: URLSession, task: URLSessionTask, didSendBodyData n: Int64, totalBytesSent sent: Int64, totalBytesExpectedToSend all: Int64) {
            if all > 0 { f(Double(sent) / Double(all)) }
        }
    }
}

/// Just enough dynamic JSON to write request bodies inline.
enum JSON: Encodable, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral {
    case s(String), b(Bool), i(Int64), a([String])
    init(stringLiteral v: String) { self = .s(v) }
    init(booleanLiteral v: Bool) { self = .b(v) }
    init(integerLiteral v: Int64) { self = .i(v) }
    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .s(let v): try c.encode(v)
        case .b(let v): try c.encode(v)
        case .i(let v): try c.encode(v)
        case .a(let v): try c.encode(v)
        }
    }
}
