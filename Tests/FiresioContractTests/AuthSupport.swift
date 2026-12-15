@testable import FiresioAuth
import CryptoKit
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// The account id the identity samples use.
let sampleAccountId = "3f1b6c1e-8a52-4d0e-9a3c-5b1f2a7d9e40"
let farFuture: Int64 = 4_102_444_800_000

/// The session this device holds before a call: the samples' account, signed in as `token-u1`.
func storedSession(refresh: String = "sample_r_before", authType: AuthType = .anonymous) -> FiresioSession {
    FiresioSession(
        account: FiresioAccount(id: sampleAccountId, authType: authType, createdAt: 1_765_800_000_000),
        accessToken: "token-u1",
        accessExpiresAt: farFuture,
        refreshToken: refresh,
        refreshExpiresAt: farFuture
    )
}

/// An App Attest that hands out the key ids `AAAA`, `BBBB`, ... and attests `AAAA` (three zero bytes).
actor ContractAttestor: DeviceAttestor {
    private(set) var keys: [String] = []
    private(set) var hashes: [Data] = []

    var isSupported: Bool { true }

    func generateKey() throws(DeviceAttestationError) -> String {
        let letter = Character(UnicodeScalar(UInt8(65 + keys.count % 26)))
        keys.append(String(repeating: letter, count: 4))
        return keys[keys.count - 1]
    }

    func attestKey(_ keyId: String, clientDataHash: Data) throws(DeviceAttestationError) -> Data {
        hashes.append(clientDataHash)
        return Data([0, 0, 0])
    }
}

func contractAuth(
    _ server: FakeServer,
    version: String = "1.4.0",
    build: String = "142",
    events: FiresioEvents = FiresioEvents(),
    store: InMemorySessionStore = InMemorySessionStore(),
    attestor: ContractAttestor = ContractAttestor(),
    conflictDelay: Duration = .zero
) -> AuthSession {
    AuthSession(
        configuration: server.configuration(version: version, build: build),
        bootstrap: .whenNeeded,
        store: store,
        attestor: attestor,
        options: AuthSession.Options(
            channel: { .appStore },
            refreshConflictDelay: conflictDelay,
            now: { Date(timeIntervalSince1970: 1_765_800_000) }
        ),
        events: events,
        urlSession: server.session
    )
}

/// Runs an `AuthSession` call and returns the `AuthError` it threw (`nil` when it succeeded; any
/// other error is recorded as an issue).
func authFailure<T>(_ call: () async throws -> T, sourceLocation: SourceLocation = #_sourceLocation) async -> AuthError? {
    do {
        _ = try await call()
        return nil
    } catch let error as AuthError {
        return error
    } catch {
        Issue.record("not an AuthError: \(error)", sourceLocation: sourceLocation)
        return nil
    }
}

extension AuthError {
    /// The client's error under `.request`.
    var request: FiresioError? {
        if case .request(let error) = self { return error }
        return nil
    }
}

/// `{"challenge": ..., "expiresAt": ...}` as `POST /auth/challenge` answers.
func challengeAnswer(_ challenge: String) -> FakeResponse {
    .json(200, #"{"challenge":"\#(challenge)","expiresAt":1765800300000}"#)
}

/// Holds a session the client decoded to a session sample's body, field by field.
func expectSession(_ session: FiresioSession?, _ fixture: Fixture, sourceLocation: SourceLocation = #_sourceLocation) {
    guard let session else {
        Issue.record("\(fixture.name): no session", sourceLocation: sourceLocation)
        return
    }
    guard case .object(let account) = fixture.bodyValue("account") else {
        Issue.record("\(fixture.name): no account in the sample", sourceLocation: sourceLocation)
        return
    }
    #expect(session.account.id == account["id"]?.stringValue, sourceLocation: sourceLocation)
    #expect(session.account.authType.rawValue == account["authType"]?.stringValue, sourceLocation: sourceLocation)
    #expect(session.account.displayName == account["displayName"]?.stringValue, sourceLocation: sourceLocation)
    #expect(session.account.createdAt == account["createdAt"]?.intValue.map(Int64.init), sourceLocation: sourceLocation)
    #expect(session.accessToken == fixture.bodyValue("accessToken")?.stringValue, sourceLocation: sourceLocation)
    #expect(session.accessExpiresAt == fixture.bodyValue("accessExpiresAt")?.intValue.map(Int64.init), sourceLocation: sourceLocation)
    #expect(session.refreshToken == fixture.bodyValue("refreshToken")?.stringValue, sourceLocation: sourceLocation)
    #expect(session.refreshExpiresAt == fixture.bodyValue("refreshExpiresAt")?.intValue.map(Int64.init), sourceLocation: sourceLocation)
    if case .object(let extra) = fixture.bodyValue("extra") {
        #expect(session.extra == extra, sourceLocation: sourceLocation)
    }
}

/// The SHA-256 App Attest signs over: of the challenge's UTF-8 bytes.
func clientDataHash(_ challenge: String) -> Data {
    Data(SHA256.hash(data: Data(challenge.utf8)))
}

/// The JSON body of a sent request.
func jsonBody(_ request: RecordedRequest?) -> FiresioJSONValue? {
    guard let request, !request.body.isEmpty else { return nil }
    return try? JSONDecoder().decode(FiresioJSONValue.self, from: request.body)
}

/// Collects an `AuthSession`'s events.
final class AuthEventLog: Sendable {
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

    func events() async -> [AuthEvent] {
        try? await Task.sleep(for: .milliseconds(50))
        return received.withLock { $0 }
    }
}

let sampleCredential = AppleIDCredential(identityToken: "eyJhbGciOiJSUzI1NiJ9.sample.signature")
let sampleNonce = AppleNonce(raw: "raw-nonce-0001")
