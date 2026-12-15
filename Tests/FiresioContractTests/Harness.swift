import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// What a client does with a sample's `request`: the coverage test holds each decision to it.
enum RequestDecision: Sendable {
    /// The client sends this request: method, path, the headers it owns and the body (minus `ignore`).
    case sends
    /// The client calls the same method and path, with a body or headers the sample changed on
    /// purpose (a body the server refuses, no bearer token); the reason says which.
    case sameRoute(String)
    /// No client makes this request (a method the path does not take, a body no client writes).
    case never(String)
}

/// The client's decision about one sample: what it sends and how it reads the answer.
struct ContractCase: Sendable {
    /// Must be given exactly when the sample has a `request`.
    let request: RequestDecision?
    /// Drives the client against a server answering the sample; returns every request it sent.
    let check: @Sendable (Fixture) async throws -> [RecordedRequest]

    init(_ request: RequestDecision? = nil, _ check: @escaping @Sendable (Fixture) async throws -> [RecordedRequest]) {
        self.request = request
        self.check = check
    }
}

/// The headers whose sample value a client must send as it is (the stand-in bearer token, the
/// build); `idempotency-key` must be there with any value; `x-request-id` is the server's echo.
private let exactHeaders: Set<String> = ["authorization", "content-type", "x-app-version", "x-app-build"]

/// Holds a sent request to a sample's `request` as the decision says.
func expectRequest(_ sent: [RecordedRequest], _ fixture: Fixture, _ decision: RequestDecision) {
    guard let want = fixture.request else { return }
    let route = sent.filter { $0.method == want.method && $0.path == want.path }
    switch decision {
    case .never:
        #expect(route.isEmpty, "\(fixture.name): a client sent \(want.method) \(want.path)")
    case .sameRoute:
        #expect(!route.isEmpty, "\(fixture.name): no request to \(want.method) \(want.path); sent \(sent.map { "\($0.method) \($0.path)" })")
    case .sends:
        guard let request = route.first else {
            Issue.record("\(fixture.name): no request to \(want.method) \(want.path); sent \(sent.map { "\($0.method) \($0.path)" })")
            return
        }
        for (name, value) in want.headers where name != "x-request-id" {
            if exactHeaders.contains(name) {
                #expect(request.header(name) == value, "\(fixture.name): header \(name)")
            } else {
                #expect(request.header(name) != nil, "\(fixture.name): header \(name) missing")
            }
        }
        if want.headers["authorization"] == nil {
            #expect(request.header("authorization") == nil, "\(fixture.name): a bearer token the sample does not send")
        }
        let body = request.body.isEmpty ? nil : try? JSONDecoder().decode(FiresioJSONValue.self, from: request.body)
        if let text = want.bodyText {
            #expect(String(decoding: request.body, as: UTF8.self) == text, "\(fixture.name): body text")
        } else {
            let differences = jsonDifferences(body, want.body, at: "body", ignoring: fixture)
            #expect(differences.isEmpty, "\(fixture.name): body differs at \(differences)")
        }
    }
}

/// The paths where two JSON values differ (a missing key and an extra key both count).
func jsonDifferences(_ have: FiresioJSONValue?, _ want: FiresioJSONValue?, at path: String, ignoring fixture: Fixture) -> [String] {
    if fixture.ignores(path) { return have == nil ? [path] : [] }
    switch (have, want) {
    case (.object(let a), .object(let b)):
        return Set(a.keys).union(b.keys).sorted().flatMap { jsonDifferences(a[$0], b[$0], at: "\(path).\($0)", ignoring: fixture) }
    case (.array(let a), .array(let b)) where a.count == b.count:
        return zip(a, b).enumerated().flatMap { jsonDifferences($1.0, $1.1, at: "\(path).\($0)", ignoring: fixture) }
    default:
        return have == want ? [] : [path]
    }
}

/// Holds a thrown error to an error sample: status, code, message, request id, details and
/// `retry-after` as the server wrote them, and the kind the client acts on.
func expectAPIError(_ error: FiresioError?, _ fixture: Fixture, kind: FiresioAPIError.Kind, sourceLocation: SourceLocation = #_sourceLocation) {
    guard let api = error?.apiError else {
        Issue.record("\(fixture.name): expected the server's error, got \(String(describing: error))", sourceLocation: sourceLocation)
        return
    }
    #expect(api.status == fixture.response.status, sourceLocation: sourceLocation)
    #expect(api.code == fixture.bodyValue("code")?.stringValue, sourceLocation: sourceLocation)
    #expect(api.message == fixture.bodyValue("message")?.stringValue, sourceLocation: sourceLocation)
    #expect(api.requestId == fixture.bodyValue("requestId")?.stringValue, sourceLocation: sourceLocation)
    if case .object(let details) = fixture.bodyValue("details") {
        #expect(api.details == details, sourceLocation: sourceLocation)
    } else {
        #expect(api.details == nil, sourceLocation: sourceLocation)
    }
    #expect(api.retryAfter == fixture.response.headers["retry-after"].flatMap(TimeInterval.init), sourceLocation: sourceLocation)
    #expect(api.kind == kind, "\(fixture.name): kind", sourceLocation: sourceLocation)
}

/// Runs a client call and returns the `FiresioError` it threw (`nil` when it succeeded; any other
/// error is recorded as an issue).
func failure<T>(_ call: () async throws -> T, sourceLocation: SourceLocation = #_sourceLocation) async -> FiresioError? {
    do {
        _ = try await call()
        return nil
    } catch let error as FiresioError {
        return error
    } catch {
        Issue.record("not a FiresioError: \(error)", sourceLocation: sourceLocation)
        return nil
    }
}

/// A fake server that answers by `METHOD /path`: each route serves its answers in order and keeps
/// serving the last one; any other request gets `fallback`.
final class Router: Sendable {
    let server: FakeServer

    init(_ routes: [String: [FakeResponse]], fallback: FakeResponse = FakeResponse(status: 599)) {
        let queues = OSAllocatedUnfairLock(initialState: routes)
        server = FakeServer { request in
            queues.withLock { queues in
                let key = "\(request.method) \(request.path)"
                guard var answers = queues[key], let first = answers.first else { return fallback }
                if answers.count > 1 {
                    answers.removeFirst()
                    queues[key] = answers
                }
                return first
            }
        }
    }

    var requests: [RecordedRequest] { server.requests }
}

extension FakeServer {
    /// A server that answers every request with the sample's response.
    convenience init(answering fixture: Fixture) {
        let answer = fixture.answer
        self.init { _ in answer }
    }

    /// A client signed in with the sample's stand-in bearer token (`token-u1`), sending the sample's
    /// version and build; its refresh gives `next` (`nil`: the session cannot be refreshed).
    func client(for fixture: Fixture, next: String? = nil, events: FiresioEvents = FiresioEvents()) -> (FiresioHTTPClient, FakeTokens) {
        let headers = fixture.request?.headers ?? [:]
        let bearer = headers["authorization"].map { String($0.dropFirst("Bearer ".count)) } ?? "token-u1"
        let tokens = FakeTokens(current: bearer, next: next)
        let client = FiresioHTTPClient(
            configuration: configuration(version: headers["x-app-version"] ?? "1.4.0", build: headers["x-app-build"] ?? "142"),
            tokenProvider: tokens,
            events: events,
            session: session,
            timeout: 5,
            acceptLanguage: { "en-US" }
        )
        return (client, tokens)
    }
}

/// Collects the app-wide events a client published.
final class EventLog: Sendable {
    let bus = FiresioEvents()
    private let received = OSAllocatedUnfairLock(initialState: [FiresioEvent]())
    private let task: Task<Void, Never>

    init() {
        let stream = bus.stream()
        let received = received
        task = Task {
            for await event in stream {
                received.withLock { $0.append(event) }
            }
        }
    }

    deinit {
        task.cancel()
    }

    func events() async -> [FiresioEvent] {
        for _ in 0..<40 where received.withLock({ $0.isEmpty }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return received.withLock { $0 }
    }
}
