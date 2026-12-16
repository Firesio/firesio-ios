import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// A provider that records what the client asks it and answers what the test set.
private final class ScriptedProvider: TokenProvider {
    struct State: Sendable {
        var signedIn: String?
        var refresh: TokenRefreshResult
        var rejected: [String] = []
        var madeASession = 0
    }

    let state: OSAllocatedUnfairLock<State>

    init(signedIn: String?, refresh: TokenRefreshResult) {
        state = OSAllocatedUnfairLock(initialState: State(signedIn: signedIn, refresh: refresh))
    }

    /// The token, making a session when there is none (as `AuthSession` does when it bootstraps).
    func accessToken() async -> String? {
        state.withLock { state in
            if state.signedIn == nil { state.madeASession += 1; state.signedIn = "made" }
            return state.signedIn
        }
    }

    func accessTokenIfSignedIn() async -> String? {
        state.withLock { $0.signedIn }
    }

    func refreshAccessToken() async -> String? { nil }

    func refreshToken(replacing rejected: String) async -> TokenRefreshResult {
        state.withLock { state in
            state.rejected.append(rejected)
            return state.refresh
        }
    }
}

@Suite("TokenProvider: which token was refused, and why a refresh failed")
struct TokenRefreshTests {
    private func server() -> FakeServer {
        FakeServer { request in
            request.header("Authorization") == "Bearer new"
                ? .json(200, #"{"ok":true}"#)
                : .json(401, #"{"code":"unauthorized","requestId":"r"}"#)
        }
    }

    @Test("the provider is told which token the server refused, and its new token is retried")
    func toldTheRejectedToken() async throws {
        let provider = ScriptedProvider(signedIn: "old", refresh: .refreshed("new"))
        let server = server()
        _ = try await server.client(tokens: provider).send(FiresioRequest(path: "api/v1/me"))
        #expect(provider.state.withLock { $0.rejected } == ["old"])
        #expect(server.requests.map { $0.header("Authorization") } == ["Bearer old", "Bearer new"])
    }

    @Test("a refresh that cannot be made now throws ITS error, not the request's 401 (the session is not lost)")
    func transientRefresh() async {
        let provider = ScriptedProvider(signedIn: "old", refresh: .transient(.transport(.notConnectedToInternet)))
        let server = server()
        do {
            _ = try await server.client(tokens: provider).send(FiresioRequest(path: "api/v1/me"))
            Issue.record("expected the refresh's failure")
        } catch {
            #expect(error == .transport(.notConnectedToInternet))
            #expect(error.isTransient)
        }
        #expect(server.requests.count == 1)
    }

    @Test("a refresh that gives nothing (lost session) leaves the 401")
    func unavailableRefresh() async {
        let provider = ScriptedProvider(signedIn: "old", refresh: .unavailable)
        do {
            _ = try await server().client(tokens: provider).send(FiresioRequest(path: "api/v1/me"))
            Issue.record("expected a 401")
        } catch {
            #expect(error.apiError?.status == 401)
        }
    }

    @Test("a provider that only has the two original methods still refreshes")
    func defaultImplementation() async throws {
        let tokens = FakeTokens(current: "old", next: "new")
        _ = try await server().client(tokens: tokens).send(FiresioRequest(path: "api/v1/me"))
        #expect(await tokens.refreshCount == 1)
        let none = FakeTokens(current: "old", next: nil)
        #expect(await none.refreshToken(replacing: "old") == .unavailable)
        #expect(await none.accessTokenIfSignedIn() == "old")
    }

    @Test("a request that must not create a session asks for the token there is, and fails without one")
    func noSessionCreated() async throws {
        let provider = ScriptedProvider(signedIn: nil, refresh: .unavailable)
        let server = FakeServer { _ in .json(200, "{}") }
        let client = server.client(tokens: provider)

        await #expect(throws: FiresioError.notAuthenticated) {
            try await client.send(FiresioRequest(.post, path: "api/v1/diagnostics", createsSession: false))
        }
        #expect(provider.state.withLock { $0.madeASession } == 0)
        #expect(server.requests.isEmpty)

        _ = try await client.send(FiresioRequest(path: "api/v1/me"))
        #expect(provider.state.withLock { $0.madeASession } == 1)
        _ = try await client.send(FiresioRequest(.post, path: "api/v1/diagnostics", createsSession: false))
        #expect(server.requests.last?.header("Authorization") == "Bearer made")
    }

    @Test("which failures are transient")
    func transientFailures() {
        let api = { (status: Int) in FiresioError.api(FiresioAPIError(status: status, code: FiresioAPIError.standardCode(ofStatus: status))) }
        #expect(FiresioError.transport(.timedOut).isTransient)
        #expect(FiresioError.transport(.networkConnectionLost).isTransient)
        #expect(FiresioError.invalidResponse.isTransient)
        #expect(api(500).isTransient)
        #expect(api(503).isTransient)
        #expect(api(429).isTransient)
        #expect(!api(401).isTransient)
        #expect(!api(403).isTransient)
        #expect(!api(409).isTransient)
        #expect(!FiresioError.transport(.cancelled).isTransient)
        #expect(!FiresioError.notAuthenticated.isTransient)
        #expect(!FiresioError.decoding.isTransient)
    }

    @Test("ImmediateBackgroundExecution just runs the operation")
    func immediate() async {
        #expect(await ImmediateBackgroundExecution().perform("test") { 7 } == 7)
        #expect(await SystemBackgroundExecution().perform("test") { 8 } == 8)
    }
}
