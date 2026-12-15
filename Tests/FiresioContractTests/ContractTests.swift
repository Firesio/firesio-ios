import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

/// Every client decision, by sample name. A sample the server adds with no entry here fails
/// `everySampleHasADecision`, so a new sample forces a decision on the client side.
enum ContractCases {
    static let all: [String: ContractCase] = {
        var all: [String: ContractCase] = [:]
        for group in [errorCases, gateCases, identityCases, billingCases, pushCases, diagnosticsCases, newsCases] {
            all.merge(group) { first, _ in first }
        }
        return all
    }()

    static var count: Int {
        errorCases.count + gateCases.count + identityCases.count + billingCases.count + pushCases.count + diagnosticsCases.count + newsCases.count
    }
}

@Suite("Server samples (contract)")
struct ContractTests {
    @Test("the copied samples are the ones fixtures.lock pins: same files, same SHA-256 (scripts/sync-fixtures.sh)")
    func noDrift() throws {
        let lock = try FixtureLock.read()
        #expect(lock.package == "@firesio/app")
        #expect(!lock.version.isEmpty)
        let paths = FixtureFiles.relativePaths()
        #expect(paths.count > 1)
        #expect(Set(paths) == Set(lock.files.keys), "files added or removed since the lock: run scripts/sync-fixtures.sh")
        for path in paths {
            #expect(try FixtureFiles.sha256(of: path) == lock.files[path], "\(path) changed since the lock: run scripts/sync-fixtures.sh")
        }
    }

    @Test("every sample file follows the format and has exactly one client decision")
    func everySampleHasADecision() throws {
        let files = FixtureFiles.relativePaths().filter { $0.hasSuffix(".json") }
        #expect(Fixtures.all.count == files.count, "a sample file does not follow the format")
        let names = Set(Fixtures.all.map(\.name))
        #expect(ContractCases.count == ContractCases.all.count, "a sample is decided twice")
        let undecided = names.subtracting(ContractCases.all.keys).sorted()
        #expect(undecided.isEmpty, "samples with no client decision: \(undecided)")
        let stale = Set(ContractCases.all.keys).subtracting(names).sorted()
        #expect(stale.isEmpty, "decisions about samples the server no longer has: \(stale)")
    }

    @Test("the client reads the sample's answer, and sends its request", arguments: Fixtures.all)
    func sample(_ fixture: Fixture) async throws {
        let decided = try #require(ContractCases.all[fixture.name], "\(fixture.name) has no client decision")
        #expect((decided.request != nil) == (fixture.request != nil), "\(fixture.name): a request decision must be given exactly when the sample has a request")
        let sent = try await decided.check(fixture)
        if let decision = decided.request {
            expectRequest(sent, fixture, decision)
        }
    }
}
