@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import os

/// A far expiry (year 2100) and a past one, epoch milliseconds.
let farFuture: Int64 = 4_102_444_800_000
let longAgo: Int64 = 1_000

/// A session answer of section 2.2.
func sessionJSON(
    account: String = "acc_1",
    authType: String = "anonymous",
    access: String,
    refresh: String,
    accessExpiresAt: Int64 = farFuture,
    extra: String = "{}",
    more: String = ""
) -> String {
    """
    {"account":{"id":"\(account)","authType":"\(authType)","displayName":null,"createdAt":1700000000000},\
    "accessToken":"\(access)","accessExpiresAt":\(accessExpiresAt),\
    "refreshToken":"\(refresh)","refreshExpiresAt":\(farFuture),"extra":\(extra)\(more)}
    """
}

func storedSession(
    account: String = "acc_1",
    access: String = "a1",
    refresh: String = "r1",
    accessExpiresAt: Int64 = farFuture,
    refreshExpiresAt: Int64 = farFuture,
    appleUserID: String? = nil
) -> FiresioSession {
    FiresioSession(
        account: FiresioAccount(id: account, authType: .anonymous, createdAt: 1_700_000_000_000),
        accessToken: access,
        accessExpiresAt: accessExpiresAt,
        refreshToken: refresh,
        refreshExpiresAt: refreshExpiresAt,
        appleUserID: appleUserID
    )
}

func apiError(_ status: Int, _ code: String) -> FakeResponse {
    .json(status, #"{"code":"\#(code)","requestId":"req_1"}"#)
}

/// A server for the auth endpoints whose answers each test sets; it keeps a rotating session and
/// accepts the current access token on `/api/v1/items` and `/api/v1/me`.
final class AuthBackend: Sendable {
    struct State: Sendable {
        var challenges = 0
        var anonymousAnswers: [FakeResponse] = []
        var refreshAnswer: FakeResponse?
        var refreshDelayMs: UInt32 = 0
        var rotation = 1
        var liveAccess: String? = "a1"
        var apple: FakeResponse?
        var delete: FakeResponse = .json(202, #"{"status":"deleted"}"#)
        var logout: FakeResponse = FakeResponse(status: 204)
    }

    let state: OSAllocatedUnfairLock<State>
    let server: FakeServer

    init() {
        let state = OSAllocatedUnfairLock(initialState: State())
        self.state = state
        server = FakeServer { request in Routes(state: state).answer(request) }
    }

    func update(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var requests: [RecordedRequest] { server.requests }

    func requests(to path: String) -> [RecordedRequest] {
        server.requests.filter { $0.path == "/api/v1/\(path)" }
    }
}

private struct Routes {
    typealias State = AuthBackend.State
    let state: OSAllocatedUnfairLock<State>

    func answer(_ request: RecordedRequest) -> FakeResponse {
        route(request)
    }

    private func route(_ request: RecordedRequest) -> FakeResponse {
        switch request.path {
        case "/api/v1/auth/challenge":
            let count = state.withLock { state in
                state.challenges += 1
                return state.challenges
            }
            return .json(200, #"{"challenge":"ch\#(count)","expiresAt":\#(farFuture)}"#)
        case "/api/v1/auth/anonymous":
            return state.withLock { state in
                state.anonymousAnswers.isEmpty
                    ? .json(201, sessionJSON(access: "a1", refresh: "r1"))
                    : state.anonymousAnswers.removeFirst()
            }
        case "/api/v1/auth/refresh":
            return refresh(request)
        case "/api/v1/auth/apple":
            return state.withLock { $0.apple } ?? apiError(500, "internal_error")
        case "/api/v1/auth/logout":
            return guarded(request) { $0.logout }
        case "/api/v1/account":
            return state.withLock { $0.delete }
        case "/api/v1/me":
            return guarded(request) { _ in .json(200, #"{"account":{"id":"acc_1","authType":"anonymous","displayName":"Ann","createdAt":1},"extra":{"shop":"s1"}}"#) }
        default:
            return guarded(request) { _ in .json(200, #"{"ok":true}"#) }
        }
    }

    private func guarded(_ request: RecordedRequest, _ ok: (State) -> FakeResponse) -> FakeResponse {
        let current = state.withLock { $0 }
        guard let live = current.liveAccess, request.header("Authorization") == "Bearer \(live)" else {
            return apiError(401, "unauthorized")
        }
        return ok(current)
    }

    private func refresh(_ request: RecordedRequest) -> FakeResponse {
        let (fixed, delay) = state.withLock { ($0.refreshAnswer, $0.refreshDelayMs) }
        if delay > 0 { usleep(delay * 1000) }
        if let fixed { return fixed }
        return state.withLock { state in
            state.rotation += 1
            state.liveAccess = "a\(state.rotation)"
            return .json(200, sessionJSON(access: "a\(state.rotation)", refresh: "r\(state.rotation)"))
        }
    }
}

/// An App Attest that hands out `key1`, `key2`, ... and attests `att-<key>`.
actor FakeAttestor: DeviceAttestor {
    private let supported: Bool
    private(set) var keys: [String] = []
    private(set) var hashes: [Data] = []

    init(supported: Bool = true) {
        self.supported = supported
    }

    var isSupported: Bool { supported }

    func generateKey() throws(DeviceAttestationError) -> String {
        guard supported else { throw .unsupported }
        keys.append("key\(keys.count + 1)")
        return keys[keys.count - 1]
    }

    func attestKey(_ keyId: String, clientDataHash: Data) throws(DeviceAttestationError) -> Data {
        hashes.append(clientDataHash)
        return Data("att-\(keyId)".utf8)
    }
}

/// Collects an `AuthSession`'s events.
final class EventRecorder: Sendable {
    private let received = OSAllocatedUnfairLock(initialState: [AuthEvent]())
    private let task: Task<Void, Never>

    init(_ auth: AuthSession) {
        let stream = auth.events()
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

    /// The events so far, after letting the stream deliver.
    func events() async -> [AuthEvent] {
        try? await Task.sleep(for: .milliseconds(50))
        return received.withLock { $0 }
    }
}

func makeAuth(
    _ backend: AuthBackend,
    bootstrap: AuthSession.Bootstrap = .whenNeeded,
    store: InMemorySessionStore = InMemorySessionStore(),
    attestor: any DeviceAttestor = FakeAttestor(),
    profile: [String: FiresioJSONValue]? = nil,
    now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) },
    configure: (inout AuthSession.Options) -> Void = { _ in }
) -> AuthSession {
    makeAuth(backend.server, bootstrap: bootstrap, store: store, attestor: attestor, profile: profile, now: now, configure: configure)
}

/// The same over any `FakeServer` (a test with a server of its own).
func makeAuth(
    _ server: FakeServer,
    bootstrap: AuthSession.Bootstrap = .whenNeeded,
    store: any SessionStore = InMemorySessionStore(),
    attestor: any DeviceAttestor = FakeAttestor(),
    profile: [String: FiresioJSONValue]? = nil,
    now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) },
    configure: (inout AuthSession.Options) -> Void = { _ in }
) -> AuthSession {
    var options = AuthSession.Options(deviceLabel: "Test phone", profile: profile, channel: { .sandbox }, now: now)
    configure(&options)
    return AuthSession(
        configuration: server.configuration(),
        bootstrap: bootstrap,
        store: store,
        attestor: attestor,
        options: options,
        events: FiresioEvents(),
        urlSession: server.session
    )
}

/// A clock a test moves by hand.
final class TestClock: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))

    func advance(_ seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }

    var read: @Sendable () -> Date { { [current] in current.withLock { $0 } } }
}

struct OK: Decodable, Sendable {
    let ok: Bool
}
