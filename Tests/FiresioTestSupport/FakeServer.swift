import FiresioCore
import Foundation
import os

/// A request the fake server received.
public struct RecordedRequest: Sendable {
    public let method: String
    public let path: String
    public let query: String?
    public let headers: [String: String]
    public let body: Data

    /// A header by name, case-insensitively.
    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The body as a JSON object.
    public var jsonBody: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

/// What the fake server answers.
public struct FakeResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// An answer with a JSON body written as text.
    public static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> FakeResponse {
        var all = headers
        all["Content-Type"] = "application/json"
        return FakeResponse(status: status, headers: all, body: Data(text.utf8))
    }
}

/// An in-process HTTP server for tests, behind a `URLProtocol`.
///
/// Each server owns a unique host, so tests running in parallel never see each other's requests.
public final class FakeServer: Sendable {
    public typealias Handler = @Sendable (RecordedRequest) -> FakeResponse

    /// The base URL requests to this server start with.
    public let baseURL: URL
    /// A URL session whose requests reach this server (and every other `FakeServer`).
    public let session: URLSession

    private let handler: Handler
    private let recorded = OSAllocatedUnfairLock(initialState: [RecordedRequest]())

    public init(handler: @escaping Handler) {
        let host = "fake-\(UUID().uuidString.lowercased()).test"
        guard let url = URL(string: "https://\(host)") else { preconditionFailure("fake host is a valid URL") }
        baseURL = url
        self.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeURLProtocol.self]
        session = URLSession(configuration: configuration)
        FakeURLProtocol.register(self, host: host)
    }

    /// Every request received so far, in order.
    public var requests: [RecordedRequest] {
        recorded.withLock { $0 }
    }

    /// A client configuration pointing at this server.
    public func configuration(version: String = "1.4.0", build: String = "42") -> FiresioConfiguration {
        FiresioConfiguration(baseURL: baseURL, appVersion: version, appBuild: build)
    }

    /// A `FiresioHTTPClient` wired to this server.
    public func client(
        tokens: (any TokenProvider)? = nil,
        events: FiresioEvents = FiresioEvents(),
        acceptLanguage: @escaping @Sendable () -> String = { "en-US" },
        osVersion: @escaping @Sendable () -> String = { "iOS 26.1" }
    ) -> FiresioHTTPClient {
        FiresioHTTPClient(
            configuration: configuration(),
            tokenProvider: tokens,
            events: events,
            session: session,
            timeout: 5,
            acceptLanguage: acceptLanguage,
            osVersion: osVersion
        )
    }

    fileprivate func answer(_ request: RecordedRequest) -> FakeResponse {
        recorded.withLock { $0.append(request) }
        return handler(request)
    }
}

/// Routes each request to the `FakeServer` that owns its host.
final class FakeURLProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = OSAllocatedUnfairLock(initialState: [String: FakeServer]())

    static func register(_ server: FakeServer, host: String) {
        servers.withLock { $0[host] = server }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return servers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let server = Self.servers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            path: url.path,
            query: url.query,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.body(of: request)
        )
        let answer = server.answer(recorded)
        guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// A `TokenProvider` for tests: counts refreshes, can be slow, can fail.
public actor FakeTokens: TokenProvider {
    public private(set) var current: String?
    public private(set) var refreshCount = 0
    private let next: String?
    private let refreshDelay: Duration

    /// - Parameters:
    ///   - current: the token before any refresh.
    ///   - next: what a refresh returns (`nil`: the refresh fails).
    ///   - refreshDelay: how long a refresh takes, so concurrent 401s overlap it.
    public init(current: String?, next: String?, refreshDelay: Duration = .zero) {
        self.current = current
        self.next = next
        self.refreshDelay = refreshDelay
    }

    public func accessToken() async -> String? {
        current
    }

    public func refreshAccessToken() async -> String? {
        refreshCount += 1
        if refreshDelay > .zero { try? await Task.sleep(for: refreshDelay) }
        if let next { current = next }
        return next
    }
}
