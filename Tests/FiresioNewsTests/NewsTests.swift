import FiresioCore
import FiresioNews
import FiresioTestSupport
import Foundation
import os
import SwiftUI
import Testing

let feedJSON = """
{"items":[
  {"id":"n1","title":"Shared trips","body":"Plan a trip together.","link":"https://example.com/news/1","publishedAt":1765800000000},
  {"id":"n2","title":"Faster sync","body":"Sync is twice as fast.","publishedAt":1765700000000},
  {"id":"n3","title":"Tips","body":"Long-press a trip.","link":null,"publishedAt":1765600000000}
]}
"""

func signedIn(_ server: FakeServer) -> FiresioHTTPClient {
    server.client(tokens: FakeTokens(current: "tok", next: nil))
}

/// Holds a request in the fake server until the test opens it.
final class Gate: Sendable {
    private let isOpen = OSAllocatedUnfairLock(initialState: false)

    func open() {
        isOpen.withLock { $0 = true }
    }

    func wait() {
        while !isOpen.withLock({ $0 }) {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}

/// Waits until the store's dismiss reached the server (so the optimistic removal has happened).
func posted(_ server: FakeServer) async throws {
    for _ in 0..<400 where !server.requests.contains(where: { $0.method == "POST" }) {
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("NewsClient")
struct NewsClientTests {
    @Test("GET /api/v1/news decodes items, links and dates")
    func list() async throws {
        let server = FakeServer { _ in .json(200, feedJSON) }
        let items = try await NewsClient(http: signedIn(server)).list()
        #expect(items.map(\.id) == ["n1", "n2", "n3"])
        #expect(items[0].link == URL(string: "https://example.com/news/1"))
        #expect(items[1].link == nil)
        #expect(items[2].link == nil)
        #expect(items[0].publishedAt == Date(timeIntervalSince1970: 1_765_800_000))
        let sent = try #require(server.requests.first)
        #expect(sent.method == "GET")
        #expect(sent.path == "/api/v1/news")
        #expect(sent.header("Authorization") == "Bearer tok")
    }

    @Test("an empty feed and a link that is not a URL")
    func lenient() async throws {
        let server = FakeServer { _ in .json(200, #"{"items":[{"id":"x","title":"t","body":"b","link":"not a url","publishedAt":0}]}"#) }
        let items = try await NewsClient(http: signedIn(server)).list()
        #expect(items.first?.link == nil)
        let empty = FakeServer { _ in .json(200, #"{"items":[]}"#) }
        #expect(try await NewsClient(http: signedIn(empty)).list().isEmpty)
    }

    @Test("POST /api/v1/news/{id}/dismiss with no body; 204 is success")
    func dismiss() async throws {
        let server = FakeServer { _ in FakeResponse(status: 204) }
        try await NewsClient(http: signedIn(server)).dismiss(id: "6f1c2d3e-0000-4000-8000-000000000001")
        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.path == "/api/v1/news/6f1c2d3e-0000-4000-8000-000000000001/dismiss")
        #expect(sent.body.isEmpty)
    }

    @Test("an id that cannot be one path segment is refused before any request")
    func badID() async {
        let server = FakeServer { _ in FakeResponse(status: 204) }
        await #expect(throws: FiresioError.invalidURL) { try await NewsClient(http: signedIn(server)).dismiss(id: "a/b") }
        await #expect(throws: FiresioError.invalidURL) { try await NewsClient(http: signedIn(server)).dismiss(id: "") }
        #expect(server.requests.isEmpty)
    }

    @Test("an error envelope is thrown as the API error")
    func envelope() async {
        let server = FakeServer { _ in .json(401, #"{"code":"unauthorized","requestId":"req_9"}"#) }
        do {
            _ = try await NewsClient(http: signedIn(server)).list()
            Issue.record("expected an error")
        } catch {
            #expect(error.apiError?.kind == .unauthorized)
            #expect(error.apiError?.requestId == "req_9")
        }
    }
}

@Suite("NewsStore")
@MainActor
struct NewsStoreTests {
    @Test("load fills the items; a failed load keeps them and says why")
    func load() async {
        let failing = OSAllocatedUnfairLock(initialState: false)
        let server = FakeServer { _ in
            failing.withLock { $0 } ? .json(503, #"{"code":"unavailable","requestId":"r"}"#) : .json(200, feedJSON)
        }
        let store = NewsStore(http: signedIn(server))
        await store.load()
        #expect(store.items.count == 3)
        #expect(store.failure == nil)
        #expect(!store.isLoading)

        failing.withLock { $0 = true }
        await store.load()
        #expect(store.items.count == 3)
        #expect(store.failure?.apiError?.kind == .unavailable)
    }

    @Test("dismiss removes the item at once and keeps it gone when the server takes it")
    func dismissHolds() async throws {
        let gate = Gate()
        let server = FakeServer { request in
            if request.method == "GET" { return .json(200, feedJSON) }
            gate.wait()
            return FakeResponse(status: 204)
        }
        let store = NewsStore(http: signedIn(server))
        await store.load()
        let item = try #require(store.items.first { $0.id == "n2" })

        let dismissing = Task { await store.dismiss(item) }
        try await posted(server)
        #expect(store.items.map(\.id) == ["n1", "n3"], "removed before the server answered")
        gate.open()
        #expect(await dismissing.value)
        #expect(store.items.map(\.id) == ["n1", "n3"])
        #expect(server.requests.last?.path == "/api/v1/news/n2/dismiss")
    }

    @Test("dismiss puts the item back where it was when the server fails")
    func dismissRollsBack() async throws {
        let gate = Gate()
        let server = FakeServer { request in
            if request.method == "GET" { return .json(200, feedJSON) }
            gate.wait()
            return .json(500, #"{"code":"internal_error","requestId":"r"}"#)
        }
        let store = NewsStore(http: signedIn(server))
        await store.load()
        let item = try #require(store.items.first { $0.id == "n2" })

        let dismissing = Task { await store.dismiss(item) }
        try await posted(server)
        #expect(store.items.map(\.id) == ["n1", "n3"])
        gate.open()
        #expect(await dismissing.value == false)
        #expect(store.items.map(\.id) == ["n1", "n2", "n3"])
        #expect(store.failure?.apiError?.kind == .serverError)
    }

    @Test("an item the server no longer knows (404) stays dismissed")
    func dismissGone() async throws {
        let server = FakeServer { request in
            request.method == "GET" ? .json(200, feedJSON) : .json(404, #"{"code":"not_found","requestId":"r"}"#)
        }
        let store = NewsStore(http: signedIn(server))
        await store.load()
        #expect(await store.dismiss(try #require(store.items.first)))
        #expect(store.items.map(\.id) == ["n2", "n3"])
        #expect(store.failure == nil)
    }

    @Test("a second dismiss of the same item while the first runs sends nothing")
    func dismissTwice() async throws {
        let gate = Gate()
        let server = FakeServer { request in
            if request.method == "GET" { return .json(200, feedJSON) }
            gate.wait()
            return FakeResponse(status: 204)
        }
        let store = NewsStore(http: signedIn(server))
        await store.load()
        let item = try #require(store.items.first)
        let first = Task { await store.dismiss(item) }
        try await posted(server)
        #expect(await store.dismiss(item) == false)
        gate.open()
        #expect(await first.value)
        #expect(server.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test("NewsCard takes any FiresioTheme; its words are localized")
    func card() throws {
        let item = try JSONDecoder().decode(NewsItem.self, from: Data(#"{"id":"n1","title":"T","body":"B","link":"https://example.com","publishedAt":0}"#.utf8))
        _ = NewsCard(item: item, theme: FiresioDefaultTheme(accent: .orange)) {}
        #expect(NewsStrings.text("news.dismiss") == "Dismiss")
        #expect(NewsStrings.text("news.learn_more") == "Learn more")
    }
}
