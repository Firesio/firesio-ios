import FiresioCore
import Foundation
import os

// MARK: - Bodies and answers of /auth/* (ticket 60 section 2.2)

struct ChallengeAnswer: Decodable, Sendable {
    let challenge: String
    let expiresAt: Int64?
}

struct AnonymousBody: Encodable, Sendable {
    let keyId: String
    let attestation: String
    let challenge: String
    let channel: AppStoreChannel
    let deviceLabel: String?
    let profile: [String: FiresioJSONValue]?
}

struct RefreshBody: Encodable, Sendable {
    let refreshToken: String
}

struct AppleBody: Encodable, Sendable {
    let identityToken: String
    let nonce: String
    let mode: AppleSignInMode
    let displayName: String?
    /// Classifies an Apple account the call makes (`auto` with no session); the server ignores it otherwise.
    let channel: AppStoreChannel?
    /// What Apple's credential gave (`@firesio/app` 6.0 keeps them; a nil one is left out of the JSON).
    let authorizationCode: String?
    let givenName: String?
    let familyName: String?
    let email: String?
    let realUserStatus: Int?
    /// The app's first-launch answers, sent with `auto` only (`@firesio/app` 6.1 hands them to
    /// `onCreated` when the call makes the account); nil is left out of the JSON.
    let profile: [String: FiresioJSONValue]?
}

/// A session answer of `POST /auth/apple`, with `linked` or `switchedFrom` beside it.
struct AppleAnswer: Decodable, Sendable {
    let session: FiresioSession
    let linked: Bool?
    let switchedFrom: String?

    private enum CodingKeys: String, CodingKey {
        case linked, switchedFrom
    }

    init(from decoder: any Decoder) throws {
        session = try FiresioSession(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        linked = try container.decodeIfPresent(Bool.self, forKey: .linked)
        switchedFrom = try container.decodeIfPresent(String.self, forKey: .switchedFrom)
    }
}

struct DeleteBody: Encodable, Sendable {
    let confirm: Bool
    let appleAuthorizationCode: String?
}

struct MeAnswer: Decodable, Sendable {
    let account: FiresioAccount
    let extra: [String: FiresioJSONValue]?
}

extension AuthError {
    /// Reads a failed call: the codes of section 2.2 become their own case, anything else stays the
    /// client's error.
    init(_ error: FiresioError) {
        switch error.apiError?.code {
        case "attestation_invalid": self = .attestationInvalid
        case "attestation_unavailable": self = .attestationUnavailable
        case "key_taken": self = .keyTaken
        case "apple_token_invalid": self = .appleTokenInvalid
        case "no_account": self = .noAccount
        case "account_exists": self = .accountExists
        case "already_linked": self = .alreadyLinked
        case "refresh_conflict": self = .refreshConflict
        default: self = .request(error)
        }
    }

    /// The server refused the bearer token itself (401 `unauthorized`), not something the call sent.
    var isUnauthorized: Bool {
        if case .request(let error) = self, let api = error.apiError {
            return api.status == 401 && api.code == "unauthorized"
        }
        return false
    }
}

// MARK: - Plumbing

/// The token provider of `AuthSession`'s own client: the stored access token as it is, and no
/// automatic refresh (each auth call decides what a 401 means).
final class SessionTokenBridge: TokenProvider {
    private struct Target: Sendable {
        weak var session: AuthSession?
    }

    private let target = OSAllocatedUnfairLock(initialState: Target())

    func attach(_ session: AuthSession) {
        target.withLock { $0.session = session }
    }

    func accessToken() async -> String? {
        let session = target.withLock { $0.session }
        return await session?.storedAccessToken()
    }

    func refreshAccessToken() async -> String? {
        nil
    }
}

/// Sends each event to every current stream (no replay).
final class EventBroadcaster<Event: Sendable>: Sendable {
    private let subscribers = OSAllocatedUnfairLock(initialState: [UUID: AsyncStream<Event>.Continuation]())

    func stream() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock { _ = $0.removeValue(forKey: id) }
        }
        return stream
    }

    func publish(_ event: Event) {
        for subscriber in subscribers.withLock({ Array($0.values) }) {
            subscriber.yield(event)
        }
    }
}
