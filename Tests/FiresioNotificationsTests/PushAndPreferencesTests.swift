import FiresioCore
import FiresioNotifications
import FiresioTestSupport
import Foundation
import os
import SwiftUI
import Testing

@Suite("PushTokenRegistrar")
struct PushTokenRegistrarTests {
    @Test("register PUTs the hex token and environment and reads enabled")
    func register() async throws {
        let server = FakeServer { _ in .json(200, #"{"enabled":true}"#) }
        let registrar = PushTokenRegistrar(http: server.client(tokens: FakeTokens(current: "tok", next: nil)))
        let enabled = try await registrar.register(deviceToken: Data([0x0a, 0xff, 0x01]), environment: .sandbox)
        #expect(enabled)
        #expect(await registrar.enabled == true)
        #expect(await registrar.registeredToken == "0aff01")

        let sent = try #require(server.requests.first)
        #expect(sent.method == "PUT")
        #expect(sent.path == "/api/v1/push/token")
        #expect(sent.header("Authorization") == "Bearer tok")
        #expect(sent.jsonBody?["token"] as? String == "0aff01")
        #expect(sent.jsonBody?["environment"] as? String == "sandbox")
    }

    @Test("the server may answer enabled false (push turned off or no key)")
    func disabled() async throws {
        let server = FakeServer { _ in .json(200, #"{"enabled":false}"#) }
        let registrar = PushTokenRegistrar(http: server.client(tokens: FakeTokens(current: "tok", next: nil)))
        #expect(try await registrar.register(token: "abc", environment: .production) == false)
        #expect(server.requests.first?.jsonBody?["environment"] as? String == "production")
        #expect(await registrar.enabled == false)
    }

    @Test("unregister DELETEs the last token and accepts a 204")
    func unregister() async throws {
        let server = FakeServer { request in
            request.method == "PUT" ? .json(200, #"{"enabled":true}"#) : FakeResponse(status: 204)
        }
        let registrar = PushTokenRegistrar(http: server.client(tokens: FakeTokens(current: "tok", next: nil)))
        try await registrar.register(token: "abc")
        try await registrar.unregister()
        #expect(await registrar.enabled == false)
        #expect(await registrar.registeredToken == nil)

        let sent = try #require(server.requests.last)
        #expect(sent.method == "DELETE")
        #expect(sent.path == "/api/v1/push/token")
        #expect(sent.jsonBody?["token"] as? String == "abc")
        #expect(sent.jsonBody?["environment"] == nil)

        try await registrar.unregister()
        #expect(server.requests.count == 2)
    }

    @Test("an error answer is thrown as the API error")
    func failure() async {
        let server = FakeServer { _ in .json(503, #"{"code":"unavailable","requestId":"r"}"#) }
        let registrar = PushTokenRegistrar(http: server.client(tokens: FakeTokens(current: "tok", next: nil)))
        do {
            try await registrar.register(token: "abc")
            Issue.record("expected an error")
        } catch {
            #expect(error.apiError?.kind == .unavailable)
        }
        #expect(await registrar.enabled == nil)
    }
}

@Suite("FiresioPushPayload")
struct FiresioPushPayloadTests {
    @Test("reads url at the top level, else inside aps")
    func readsURL() {
        #expect(FiresioPushPayload.url(fromUserInfo: ["url": "dropnook://support/t-1", "aps": ["alert": "hi"]])?.absoluteString == "dropnook://support/t-1")
        #expect(FiresioPushPayload.url(fromUserInfo: ["aps": ["alert": "hi", "url": "detaildock://orders/9"]])?.absoluteString == "detaildock://orders/9")
        #expect(FiresioPushPayload.url(fromUserInfo: ["aps": ["alert": "hi"]]) == nil)
        #expect(FiresioPushPayload.url(fromUserInfo: ["url": ""]) == nil)
    }
}

@Suite("NotificationPreferencesClient over FiresioHTTPClient")
struct NotificationPreferencesClientTests {
    private static let resolved = #"{"topics":[{"id":"t","group":"g","channels":["push"],"mandatory":false,"delivery":"remote","values":{"push":true}}],"updatedAt":1}"#

    @Test("GET and PATCH keep their path and body")
    func fetchAndUpdate() async throws {
        let server = FakeServer { _ in .json(200, Self.resolved) }
        let client = NotificationPreferencesClient(config: NotificationPreferencesClientConfig(
            http: server.client(tokens: FakeTokens(current: "tok", next: nil)),
            extraHeaders: { ["X-Device": "d1"] }
        ))
        let fetched = try await client.fetch().get()
        #expect(fetched.topics.first?.id == "t")
        _ = try await client.update([PreferenceUpdateItem(topic: "t", enabled: false)]).get()

        let get = try #require(server.requests.first)
        #expect(get.method == "GET")
        #expect(get.path == "/api/v1/notifications/preferences")
        #expect(get.header("X-Device") == "d1")
        let patch = try #require(server.requests.last)
        #expect(patch.method == "PATCH")
        let updates = try #require(patch.jsonBody?["updates"] as? [[String: Any]])
        #expect(updates.first?["topic"] as? String == "t")
        #expect(updates.first?["channel"] as? String == "push")
        #expect(updates.first?["enabled"] as? Bool == false)
    }

    @Test("maps failures onto the four cases")
    func failures() async {
        let cases: [(Int, NotificationPreferencesFailure)] = [(401, .unauthorized), (403, .unauthorized), (422, .rejected), (500, .unavailable)]
        for (status, expected) in cases {
            let server = FakeServer { _ in .json(status, #"{"code":"x","requestId":"r"}"#) }
            let client = NotificationPreferencesClient(config: NotificationPreferencesClientConfig(
                http: server.client(tokens: FakeTokens(current: "tok", next: nil))
            ))
            #expect(await client.fetch() == .failure(expected))
        }
        let noSession = NotificationPreferencesClient(config: NotificationPreferencesClientConfig(
            http: FakeServer { _ in .json(200, "{}") }.client(tokens: FakeTokens(current: nil, next: nil))
        ))
        #expect(await noSession.fetch() == .failure(.unauthorized))
        #expect(await noSession.update([]) == .failure(.rejected))
    }

    @Test("NotificationTheme takes the app's FiresioTheme")
    func themeFromCore() {
        let base = FiresioDefaultTheme(accent: .orange, onAccent: .black, border: .gray)
        let theme = NotificationTheme(base)
        #expect(theme.accent == .orange)
        #expect(theme.onAccent == .black)
        #expect(theme.border == .gray)
    }
}

/// A logout the test controls: it keeps the hooks and runs them while "the session still works".
private final class FakeLogout: LogoutHooks {
    private let hooks = OSAllocatedUnfairLock(initialState: [@Sendable () async -> Void]())

    func beforeLogout(_ hook: @escaping @Sendable () async -> Void) async {
        hooks.withLock { $0.append(hook) }
    }

    func logout() async {
        for hook in hooks.withLock({ $0 }) { await hook() }
    }
}

/// A provider that has a session until it is told it has none, and makes one when asked for a token.
private final class LoggedInProvider: TokenProvider {
    private let state = OSAllocatedUnfairLock(initialState: (token: String?, made: Int)("tok", 0))

    var accountsMade: Int { state.withLock { $0.made } }
    func logout() { state.withLock { $0.token = nil } }

    func accessToken() async -> String? {
        state.withLock { state in
            if state.token == nil {
                state.token = "new-anonymous"
                state.made += 1
            }
            return state.token
        }
    }

    func accessTokenIfSignedIn() async -> String? { state.withLock { $0.token } }
    func refreshAccessToken() async -> String? { nil }
}

@Suite("PushTokenRegistrar and logout")
struct PushTokenAtLogoutTests {
    private func registrar(_ server: FakeServer, _ provider: LoggedInProvider) -> PushTokenRegistrar {
        PushTokenRegistrar(http: server.client(tokens: provider))
    }

    @Test("the token is removed with the old session, before the logout ends it")
    func removedBeforeLogout() async throws {
        let server = FakeServer { request in request.method == "PUT" ? .json(200, #"{"enabled":true}"#) : FakeResponse(status: 204) }
        let provider = LoggedInProvider()
        let registrar = registrar(server, provider)
        let logout = FakeLogout()
        await registrar.removeTokenAtLogout(of: logout)
        try await registrar.register(token: "abc")

        await logout.logout()
        let delete = try #require(server.requests.last)
        #expect(delete.method == "DELETE")
        #expect(delete.header("Authorization") == "Bearer tok")
        #expect(delete.jsonBody?["token"] as? String == "abc")
        #expect(await registrar.registeredToken == nil)
    }

    @Test("after logout there is nothing to delete with: no account is made to ask, the token stays known")
    func afterLogoutMakesNoAccount() async throws {
        let server = FakeServer { _ in .json(200, #"{"enabled":true}"#) }
        let provider = LoggedInProvider()
        let registrar = registrar(server, provider)
        try await registrar.register(token: "abc")
        provider.logout()

        await #expect(throws: FiresioError.notAuthenticated) { try await registrar.unregister() }
        #expect(provider.accountsMade == 0)
        #expect(server.requests.count == 1)
        #expect(await registrar.registeredToken == "abc")
    }

    @Test("a removal that fails never stops the logout")
    func failureIsQuiet() async throws {
        let server = FakeServer { request in request.method == "PUT" ? .json(200, #"{"enabled":true}"#) : .json(503, #"{"code":"unavailable","requestId":"r"}"#) }
        let registrar = registrar(server, LoggedInProvider())
        let logout = FakeLogout()
        await registrar.removeTokenAtLogout(of: logout)
        try await registrar.register(token: "abc")
        await logout.logout()
        #expect(server.requests.last?.method == "DELETE")
    }
}

@Suite("NotificationPreferencesStore: concurrent toggles")
@MainActor
struct PreferencesConcurrencyTests {
    nonisolated private static func topics(a: Bool, b: Bool) -> String {
        func topic(_ id: String, _ on: Bool) -> String {
            #"{"id":"\#(id)","group":"g","channels":["push"],"mandatory":false,"delivery":"remote","values":{"push":\#(on)}}"#
        }
        return #"{"topics":[\#(topic("a", a)),\#(topic("b", b))],"updatedAt":1}"#
    }

    private func store(_ server: FakeServer) async -> NotificationPreferencesStore {
        let client = NotificationPreferencesClient(config: NotificationPreferencesClientConfig(http: server.client(tokens: FakeTokens(current: "tok", next: nil))))
        let store = NotificationPreferencesStore(client: client)
        await store.load()
        return store
    }

    @Test("a refused switch goes back alone: another one toggled meanwhile keeps its value")
    func rollbackIsOnlyThisSwitch() async throws {
        let server = FakeServer { request in
            if request.method == "GET" { return .json(200, Self.topics(a: true, b: true)) }
            let topic = (request.jsonBody?["updates"] as? [[String: Any]])?.first?["topic"] as? String
            return topic == "a"
                ? .json(500, #"{"code":"internal_error","requestId":"r"}"#).delayed(by: 0.3)
                : .json(200, Self.topics(a: true, b: false))
        }
        let store = await store(server)
        async let refused: Void = store.setEnabled(false, topicId: "a")
        try await Task.sleep(for: .milliseconds(50))
        await store.setEnabled(false, topicId: "b")
        await refused

        #expect(store.isEnabled(topicId: "a") == true)
        #expect(store.isEnabled(topicId: "b") == false)
        #expect(store.errorMessage != nil)
    }

    @Test("an answer to one switch does not undo another that is still on its way")
    func answerKeepsPendingToggle() async throws {
        let server = FakeServer { request in
            if request.method == "GET" { return .json(200, Self.topics(a: true, b: true)) }
            let topic = (request.jsonBody?["updates"] as? [[String: Any]])?.first?["topic"] as? String
            return topic == "a"
                ? .json(200, Self.topics(a: false, b: false)).delayed(by: 0.4)
                : .json(200, Self.topics(a: true, b: false))
        }
        let store = await store(server)
        async let slow: Void = store.setEnabled(false, topicId: "a")
        try await Task.sleep(for: .milliseconds(50))
        await store.setEnabled(false, topicId: "b")
        #expect(store.isEnabled(topicId: "a") == false)
        #expect(store.isEnabled(topicId: "b") == false)
        await slow
        #expect(store.isEnabled(topicId: "a") == false)
        #expect(store.updatingKeys.isEmpty)
    }

    @Test("a single refused switch goes back and says why")
    func singleRefusal() async {
        let server = FakeServer { request in
            request.method == "GET" ? .json(200, Self.topics(a: true, b: true)) : .json(500, #"{"code":"internal_error","requestId":"r"}"#)
        }
        let store = await store(server)
        await store.setEnabled(false, topicId: "a")
        #expect(store.isEnabled(topicId: "a") == true)
        #expect(store.errorMessage != nil)
    }
}
