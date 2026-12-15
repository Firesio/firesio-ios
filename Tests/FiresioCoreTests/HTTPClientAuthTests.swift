import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

/// A server that accepts only `Bearer new` and refuses anything else with a 401.
private func serverAcceptingNewToken() -> FakeServer {
    FakeServer { request in
        if request.header("Authorization") == "Bearer new" {
            return .json(200, #"{"ok":true}"#)
        }
        return .json(401, #"{"code":"unauthorized","requestId":"r"}"#, headers: ["www-authenticate": "Bearer"])
    }
}

private struct OK: Decodable, Sendable { let ok: Bool }

@Suite("FiresioHTTPClient refresh on 401")
struct HTTPClientAuthTests {
    @Test("a 401 refreshes once and retries with the new token")
    func refreshAndRetry() async throws {
        let server = serverAcceptingNewToken()
        let tokens = FakeTokens(current: "old", next: "new")
        let answer = try await server.client(tokens: tokens).send(FiresioRequest(path: "api/v1/me"), decoding: OK.self)
        #expect(answer.ok)
        #expect(await tokens.refreshCount == 1)
        #expect(server.requests.map { $0.header("Authorization") } == ["Bearer old", "Bearer new"])
    }

    @Test("concurrent 401s share one refresh and each retries once")
    func singleFlight() async throws {
        let server = serverAcceptingNewToken()
        let tokens = FakeTokens(current: "old", next: "new", refreshDelay: .milliseconds(200))
        let client = server.client(tokens: tokens)
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for index in 0..<6 {
                group.addTask {
                    let request = FiresioRequest(path: "api/v1/items/\(index)")
                    return (try? await client.send(request, decoding: OK.self).ok) ?? false
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results == Array(repeating: true, count: 6))
        #expect(await tokens.refreshCount == 1)
        #expect(server.requests.count == 12)
        #expect(server.requests.filter { $0.header("Authorization") == "Bearer new" }.count == 6)
    }

    @Test("a request rejected with a token already replaced takes the new one without a second refresh")
    func lateRejectionReusesRefresh() async throws {
        let server = serverAcceptingNewToken()
        let tokens = FakeTokens(current: "old", next: "new")
        let client = server.client(tokens: tokens)
        _ = try await client.send(FiresioRequest(path: "api/v1/a"))
        _ = try await client.send(FiresioRequest(path: "api/v1/b"))
        #expect(await tokens.refreshCount == 1)
    }

    @Test("a failed refresh surfaces the 401 without a retry")
    func refreshFails() async throws {
        let server = serverAcceptingNewToken()
        let tokens = FakeTokens(current: "old", next: nil)
        let error = await failureOf(server.client(tokens: tokens))
        #expect(error?.apiError?.kind == .unauthorized)
        #expect(server.requests.count == 1)
        #expect(await tokens.refreshCount == 1)
    }

    @Test("a 401 after the retry is surfaced, never a second refresh")
    func noLoop() async throws {
        let server = FakeServer { _ in .json(401, #"{"code":"unauthorized","requestId":"r"}"#) }
        let tokens = FakeTokens(current: "old", next: "new")
        let error = await failureOf(server.client(tokens: tokens))
        #expect(error?.apiError?.status == 401)
        #expect(await tokens.refreshCount == 1)
        #expect(server.requests.count == 2)
    }

    @Test("a request that needs a session and has no token is not sent")
    func notAuthenticated() async {
        let server = FakeServer { _ in .json(200, "{}") }
        let error = await failureOf(server.client(tokens: FakeTokens(current: nil, next: nil)))
        #expect(error == .notAuthenticated)
        #expect(server.requests.isEmpty)
    }

    @Test("a public request gets no refresh on 401")
    func publicRequestNoRefresh() async {
        let server = FakeServer { _ in .json(401, #"{"code":"attestation_invalid","requestId":"r"}"#) }
        let tokens = FakeTokens(current: "old", next: "new")
        let client = server.client(tokens: tokens)
        do {
            _ = try await client.send(FiresioRequest(.post, path: "api/v1/auth/anonymous", requiresAuth: false))
            Issue.record("expected a 401")
        } catch {
            #expect(error.apiError?.code == "attestation_invalid")
        }
        #expect(await tokens.refreshCount == 0)
        #expect(server.requests.first?.header("Authorization") == nil)
    }

    private func failureOf(_ client: FiresioHTTPClient) async -> FiresioError? {
        do {
            _ = try await client.send(FiresioRequest(path: "api/v1/me"))
            return nil
        } catch {
            return error
        }
    }
}
