@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// 409 `refresh_conflict` (ticket 60 §2.2): another process sharing the store (an extension, a
/// second launch) rotated the same refresh token within 30 seconds. The session is NOT lost.
@Suite("AuthSession: 409 refresh_conflict")
struct RefreshConflictTests {
    private static let conflict = apiError(409, "refresh_conflict")

    /// A server whose `/auth/refresh` answers in turn (the last one repeats) and may write to the
    /// store first, as the process that won the race would; every other path checks the bearer.
    private final class Race: Sendable {
        let server: FakeServer
        private let answers: OSAllocatedUnfairLock<[FakeResponse]>

        init(_ answers: [FakeResponse], live: String = "a9", onRefresh: @escaping @Sendable () -> Void = {}) {
            let queue = OSAllocatedUnfairLock(initialState: answers)
            self.answers = queue
            server = FakeServer { request in
                guard request.path == "/api/v1/auth/refresh" else {
                    return request.header("Authorization") == "Bearer \(live)" ? .json(200, #"{"ok":true}"#) : apiError(401, "unauthorized")
                }
                onRefresh()
                return queue.withLock { answers in
                    answers.count > 1 ? answers.removeFirst() : answers[0]
                }
            }
        }

        var refreshTokensSent: [String?] {
            server.requests.filter { $0.path == "/api/v1/auth/refresh" }.map { $0.jsonBody?["refreshToken"] as? String }
        }
    }

    private func auth(_ race: Race, store: InMemorySessionStore, delay: Duration = .zero) -> AuthSession {
        AuthSession(
            configuration: race.server.configuration(),
            bootstrap: .whenNeeded,
            store: store,
            attestor: FakeAttestor(),
            options: AuthSession.Options(channel: { .sandbox }, refreshConflictDelay: delay, now: { Date(timeIntervalSince1970: 1_800_000_000) }),
            events: FiresioEvents(),
            urlSession: race.server.session
        )
    }

    @Test("the winner already stored its pair: it is used as it is, with no second call")
    func storedByTheWinner() async throws {
        let store = InMemorySessionStore(storedSession())
        let winner = storedSession(access: "a9", refresh: "r9")
        let race = Race([Self.conflict]) { try? store.save(winner) }
        let auth = auth(race, store: store)
        let recorder = EventRecorder(auth)

        let fresh = try await auth.refresh()
        #expect(fresh == winner)
        #expect(race.refreshTokensSent == ["r1"])
        #expect(await auth.isSessionLost == false)
        #expect(await recorder.events() == [])
    }

    @Test("the winner stores its pair while this one waits: still no second call")
    func storedDuringTheWait() async throws {
        let store = InMemorySessionStore(storedSession())
        let winner = storedSession(access: "a9", refresh: "r9")
        let race = Race([Self.conflict]) {
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                try? store.save(winner)
            }
        }
        let fresh = try await auth(race, store: store, delay: .milliseconds(300)).refresh()
        #expect(fresh == winner)
        #expect(race.refreshTokensSent == ["r1"])
    }

    @Test("nothing newer stored: the refresh is sent once more and its pair is used")
    func retriedOnce() async throws {
        let store = InMemorySessionStore(storedSession())
        let race = Race([Self.conflict, .json(200, sessionJSON(access: "a2", refresh: "r2"))])
        let fresh = try await auth(race, store: store).refresh()
        #expect(fresh.refreshToken == "r2")
        #expect(store.session?.refreshToken == "r2")
        #expect(race.refreshTokensSent == ["r1", "r1"])
    }

    @Test("a second conflict the store does not explain: refreshConflict, and the session stays, not lost")
    func conflictTwice() async throws {
        let store = InMemorySessionStore(storedSession())
        let race = Race([Self.conflict])
        let auth = auth(race, store: store)
        let recorder = EventRecorder(auth)

        await #expect(throws: AuthError.refreshConflict) { try await auth.refresh() }
        #expect(race.refreshTokensSent == ["r1", "r1"])
        #expect(await auth.isSessionLost == false)
        #expect(await auth.currentSession == storedSession())
        #expect(store.session == storedSession())
        #expect(await recorder.events() == [])
        // The next call may refresh again: nothing was given up.
        #expect(await auth.refreshAccessToken() == nil)
        #expect(race.refreshTokensSent.count == 4)
    }

    @Test("a 401 after the conflict is a lost session, as any 401 on refresh")
    func conflictThenRefused() async throws {
        let store = InMemorySessionStore(storedSession())
        let race = Race([Self.conflict, apiError(401, "unauthorized")])
        let auth = auth(race, store: store)
        let recorder = EventRecorder(auth)
        await #expect(throws: AuthError.sessionLost) { try await auth.refresh() }
        #expect(await auth.isSessionLost)
        #expect(await recorder.events() == [.sessionLost])
    }

    @Test("the app's client: a 401, a refresh that loses the race, the winner's token, the call goes through")
    func throughTheAppClient() async throws {
        let store = InMemorySessionStore(storedSession())
        let winner = storedSession(access: "a9", refresh: "r9")
        let race = Race([Self.conflict], live: "a9") { try? store.save(winner) }
        let auth = auth(race, store: store)
        let app = race.server.client(tokens: auth)

        let answer = try await app.send(FiresioRequest(path: "api/v1/items"), decoding: OK.self)
        #expect(answer.ok)
        #expect(race.server.requests.map(\.path) == ["/api/v1/items", "/api/v1/auth/refresh", "/api/v1/items"])
        #expect(race.server.requests.last?.header("Authorization") == "Bearer a9")
        #expect(await auth.isSessionLost == false)
    }

    @Test("409 refresh_conflict and already_linked read as their own AuthError")
    func codes() {
        #expect(AuthError(.api(FiresioAPIError(status: 409, code: "refresh_conflict"))) == .refreshConflict)
        #expect(AuthError(.api(FiresioAPIError(status: 409, code: "already_linked"))) == .alreadyLinked)
    }
}
