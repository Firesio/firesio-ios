import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

/// One row of the status and code table of ticket 60, section 2.1.
struct ContractRow: Sendable, CustomTestStringConvertible {
    let status: Int
    let code: String
    let kind: FiresioAPIError.Kind
    var details: String = "null"
    var headers: [String: String] = [:]

    var testDescription: String { "\(status) \(code)" }
}

private let contractTable: [ContractRow] = [
    ContractRow(status: 400, code: "invalid_request", kind: .invalidRequest),
    ContractRow(status: 401, code: "unauthorized", kind: .unauthorized, headers: ["www-authenticate": "Bearer"]),
    ContractRow(status: 402, code: "plan_required", kind: .planRequired, details: #"{"feature":"exports"}"#),
    ContractRow(status: 403, code: "account_blocked", kind: .accountBlocked),
    ContractRow(status: 404, code: "not_found", kind: .notFound),
    ContractRow(status: 405, code: "method_not_allowed", kind: .methodNotAllowed),
    ContractRow(status: 409, code: "key_taken", kind: .conflict),
    ContractRow(status: 409, code: "account_exists", kind: .conflict),
    ContractRow(status: 413, code: "request_too_large", kind: .requestTooLarge),
    ContractRow(status: 426, code: "update_required", kind: .updateRequired, details: #"{"minBuild":57}"#),
    ContractRow(status: 429, code: "rate_limited", kind: .rateLimited, headers: ["retry-after": "30"]),
    ContractRow(status: 429, code: "quota_exceeded", kind: .quotaExceeded, details: #"{"feature":"ai"}"#),
    ContractRow(status: 500, code: "internal_error", kind: .serverError),
    ContractRow(status: 503, code: "unavailable", kind: .unavailable, headers: ["retry-after": "5"]),
]

/// Sends one GET and returns the error it fails with.
func failure(of server: FakeServer, requiresAuth: Bool = false, events: FiresioEvents = FiresioEvents()) async -> FiresioError? {
    let client = server.client(tokens: FakeTokens(current: "tok", next: nil), events: events)
    do {
        _ = try await client.send(FiresioRequest(.get, path: "api/v1/me", requiresAuth: requiresAuth))
        return nil
    } catch {
        return error
    }
}

@Suite("FiresioHTTPClient errors")
struct HTTPClientErrorTests {
    @Test("decodes the error envelope of every status in the contract table", arguments: contractTable)
    func decodesEnvelope(row: ContractRow) async throws {
        var headers = row.headers
        headers["x-request-id"] = "req-\(row.status)"
        let body = #"{"code":"\#(row.code)","message":"English for logs","requestId":"req-\#(row.status)","details":\#(row.details)}"#
        let server = FakeServer { [headers] _ in .json(row.status, body, headers: headers) }

        let error = try #require(await failure(of: server)?.apiError)
        #expect(error.status == row.status)
        #expect(error.code == row.code)
        #expect(error.kind == row.kind)
        #expect(error.message == "English for logs")
        #expect(error.requestId == "req-\(row.status)")
        if row.status == 426 { #expect(error.minBuild == 57) }
        if row.code == "plan_required" { #expect(error.feature == "exports") }
        if row.code == "quota_exceeded" { #expect(error.feature == "ai") }
        if let retry = row.headers["retry-after"] { #expect(error.retryAfter == TimeInterval(retry)) }
    }

    @Test("an app's own code keeps its text and takes its kind from the status")
    func unknownCodeFallsBackByStatus() async throws {
        let cases: [(Int, String, FiresioAPIError.Kind)] = [
            (409, "slot_taken", .conflict),
            (403, "not_your_shop", .forbidden),
            (400, "bad_coupon", .invalidRequest),
            (502, "upstream_down", .serverError),
            (418, "teapot", .other),
        ]
        for (status, code, kind) in cases {
            let server = FakeServer { _ in .json(status, #"{"code":"\#(code)","requestId":"r"}"#) }
            let error = try #require(await failure(of: server)?.apiError)
            #expect(error.code == code)
            #expect(error.kind == kind)
        }
    }

    @Test("a body that is not an envelope gets the status's standard code and the header's request id")
    func nonEnvelopeBody() async throws {
        let server = FakeServer { _ in
            FakeResponse(status: 503, headers: ["x-request-id": "edge-1", "Content-Type": "text/html"], body: Data("<html>".utf8))
        }
        let error = try #require(await failure(of: server)?.apiError)
        #expect(error.code == "unavailable")
        #expect(error.kind == .unavailable)
        #expect(error.requestId == "edge-1")
        #expect(error.message == nil)
    }

    @Test("426 publishes updateRequired with details.minBuild")
    func updateRequiredEvent() async throws {
        let events = FiresioEvents()
        var stream = events.stream().makeAsyncIterator()
        let server = FakeServer { _ in
            .json(426, #"{"code":"update_required","requestId":"r","details":{"minBuild":57}}"#)
        }
        let error = try #require(await failure(of: server, events: events)?.apiError)
        #expect(error.kind == .updateRequired)
        #expect(await stream.next() == .updateRequired(minBuild: 57))
        #expect(events.lastEvent == .updateRequired(minBuild: 57))
    }

    @Test("403 account_blocked publishes accountBlocked; another 403 publishes nothing")
    func accountBlockedEvent() async throws {
        let events = FiresioEvents()
        var stream = events.stream().makeAsyncIterator()
        let other = FakeServer { _ in .json(403, #"{"code":"not_your_shop","requestId":"r"}"#) }
        _ = await failure(of: other, events: events)
        #expect(events.lastEvent == nil)

        let blocked = FakeServer { _ in .json(403, #"{"code":"account_blocked","requestId":"r"}"#) }
        _ = await failure(of: blocked, requiresAuth: true, events: events)
        #expect(await stream.next() == .accountBlocked)
        #expect(blocked.requests.count == 1)
    }

    @Test("every subscriber receives the event")
    func everySubscriberReceives() async {
        let events = FiresioEvents()
        var first = events.stream().makeAsyncIterator()
        var second = events.stream().makeAsyncIterator()
        events.publish(.accountBlocked)
        #expect(await first.next() == .accountBlocked)
        #expect(await second.next() == .accountBlocked)
    }

    @Test("a 2xx body that does not decode is a decoding error")
    func decodingError() async {
        struct Me: Decodable { let id: String }
        let server = FakeServer { _ in .json(200, #"{"other":1}"#) }
        let client = server.client()
        await #expect(throws: FiresioError.decoding) {
            try await client.send(FiresioRequest(.get, path: "api/v1/me", requiresAuth: false), decoding: Me.self)
        }
    }
}
