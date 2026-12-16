import Foundation

/// The HTTP methods the Firesio API uses.
public enum FiresioHTTPMethod: String, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case patch = "PATCH"
    case delete = "DELETE"
}

/// One request to the app's server, relative to `FiresioConfiguration.baseURL`.
public struct FiresioRequest: Sendable {
    /// The HTTP method.
    public var method: FiresioHTTPMethod
    /// The path under the base URL, for example `api/v1/support/tickets` (a leading `/` is ignored).
    public var path: String
    /// Query items appended to the URL.
    public var query: [URLQueryItem]
    /// The raw body (JSON, or an image for uploads).
    public var body: Data?
    /// The body's `Content-Type`; `application/json` when a body is set and this is `nil`.
    public var contentType: String?
    /// Extra headers; they cannot replace `Authorization`.
    public var headers: [String: String]
    /// Sent as `Idempotency-Key`, so a write the server already took is not done twice.
    public var idempotencyKey: String?
    /// Whether the request carries the bearer token (and fails with `notAuthenticated` without one).
    public var requiresAuth: Bool
    /// Overrides the client's timeout for this request.
    public var timeout: TimeInterval?
    /// Whether the request may make the person's session when there is none (the default: a call
    /// the person asked for does). A call that must not (a crash report, removing a push token at
    /// logout) sets `false`: without a session it fails with `notAuthenticated` and nothing is made.
    public var createsSession: Bool

    /// A request; every part but the path has a default (a GET that needs a session).
    public init(
        _ method: FiresioHTTPMethod = .get,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        headers: [String: String] = [:],
        idempotencyKey: String? = nil,
        requiresAuth: Bool = true,
        timeout: TimeInterval? = nil,
        createsSession: Bool = true
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.contentType = contentType
        self.headers = headers
        self.idempotencyKey = idempotencyKey
        self.requiresAuth = requiresAuth
        self.timeout = timeout
        self.createsSession = createsSession
    }

    /// A request whose body is `value` encoded as JSON.
    public static func json(
        _ method: FiresioHTTPMethod,
        path: String,
        body value: some Encodable,
        idempotencyKey: String? = nil,
        requiresAuth: Bool = true,
        createsSession: Bool = true
    ) throws(FiresioError) -> FiresioRequest {
        guard let data = try? FiresioJSON.makeEncoder().encode(value) else { throw .encoding }
        return FiresioRequest(
            method,
            path: path,
            body: data,
            contentType: "application/json",
            idempotencyKey: idempotencyKey,
            requiresAuth: requiresAuth,
            createsSession: createsSession
        )
    }
}

/// A successful (2xx) answer.
public struct FiresioResponse: Sendable {
    /// The HTTP status (200 to 299).
    public let status: Int
    /// The raw body; empty for a 204.
    public let data: Data
    /// Response headers, names as the server sent them.
    public let headers: [String: String]

    /// An answer; the client makes these, tests may too.
    public init(status: Int, data: Data, headers: [String: String]) {
        self.status = status
        self.data = data
        self.headers = headers
    }

    /// Decodes the body as JSON.
    public func decode<T: Decodable>(_ type: T.Type = T.self) throws(FiresioError) -> T {
        guard let value = try? FiresioJSON.makeDecoder().decode(type, from: data) else { throw .decoding }
        return value
    }
}

/// The JSON coders the kit uses: plain keys, instants as epoch milliseconds numbers (decoded as numbers).
public enum FiresioJSON {
    /// An encoder with sorted keys, so the same value always gives the same bytes.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// A plain decoder (instants stay numbers of epoch milliseconds).
    public static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}
