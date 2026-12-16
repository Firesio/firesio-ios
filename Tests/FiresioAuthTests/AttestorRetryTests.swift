@testable import FiresioAuth
import Foundation
import os
import Testing

@Suite("App Attest: a service that is unavailable is asked again")
struct AttestorRetryTests {
    private enum Failure: Error { case transient, permanent }

    private func attempts(failing: [Failure], delays: Int = 3) async -> (result: Result<String, any Error>, calls: Int) {
        let queue = OSAllocatedUnfairLock(initialState: failing)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        do {
            let value = try await retryingTransient(
                delays: Array(repeating: .milliseconds(1), count: delays),
                isTransient: { ($0 as? Failure) == .transient }
            ) {
                calls.withLock { $0 += 1 }
                if let next = queue.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw next }
                return "attested"
            }
            return (.success(value), calls.withLock { $0 })
        } catch {
            return (.failure(error), calls.withLock { $0 })
        }
    }

    @Test("transient failures are retried, and the operation that finally works is the result")
    func succeedsAfterRetries() async {
        let outcome = await attempts(failing: [.transient, .transient])
        #expect((try? outcome.result.get()) == "attested")
        #expect(outcome.calls == 3)
    }

    @Test("when the waits run out the last failure is thrown")
    func givesUp() async {
        let outcome = await attempts(failing: Array(repeating: .transient, count: 10))
        #expect(outcome.calls == 4)
        if case .failure(let error) = outcome.result { #expect((error as? Failure) == .transient) } else { Issue.record("expected a failure") }
    }

    @Test("any other failure is thrown at once, without a retry")
    func permanentIsNotRetried() async {
        let outcome = await attempts(failing: [.permanent, .transient])
        #expect(outcome.calls == 1)
        if case .failure(let error) = outcome.result { #expect((error as? Failure) == .permanent) } else { Issue.record("expected a failure") }
    }
}
