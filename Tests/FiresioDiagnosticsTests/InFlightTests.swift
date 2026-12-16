import FiresioCore
import FiresioDiagnostics
import FiresioTestSupport
import Foundation
import os
import Testing

/// A provider that makes an account when asked for a token and has none (as `AuthSession` does),
/// and gives only the one there is when asked not to.
private final class AccountMakingProvider: TokenProvider {
    private let state: OSAllocatedUnfairLock<(token: String?, made: Int)>

    init(token: String?) {
        state = OSAllocatedUnfairLock(initialState: (token, 0))
    }

    var accountsMade: Int { state.withLock { $0.made } }

    func accessToken() async -> String? {
        state.withLock { state in
            if state.token == nil {
                state.token = "made"
                state.made += 1
            }
            return state.token
        }
    }

    func accessTokenIfSignedIn() async -> String? {
        state.withLock { $0.token }
    }

    func refreshAccessToken() async -> String? { nil }
}

/// A queue changing while a report is on the wire.
@Suite("DiagnosticsReporter: the queue changes while a send is in flight")
struct InFlightTests {
    private func inFlight(_ scripted: ScriptedServer, capacity: Int = 30, file: URL = temporaryQueue()) -> DiagnosticsReporter {
        reporter(scripted, file: file, capacity: capacity)
    }

    /// Starts a flush and waits until its first request is on the wire.
    private func startFlush(_ reporter: DiagnosticsReporter, _ scripted: ScriptedServer) async throws -> Task<DiagnosticsFlushResult, Never> {
        let flush = Task { await reporter.flush() }
        for _ in 0..<300 where scripted.server.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scripted.server.requests.count == 1)
        return flush
    }

    @Test("clear() while a report is being sent does not trap, and the queue stays empty")
    func clearDuringSend() async throws {
        let scripted = ScriptedServer(FakeResponse(status: 202).delayed(by: 0.3))
        let reporter = inFlight(scripted)
        await reporter.enqueue([report(1), report(2)])
        let flush = try await startFlush(reporter, scripted)

        await reporter.clear()
        #expect(await flush.value == .drained)
        #expect(await reporter.pending.isEmpty)
        #expect(scripted.signatures == ["sig1"])
    }

    @Test("a full queue that evicts the report in flight does not drop a different, unsent one")
    func evictedDuringSend() async throws {
        let scripted = ScriptedServer(FakeResponse(status: 202).delayed(by: 0.3))
        let reporter = inFlight(scripted, capacity: 2)
        await reporter.enqueue([report(1), report(2)])
        let flush = try await startFlush(reporter, scripted)

        await reporter.enqueue([report(3)])
        #expect(await reporter.pending.map(\.signature) == ["sig2", "sig3"])
        #expect(await flush.value == .drained)
        #expect(scripted.signatures == ["sig1", "sig2", "sig3"])
        #expect(await reporter.pending.isEmpty)
    }

    @Test("a failure answered after clear() does not delay the next reports")
    func failureAfterClear() async throws {
        let scripted = ScriptedServer(.json(503, #"{"code":"unavailable","requestId":"r"}"#).delayed(by: 0.3))
        let reporter = inFlight(scripted)
        await reporter.enqueue([report(1)])
        let flush = try await startFlush(reporter, scripted)

        await reporter.clear()
        #expect(await flush.value == .drained)
        #expect(await reporter.nextAttemptAt == nil)
    }

    @Test("a report added while another is in flight is sent after it, once each")
    func addedDuringSend() async throws {
        let scripted = ScriptedServer(FakeResponse(status: 202).delayed(by: 0.2))
        let reporter = inFlight(scripted)
        await reporter.enqueue([report(1)])
        let flush = try await startFlush(reporter, scripted)

        await reporter.enqueue([report(2)])
        #expect(await flush.value == .drained)
        #expect(scripted.signatures == ["sig1", "sig2"])
        #expect(await reporter.pending.isEmpty)
    }

    @Test("a report never makes an account: no session, nothing sent; the one there is is used")
    func neverMakesAnAccount() async throws {
        let scripted = ScriptedServer()
        let provider = AccountMakingProvider(token: nil)
        let reporter = DiagnosticsReporter(
            http: scripted.server.client(tokens: provider),
            fileURL: temporaryQueue(),
            autoRetry: false
        )
        #expect(await reporter.submit([report(1)]) == .waitingForSession)
        #expect(provider.accountsMade == 0)
        #expect(scripted.server.requests.isEmpty)
        #expect(await reporter.pending == [report(1)])

        let signedIn = DiagnosticsReporter(
            http: scripted.server.client(tokens: AccountMakingProvider(token: "tok")),
            fileURL: temporaryQueue(),
            autoRetry: false
        )
        #expect(await signedIn.submit([report(2)]) == .drained)
        #expect(scripted.server.requests.first?.header("Authorization") == "Bearer tok")
    }
}
