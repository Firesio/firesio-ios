import FiresioCore
import Foundation

/// How an account signs in: `anonymous` (App Attest) or `apple` (Sign in with Apple). Open, so a
/// server that adds a kind does not break decoding.
public struct AuthType: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    /// An account made by `POST /auth/anonymous`.
    public static let anonymous = AuthType(rawValue: "anonymous")
    /// An account with a Sign in with Apple identity.
    public static let apple = AuthType(rawValue: "apple")
}

/// The account a session belongs to (`account` of the session answer, ticket 60 section 2.2).
public struct FiresioAccount: Codable, Sendable, Equatable, Hashable {
    /// The server's id of the account (also the `appAccountToken` source for a purchase).
    public var id: String
    public var authType: AuthType
    public var displayName: String?
    /// When the account was made, epoch milliseconds.
    public var createdAt: Int64

    public init(id: String, authType: AuthType, displayName: String? = nil, createdAt: Int64) {
        self.id = id
        self.authType = authType
        self.displayName = displayName
        self.createdAt = createdAt
    }
}

/// A signed-in session: the answer of every sign-in call (`POST /auth/anonymous`, `/auth/refresh`,
/// `/auth/apple`), kept in the `SessionStore` as is.
///
/// Its `description` never shows a token.
public struct FiresioSession: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var account: FiresioAccount
    public var accessToken: String
    /// When `accessToken` stops working, epoch milliseconds.
    public var accessExpiresAt: Int64
    public var refreshToken: String
    /// When `refreshToken` stops working, epoch milliseconds.
    public var refreshExpiresAt: Int64
    /// What the app's server adds through its hooks (`onCreated`, `onLinked`, `me`); `[:]` when absent.
    public var extra: [String: FiresioJSONValue]
    /// Apple's stable user id (`ASAuthorizationAppleIDCredential.user`) of the Apple ID this account
    /// signed in with on this device, so `AuthSession.checkAppleCredential()` can ask Apple whether it
    /// was revoked. Kept in the store with the session, never sent to the server; `nil` before a Sign
    /// in with Apple, or when the credential gave none.
    public var appleUserID: String?

    public init(
        account: FiresioAccount,
        accessToken: String,
        accessExpiresAt: Int64,
        refreshToken: String,
        refreshExpiresAt: Int64,
        extra: [String: FiresioJSONValue] = [:],
        appleUserID: String? = nil
    ) {
        self.account = account
        self.accessToken = accessToken
        self.accessExpiresAt = accessExpiresAt
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
        self.extra = extra
        self.appleUserID = appleUserID
    }

    private enum CodingKeys: String, CodingKey {
        case account, accessToken, accessExpiresAt, refreshToken, refreshExpiresAt, extra, appleUserID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        account = try container.decode(FiresioAccount.self, forKey: .account)
        accessToken = try container.decode(String.self, forKey: .accessToken)
        accessExpiresAt = try container.decode(Int64.self, forKey: .accessExpiresAt)
        refreshToken = try container.decode(String.self, forKey: .refreshToken)
        refreshExpiresAt = try container.decode(Int64.self, forKey: .refreshExpiresAt)
        extra = try container.decodeIfPresent([String: FiresioJSONValue].self, forKey: .extra) ?? [:]
        appleUserID = try container.decodeIfPresent(String.self, forKey: .appleUserID)
    }

    /// Whether the access token is past its expiry, or within `leeway` of it, at `now`.
    public func accessExpired(at now: Date, leeway: TimeInterval = 0) -> Bool {
        Double(accessExpiresAt) <= (now.timeIntervalSince1970 + leeway) * 1000
    }

    /// Whether the refresh token is past its expiry at `now`: the server would refuse it, so it is
    /// not sent (the device clock decides, as it does for the access token).
    public func refreshExpired(at now: Date) -> Bool {
        Double(refreshExpiresAt) <= now.timeIntervalSince1970 * 1000
    }

    public var description: String {
        "FiresioSession(account: \(account.id), authType: \(account.authType), accessExpiresAt: \(accessExpiresAt), refreshExpiresAt: \(refreshExpiresAt))"
    }

    public var debugDescription: String { description }
}

/// What `POST /auth/apple` should do with the Apple ID (ticket 60 section 2.2).
public enum AppleSignInMode: String, Sendable, Codable {
    /// Attach the Apple ID to this session's account; `accountExists` when another account has it.
    case link
    /// Sign in to the account that already has the Apple ID; `noAccount` when none has it.
    case signin
    /// Upgrade this anonymous account in place when the Apple ID is free, switch to the account that
    /// has it otherwise (`switchedFrom`), and make a new Apple account when there is no session.
    case auto
}

/// The answer of `signInWithApple`.
public struct AppleSignInOutcome: Sendable, Equatable {
    /// The session now stored (possibly of another account than before).
    public let session: FiresioSession
    /// The Apple ID was attached to the account that was signed in (`link`, or `auto` in place).
    public let linked: Bool
    /// `auto` moved this phone to the account the Apple ID already had: the id of the account it left,
    /// so the app can deal with what that account still holds on the phone.
    public let switchedFrom: String?

    public init(session: FiresioSession, linked: Bool, switchedFrom: String?) {
        self.session = session
        self.linked = linked
        self.switchedFrom = switchedFrom
    }
}

/// What a Sign in with Apple sheet gives, read off `ASAuthorizationAppleIDCredential` (see
/// `AppleIDCredential(_:)` on iOS) or built by hand in tests.
public struct AppleIDCredential: Sendable, Equatable {
    /// The identity token (a JWT) as text.
    public var identityToken: String
    /// The one-time authorization code, when Apple gave one: sent with the sign-in, the server trades
    /// it for Apple's refresh token and keeps it (encrypted) to revoke the grant at account deletion.
    public var authorizationCode: String?
    /// The person's name as Apple shared it (the first time only), formatted.
    public var displayName: String?
    /// The name in parts, as Apple shared it (the first time only, with the `.fullName` scope).
    public var givenName: String?
    public var familyName: String?
    /// The address Apple shared (the first time only, with the `.email` scope; maybe a private relay).
    public var email: String?
    /// Apple's guess that a real person is signing in (`ASUserDetectionStatus.rawValue`: 0 unsupported,
    /// 1 unknown, 2 likely real).
    public var realUserStatus: Int?
    /// Apple's stable id of this Apple ID for the app's team (`ASAuthorizationAppleIDCredential.user`).
    /// Not sent to the server; `AuthSession` keeps it to ask Apple later whether the person revoked it.
    public var userID: String?

    public init(
        identityToken: String,
        authorizationCode: String? = nil,
        displayName: String? = nil,
        givenName: String? = nil,
        familyName: String? = nil,
        email: String? = nil,
        realUserStatus: Int? = nil,
        userID: String? = nil
    ) {
        self.identityToken = identityToken
        self.authorizationCode = authorizationCode
        self.displayName = displayName
        self.givenName = givenName
        self.familyName = familyName
        self.email = email
        self.realUserStatus = realUserStatus
        self.userID = userID
    }
}

/// Where Sign in with Apple stands for the Apple ID this device signed in with
/// (`ASAuthorizationAppleIDProvider.getCredentialState`).
public enum AppleCredentialState: String, Sendable, Equatable {
    /// Still valid.
    case authorized
    /// The person revoked the app's access in Settings, or signed out of the Apple ID: the app
    /// should treat the person as signed out of Apple (and offer to delete the account if it holds data).
    case revoked
    /// Apple has no such credential (the Apple ID was removed).
    case notFound
    /// The app moved to another team; the id changed.
    case transferred
    /// Apple could not say (offline, a service error): ask again later.
    case unknown

    /// Whether the person ended the link on purpose: `revoked` or `notFound`.
    public var isRevoked: Bool { self == .revoked || self == .notFound }
}

/// What `AuthSession` tells the app, through `AuthSession.events()`.
public enum AuthEvent: Sendable, Equatable {
    /// The signed-in account changed: a new anonymous account, a Sign in with Apple that switched or
    /// upgraded it, or `nil` after logout and account deletion.
    case accountChanged(FiresioAccount?)
    /// The server refused the refresh token: this session is over. Nothing new was made; the app
    /// offers Sign in with Apple (`signin` or `auto`) or `startNewAccount()`.
    case sessionLost
    /// A bootstrap (at launch, or when a call first needed a session) failed; no account was made.
    case bootstrapFailed(AuthError)
}

/// Every way an `AuthSession` call can fail.
public enum AuthError: Error, Sendable, Equatable {
    /// This device cannot use App Attest (the simulator, an old device): no anonymous account can be
    /// made. In a Debug build the app may pass `UnattestedDevelopmentAttestor` against a local server.
    case attestationUnsupported
    /// App Attest itself failed on the device (key generation or attestation).
    case attestationFailed
    /// 401 `attestation_invalid`: the server refused the proof.
    case attestationInvalid
    /// 503 `attestation_unavailable`: the server cannot check proofs right now; try later.
    case attestationUnavailable
    /// 409 `key_taken` on every try with a new key.
    case keyTaken
    /// The session store cannot be read now (the Keychain before the first unlock after a restart,
    /// or a Keychain refusal): a session may be there, so nothing is made in its place. Try again
    /// later (for example on `protectedDataDidBecomeAvailable`).
    case storeUnreadable
    /// The call needs a session and there is none.
    case noSession
    /// The session was refused (refresh token revoked or expired): see `AuthEvent.sessionLost`.
    case sessionLost
    /// 401 `apple_token_invalid`: the identity token was refused (expired, replayed, wrong nonce).
    case appleTokenInvalid
    /// 404 `no_account` (`signin`): no account has this Apple ID.
    case noAccount
    /// 409 `account_exists` (`link`): another account already has this Apple ID.
    case accountExists
    /// 409 `already_linked` (`link`): this account already has another Apple ID.
    case alreadyLinked
    /// 409 `refresh_conflict` twice: another process (an extension, a second launch) rotated the
    /// refresh token a moment ago and its new session has not reached this device's store yet. The
    /// session is NOT lost; try again shortly.
    case refreshConflict
    /// The person cancelled Apple's sheet.
    case appleSignInCancelled
    /// Apple's sheet failed or gave no identity token.
    case appleSignInFailed
    /// Any other failure of the call (transport, server error, update required, account blocked).
    case request(FiresioError)
}
