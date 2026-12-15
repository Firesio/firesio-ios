import FiresioCore
import FiresioDiagnostics
import FiresioTestSupport
import Foundation
import os
import Testing

func report(_ n: Int) -> DiagnosticReport {
    DiagnosticReport(kind: .crash, signature: "sig\(n)", summary: "crash \(n)", osVersion: "iPhone OS 17.2 (21C62)", device: "iPhone15,2")
}

func temporaryQueue() -> URL {
    FileManager.default.temporaryDirectory
        .appending(path: "firesio-diagnostics-\(UUID().uuidString)", directoryHint: .isDirectory)
        .appending(path: "queue.json")
}

/// A server whose answer the test changes between calls.
final class ScriptedServer: Sendable {
    private let answer: OSAllocatedUnfairLock<FakeResponse>
    let server: FakeServer

    init(_ initial: FakeResponse = FakeResponse(status: 202)) {
        let answer = OSAllocatedUnfairLock(initialState: initial)
        self.answer = answer
        server = FakeServer { _ in answer.withLock { $0 } }
    }

    func answer(_ response: FakeResponse) {
        answer.withLock { $0 = response }
    }

    var signatures: [String] { server.requests.compactMap { $0.jsonBody?["signature"] as? String } }
}

final class TestClock: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_765_800_000))
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
    var read: @Sendable () -> Date { { [current] in current.withLock { $0 } } }
}

func reporter(_ scripted: ScriptedServer, file: URL = temporaryQueue(), clock: TestClock = TestClock(), capacity: Int = 30, tokens: String? = "tok") -> DiagnosticsReporter {
    DiagnosticsReporter(
        http: scripted.server.client(tokens: FakeTokens(current: tokens, next: nil)),
        fileURL: file,
        capacity: capacity,
        autoRetry: false,
        now: clock.read
    )
}

@Suite("DiagnosticsReporter")
struct DiagnosticsReporterTests {
    @Test("POSTs each report with the contract's body; 202 drains the queue and removes the file")
    func sends() async throws {
        let scripted = ScriptedServer()
        let file = temporaryQueue()
        let reporter = reporter(scripted, file: file)
        #expect(await reporter.submit([report(1), report(2)]) == .drained)
        #expect(await reporter.pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path()))

        let sent = try #require(scripted.server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.path == "/api/v1/diagnostics")
        #expect(sent.header("Authorization") == "Bearer tok")
        #expect(sent.jsonBody?.keys.sorted() == ["device", "kind", "osVersion", "signature", "summary"])
        #expect(sent.jsonBody?["kind"] as? String == "crash")
        #expect(scripted.signatures == ["sig1", "sig2"])
    }

    @Test("the queue survives a new reporter (the app was killed before sending)")
    func persists() async {
        let scripted = ScriptedServer()
        let file = temporaryQueue()
        await reporter(scripted, file: file).enqueue([report(1), report(2)])
        #expect(FileManager.default.fileExists(atPath: file.path()))

        let next = reporter(scripted, file: file)
        #expect(await next.pending == [report(1), report(2)])
        #expect(await next.flush() == .drained)
        #expect(scripted.signatures == ["sig1", "sig2"])
    }

    @Test("a full queue keeps the newest")
    func capacity() async {
        let reporter = reporter(ScriptedServer(), capacity: 3)
        await reporter.enqueue((1...5).map(report))
        #expect(await reporter.pending.map(\.signature) == ["sig3", "sig4", "sig5"])
    }

    @Test("a failure waits with exponential backoff; a flush before the wait sends nothing")
    func backoff() async {
        let scripted = ScriptedServer(.json(500, #"{"code":"internal_error","requestId":"r"}"#))
        let clock = TestClock()
        let reporter = reporter(scripted, clock: clock)
        let start = clock.now

        #expect(await reporter.submit([report(1)]) == .waiting(until: start.addingTimeInterval(30)))
        #expect(await reporter.flush() == .waiting(until: start.addingTimeInterval(30)))
        #expect(scripted.server.requests.count == 1)

        clock.advance(30)
        #expect(await reporter.flush() == .waiting(until: start.addingTimeInterval(30 + 60)))
        clock.advance(60)
        #expect(await reporter.flush() == .waiting(until: start.addingTimeInterval(30 + 60 + 120)))
        #expect(scripted.server.requests.count == 3)

        scripted.answer(FakeResponse(status: 202))
        clock.advance(120)
        #expect(await reporter.flush() == .drained)
        #expect(await reporter.nextAttemptAt == nil)
        #expect(await reporter.pending.isEmpty)
    }

    @Test("a 429 waits for its retry-after, not the backoff")
    func retryAfter() async {
        let scripted = ScriptedServer(.json(429, #"{"code":"rate_limited","requestId":"r"}"#, headers: ["retry-after": "120"]))
        let clock = TestClock()
        let reporter = reporter(scripted, clock: clock)
        #expect(await reporter.submit([report(1), report(2)]) == .waiting(until: clock.now.addingTimeInterval(120)))
        #expect(await reporter.pending.count == 2)

        clock.advance(119)
        #expect(await reporter.flush() == .waiting(until: clock.now.addingTimeInterval(1)))
        #expect(scripted.server.requests.count == 1)
    }

    @Test("the wait survives a new reporter")
    func waitPersists() async {
        let scripted = ScriptedServer(.json(503, #"{"code":"unavailable","requestId":"r"}"#, headers: ["retry-after": "600"]))
        let file = temporaryQueue()
        let clock = TestClock()
        _ = await reporter(scripted, file: file, clock: clock).submit([report(1)])
        scripted.answer(FakeResponse(status: 202))
        let next = reporter(scripted, file: file, clock: clock)
        #expect(await next.nextAttemptAt == clock.now.addingTimeInterval(600))
        #expect(await next.flush() == .waiting(until: clock.now.addingTimeInterval(600)))
        clock.advance(600)
        #expect(await next.flush() == .drained)
    }

    @Test("a report refused as it is (400, 413) is dropped and the next one is sent")
    func refused() async {
        let scripted = ScriptedServer(.json(400, #"{"code":"invalid_request","requestId":"r"}"#))
        let reporter = reporter(scripted)
        #expect(await reporter.submit([report(1), report(2)]) == .drained)
        #expect(scripted.server.requests.count == 2)
        #expect(await reporter.nextAttemptAt == nil)
    }

    @Test("each report carries its own Idempotency-Key, the same on every send of it, also after a relaunch")
    func idempotencyKey() async throws {
        let scripted = ScriptedServer(.json(503, #"{"code":"unavailable","requestId":"r"}"#, headers: ["retry-after": "1"]))
        let file = temporaryQueue()
        let clock = TestClock()
        _ = await reporter(scripted, file: file, clock: clock).submit([report(1), report(2)])
        clock.advance(1)
        scripted.answer(FakeResponse(status: 202))
        #expect(await reporter(scripted, file: file, clock: clock).flush() == .drained)

        let keys = scripted.server.requests.map { $0.header("Idempotency-Key") }
        #expect(keys.count == 3)
        #expect(keys.allSatisfy { $0?.hasPrefix("diag-") == true })
        #expect(keys[0] == keys[1])
        #expect(keys[1] != keys[2])
        #expect(scripted.signatures == ["sig1", "sig1", "sig2"])
    }

    @Test("409 idempotency_key_reused is a refusal as it is: dropped, the next one is sent")
    func keyReused() async {
        let scripted = ScriptedServer(.json(409, #"{"code":"idempotency_key_reused","requestId":"r"}"#))
        let reporter = reporter(scripted)
        #expect(await reporter.submit([report(1), report(2)]) == .drained)
        #expect(scripted.server.requests.count == 2)
    }

    @Test("without a session nothing is sent, dropped or delayed")
    func noSession() async {
        let scripted = ScriptedServer()
        let reporter = reporter(scripted, tokens: nil)
        #expect(await reporter.submit([report(1)]) == .waitingForSession)
        #expect(await reporter.pending == [report(1)])
        #expect(await reporter.nextAttemptAt == nil)
        #expect(scripted.server.requests.isEmpty)
    }

    @Test("a failed flush tries again by itself when its wait is over")
    func autoRetry() async throws {
        let scripted = ScriptedServer(.json(503, #"{"code":"unavailable","requestId":"r"}"#))
        let reporter = DiagnosticsReporter(
            http: scripted.server.client(tokens: FakeTokens(current: "tok", next: nil)),
            fileURL: temporaryQueue(),
            backoff: DiagnosticsBackoff(base: 0.05, max: 0.05)
        )
        _ = await reporter.submit([report(1)])
        scripted.answer(FakeResponse(status: 202))
        var drained = false
        for _ in 0..<200 where !drained {
            try await Task.sleep(for: .milliseconds(10))
            drained = await reporter.pending.isEmpty
        }
        #expect(drained)
        #expect(scripted.server.requests.count == 2)
    }

    @Test("backoff doubles up to its ceiling")
    func backoffValues() {
        let backoff = DiagnosticsBackoff(base: 30, max: 3600)
        #expect((1...9).map(backoff.delay(afterFailures:)) == [30, 60, 120, 240, 480, 960, 1920, 3600, 3600])
    }

    @Test("clear empties the queue")
    func clear() async {
        let reporter = reporter(ScriptedServer())
        await reporter.enqueue([report(1)])
        await reporter.clear()
        #expect(await reporter.pending.isEmpty)
    }
}
