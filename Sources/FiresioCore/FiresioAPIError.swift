import Foundation

/// A JSON value of any shape, used for the open `details` object of the error envelope.
public enum FiresioJSONValue: Sendable, Equatable, Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: FiresioJSONValue])
    case array([FiresioJSONValue])
    case null

    /// Reads any JSON value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([FiresioJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: FiresioJSONValue].self))
        }
    }

    /// Writes the value back as JSON.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    /// The value as a string, when it is one.
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// The value as an integer, when it is a whole number.
    public var intValue: Int? {
        guard case .number(let value) = self, value.rounded() == value, abs(value) < 9.0e15 else { return nil }
        return Int(value)
    }
}

/// An error answered by a Firesio server: the envelope `{ code, message?, requestId, details? }`
/// read together with the HTTP status (ticket 60, section 2.1).
public struct FiresioAPIError: Error, Sendable, Equatable {
    /// What the client should do about an error, read from a standard `code`, else from the status.
    public enum Kind: Sendable, Equatable {
        /// 400 `invalid_request`: a programming error; log it.
        case invalidRequest
        /// 401 `unauthorized`: the session is gone after one refresh.
        case unauthorized
        /// 402 `plan_required`: open the paywall (`feature`).
        case planRequired
        /// 403 `account_blocked`: show the Blocked screen.
        case accountBlocked
        /// 403 with any other code.
        case forbidden
        /// 404 `not_found`.
        case notFound
        /// 405 `method_not_allowed`.
        case methodNotAllowed
        /// 409 with an app's own code (`key_taken`, `account_exists`, ...): read `code`.
        case conflict
        /// 413 `request_too_large`.
        case requestTooLarge
        /// 426 `update_required`: show the ForceUpdate screen (`minBuild`).
        case updateRequired
        /// 429 `rate_limited`: wait `retryAfter`.
        case rateLimited
        /// 429 `quota_exceeded`: the plan's allowance is used up (`feature`).
        case quotaExceeded
        /// 500 `internal_error` and any other 5xx but 503: try again later.
        case serverError
        /// 503 `unavailable`: try again after `retryAfter`.
        case unavailable
        /// Any other status.
        case other
    }

    /// The HTTP status.
    public let status: Int
    /// The envelope's `code`, or the standard code of the status when the body is not an envelope.
    public let code: String
    /// English text for logs; never shown to a person (translate by `code`).
    public let message: String?
    /// The envelope's `requestId`, else the `x-request-id` header.
    public let requestId: String?
    /// The envelope's `details` object.
    public let details: [String: FiresioJSONValue]?
    /// Seconds from the `retry-after` header (429, 503).
    public let retryAfter: TimeInterval?

    /// An error given in full; `decode(status:body:headers:)` makes the ones the client throws.
    public init(
        status: Int,
        code: String,
        message: String? = nil,
        requestId: String? = nil,
        details: [String: FiresioJSONValue]? = nil,
        retryAfter: TimeInterval? = nil
    ) {
        self.status = status
        self.code = code
        self.message = message
        self.requestId = requestId
        self.details = details
        self.retryAfter = retryAfter
    }

    /// The kind: a standard code decides it, an unknown code falls back to the status.
    public var kind: Kind {
        Self.kindOfStandardCode[code] ?? Self.kind(ofStatus: status)
    }

    /// `details.minBuild` of a 426 answer.
    public var minBuild: Int? { details?["minBuild"]?.intValue }

    /// `details.feature` of a 402 or `quota_exceeded` answer.
    public var feature: String? { details?["feature"]?.stringValue }

    /// Reads an error answer. A body that is not an envelope keeps the status and gets its standard code.
    /// `retry-after` is read as seconds or as an HTTP date (`Wed, 21 Oct 2026 07:28:00 GMT`, counted from `now`).
    public static func decode(status: Int, body: Data, headers: [String: String], now: Date = Date()) -> FiresioAPIError {
        let envelope = try? JSONDecoder().decode(Envelope.self, from: body)
        let headerRequestId = headers.first { $0.key.lowercased() == "x-request-id" }?.value
        let retryHeader = headers.first { $0.key.lowercased() == "retry-after" }?.value
        let code = envelope?.code.flatMap { $0.isEmpty ? nil : $0 } ?? standardCode(ofStatus: status)
        return FiresioAPIError(
            status: status,
            code: code,
            message: envelope?.message,
            requestId: envelope?.requestId ?? headerRequestId,
            details: envelope?.details,
            retryAfter: retryHeader.flatMap { retryAfterSeconds($0, now: now) }
        )
    }

    /// A `Retry-After` value (RFC 9110 section 10.2.3): a number of seconds, or an HTTP date as
    /// seconds from `now` (a date in the past is 0). `nil` for anything else.
    static func retryAfterSeconds(_ value: String, now: Date) -> TimeInterval? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(text) { return seconds >= 0 ? seconds : nil }
        let formats = ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return max(0, date.timeIntervalSince(now)) }
        }
        return nil
    }

    /// The standard code the contract gives a status, used when the body carries none.
    public static func standardCode(ofStatus status: Int) -> String {
        switch status {
        case 400: "invalid_request"
        case 401: "unauthorized"
        case 402: "plan_required"
        case 403: "forbidden"
        case 404: "not_found"
        case 405: "method_not_allowed"
        case 409: "conflict"
        case 413: "request_too_large"
        case 426: "update_required"
        case 429: "rate_limited"
        case 503: "unavailable"
        case 500...599: "internal_error"
        default: "http_\(status)"
        }
    }

    private static let kindOfStandardCode: [String: Kind] = [
        "invalid_request": .invalidRequest,
        "unauthorized": .unauthorized,
        "plan_required": .planRequired,
        "account_blocked": .accountBlocked,
        "not_found": .notFound,
        "method_not_allowed": .methodNotAllowed,
        "request_too_large": .requestTooLarge,
        "update_required": .updateRequired,
        "rate_limited": .rateLimited,
        "quota_exceeded": .quotaExceeded,
        "internal_error": .serverError,
        "unavailable": .unavailable,
    ]

    private static func kind(ofStatus status: Int) -> Kind {
        switch status {
        case 400, 422: .invalidRequest
        case 401: .unauthorized
        case 402: .planRequired
        case 403: .forbidden
        case 404: .notFound
        case 405: .methodNotAllowed
        case 409: .conflict
        case 413: .requestTooLarge
        case 426: .updateRequired
        case 429: .rateLimited
        case 503: .unavailable
        case 500...599: .serverError
        default: .other
        }
    }

    private struct Envelope: Decodable {
        let code: String?
        let message: String?
        let requestId: String?
        let details: [String: FiresioJSONValue]?
    }
}

/// Every way a call through `FiresioHTTPClient` can fail.
public enum FiresioError: Error, Sendable, Equatable {
    /// The server answered with an error status.
    case api(FiresioAPIError)
    /// The request needs a session and the `TokenProvider` has no access token.
    case notAuthenticated
    /// The request never got an answer (offline, timed out, cancelled).
    case transport(URLError.Code)
    /// The answer was not an HTTP response.
    case invalidResponse
    /// A successful answer could not be decoded into the expected type.
    case decoding
    /// The request body could not be encoded.
    case encoding
    /// The base URL and path do not form a URL.
    case invalidURL

    /// The server's error, when there is one.
    public var apiError: FiresioAPIError? {
        if case .api(let error) = self { return error }
        return nil
    }

    /// Whether the failure may pass by itself and says nothing about the request or the session: no
    /// answer (offline, timed out), an answer that is not HTTP, a server error or a 429. A refusal
    /// (401, 403, 4xx) is not transient. A cancelled request is not either: the caller stopped it.
    public var isTransient: Bool {
        switch self {
        case .transport(let code):
            return code != .cancelled
        case .invalidResponse:
            return true
        case .api(let error):
            return error.kind == .serverError || error.kind == .unavailable || error.kind == .rateLimited
        default:
            return false
        }
    }
}
