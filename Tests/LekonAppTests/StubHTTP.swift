import Foundation

/// A URLSession whose every request is recorded and answered by a handler, never sent. Each stub has its own id, carried in a header, so
/// tests running in parallel never see each other's requests.
final class StubHTTP: @unchecked Sendable {
    struct Recorded: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }
    typealias Handler = @Sendable (Recorded) -> (Int, Data)

    let id = UUID().uuidString
    let session: URLSession
    private let lock = NSLock()
    private var recorded: [Recorded] = []
    private var handler: Handler

    init(_ handler: @escaping Handler = { _ in (500, Data()) }) {
        self.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        configuration.httpAdditionalHeaders = [StubProtocol.header: id]
        session = URLSession(configuration: configuration)
        StubProtocol.register(self)
    }

    var requests: [Recorded] { lock.withLock { recorded } }
    func respond(_ handler: @escaping Handler) { lock.withLock { self.handler = handler } }

    fileprivate func answer(_ request: Recorded) -> (Int, Data) {
        lock.withLock { recorded.append(request); return handler }(request)
    }
}

final class StubProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Lekon-Stub"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [String: StubHTTP] = [:]

    static func register(_ stub: StubHTTP) { lock.withLock { stubs[stub.id] = stub } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.header), let stub = Self.lock.withLock({ Self.stubs[id] }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        var headers = request.allHTTPHeaderFields ?? [:]
        headers[Self.header] = nil
        let recorded = StubHTTP.Recorded(method: request.httpMethod ?? "GET", url: url, headers: headers, body: body)
        // Answered off the loading thread, so a slow answer never holds up another request.
        DispatchQueue.global().async { self.finish(stub.answer(recorded), url: url) }
    }

    private func finish(_ answer: (Int, Data), url: URL) {
        let (status, data) = answer
        if status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

enum AuthReply {
    static func session(access: String = "access-1", refresh: String = "refresh-1", expiresAt: Double = 4_000_000_000, id: String = "6F1B6A7E-0000-4000-8000-000000000001", email: String = "me@example.com") -> (Int, Data) {
        (200, Data(#"{"access_token":"\#(access)","token_type":"bearer","expires_in":3600,"expires_at":\#(expiresAt),"refresh_token":"\#(refresh)","user":{"id":"\#(id)","email":"\#(email)"}}"#.utf8))
    }
    static func error(_ status: Int, code: String, message: String = "") -> (Int, Data) {
        (status, Data(#"{"code":\#(status),"error_code":"\#(code)","msg":"\#(message)"}"#.utf8))
    }
}
