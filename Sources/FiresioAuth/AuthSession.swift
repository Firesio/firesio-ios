import CryptoKit
import FiresioCore
import Foundation
import os

/// This device's session with the app's server (`/api/v1/auth/*`, ticket 60 section 2.2), and the
/// `TokenProvider` of the app's `FiresioHTTPClient`.
///
/// - The session lives in a `SessionStore` (`KeychainSessionStore` in the app) and in memory.
/// - With no session, the first call that needs one (or `start()` with `.atLaunch`) makes an
///   anonymous account: a server challenge, a NEW App Attest key attested over it, then
///   `POST /auth/anonymous`. One bootstrap runs at a time and every caller shares it. A device that
///   cannot attest gets `AuthError.attestationUnsupported`, never an unattested account.
/// - `refresh()` rotates both tokens and stores them; concurrent callers share one call.
/// - A refresh token the server refuses ends the session: `AuthEvent.sessionLost`, and no new
///   account is ever made on its own (that would orphan the old one and what it bought). The app
///   offers Sign in with Apple or calls `startNewAccount()`.
public actor AuthSession: TokenProvider {
    /// When the anonymous account is made.
    public enum Bootstrap: Sendable, Equatable {
        /// At `start()`, and later when a call needs a session and there is none.
        case atLaunch
        /// Only when a call first needs a session: an app that works without the server makes no
        /// account for a person who never uses it.
        case whenNeeded
    }

    /// What an app may change; every field has a default.
    public struct Options: Sendable {
        /// The path the API is mounted under.
        public var apiPrefix: String
        /// Sent as `deviceLabel` when an anonymous account is made.
        public var deviceLabel: String?
        /// Sent as `profile` when an anonymous account is made (the server's `onCreated` reads it).
        public var profile: [String: FiresioJSONValue]?
        /// The build's channel, asked once per bootstrap.
        public var channel: @Sendable () async -> AppStoreChannel
        /// How long before its expiry an access token is refreshed instead of sent.
        public var refreshLeeway: TimeInterval
        /// How many times a `key_taken` answer is retried with a new key and challenge.
        public var keyTakenRetries: Int
        /// After a 409 `refresh_conflict` that the store does not explain yet, how long to wait for
        /// the other process to store its new session before the one retry.
        public var refreshConflictDelay: Duration
        /// The clock (tests).
        public var now: @Sendable () -> Date

        public init(
            apiPrefix: String = "api/v1",
            deviceLabel: String? = nil,
            profile: [String: FiresioJSONValue]? = nil,
            channel: @escaping @Sendable () async -> AppStoreChannel = { await AppStoreChannel.detect() },
            refreshLeeway: TimeInterval = 60,
            keyTakenRetries: Int = 2,
            refreshConflictDelay: Duration = .milliseconds(500),
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.apiPrefix = apiPrefix
            self.deviceLabel = deviceLabel
            self.profile = profile
            self.channel = channel
            self.refreshLeeway = refreshLeeway
            self.keyTakenRetries = keyTakenRetries
            self.refreshConflictDelay = refreshConflictDelay
            self.now = now
        }
    }

    /// When this session makes its anonymous account.
    public nonisolated let bootstrapMode: Bootstrap

    let http: FiresioHTTPClient
    let options: Options
    let logger: Logger
    private let store: any SessionStore
    private let attestor: any DeviceAttestor
    private let broadcaster = EventBroadcaster<AuthEvent>()

    private var session: FiresioSession?
    private var loaded = false
    private var lost = false
    /// Logout and deletion end the session on purpose: a refusal meanwhile is not "lost".
    private var endingSession = 0
    private var bootstrapTask: Task<Result<FiresioSession, AuthError>, Never>?
    private var refreshTask: Task<Result<FiresioSession, AuthError>, Never>?

    /// - Parameters:
    ///   - configuration: the server and build (the same one as the app's client).
    ///   - bootstrap: when the anonymous account is made.
    ///   - store: where the session is kept (`KeychainSessionStore(service:accessGroup:)`).
    ///   - attestor: App Attest (`AppAttestDeviceAttestor()`), faked in tests.
    ///   - options: paths, the channel, the bootstrap's `deviceLabel` and `profile`, the clock.
    ///   - events: where 426 and `account_blocked` answers of the auth calls are published.
    ///   - urlSession: the URL session (tests pass a fake server's).
    public init(
        configuration: FiresioConfiguration,
        bootstrap: Bootstrap,
        store: any SessionStore,
        attestor: any DeviceAttestor,
        options: Options = Options(),
        events: FiresioEvents = .shared,
        urlSession: URLSession = .shared,
        logger: Logger = FiresioLog.logger(category: "auth")
    ) {
        let bridge = SessionTokenBridge()
        bootstrapMode = bootstrap
        self.store = store
        self.attestor = attestor
        self.options = options
        self.logger = logger
        http = FiresioHTTPClient(configuration: configuration, tokenProvider: bridge, events: events, session: urlSession, logger: logger)
        bridge.attach(self)
    }

    /// A new stream of what happens to the session from now on (no replay; read `currentAccount`).
    public nonisolated func events() -> AsyncStream<AuthEvent> {
        broadcaster.stream()
    }

    // MARK: - State

    /// The account of the stored session, also while it is lost; `nil` signed out or unreadable.
    public var currentAccount: FiresioAccount? {
        try? loadIfNeeded()
        return session?.account
    }

    /// The stored session (tokens included: never log it whole, its `description` hides them).
    public var currentSession: FiresioSession? {
        try? loadIfNeeded()
        return session
    }

    /// Whether the server refused this session's refresh token (see `AuthEvent.sessionLost`).
    public var isSessionLost: Bool { lost }

    /// Loads the stored session and, with `.atLaunch`, makes the anonymous account when there is
    /// none. Failures are published as `AuthEvent.bootstrapFailed`; it never throws.
    @discardableResult
    public func start() async -> FiresioAccount? {
        do {
            try loadIfNeeded()
        } catch {
            broadcaster.publish(.bootstrapFailed(error))
            return nil
        }
        if session == nil, bootstrapMode == .atLaunch {
            _ = try? await runBootstrap(profile: options.profile)
        }
        return session?.account
    }

    /// The session, making the anonymous account first when there is none.
    /// - Parameter profile: sent as `profile` if an account is made now (default: `options.profile`).
    @discardableResult
    public func bootstrap(profile: [String: FiresioJSONValue]? = nil) async throws(AuthError) -> FiresioSession {
        try await ensureSession(profile: profile ?? options.profile)
    }

    /// Leaves the stored session (a lost one, or one the person chose to abandon) and makes a new
    /// anonymous account. Only the app calls it, after asking the person: the old account cannot be
    /// reached from this device again unless it has an Apple ID. The old session stays if this fails.
    @discardableResult
    public func startNewAccount(profile: [String: FiresioJSONValue]? = nil) async throws(AuthError) -> FiresioSession {
        try loadIfNeeded()
        return try await runBootstrap(profile: profile ?? options.profile)
    }

    // MARK: - TokenProvider

    /// The access token, refreshed first when it is about to expire; makes the anonymous account
    /// when there is no session. `nil` when there is none and none could be made, or it is lost.
    public func accessToken() async -> String? {
        guard let current = try? await ensureSession(profile: options.profile) else { return nil }
        if current.accessExpired(at: options.now(), leeway: options.refreshLeeway) {
            if let fresh = try? await refresh() { return fresh.accessToken }
            if lost { return nil }
        }
        return current.accessToken
    }

    /// A rotated access token after a 401, or `nil` when the session cannot be refreshed.
    public func refreshAccessToken() async -> String? {
        try? await refresh().accessToken
    }

    /// The access token as stored, without a bootstrap or a refresh (the auth calls' own client).
    func storedAccessToken() -> String? {
        lost ? nil : session?.accessToken
    }

    // MARK: - Refresh

    /// Rotates the session (`POST /auth/refresh`) and stores both new tokens. Concurrent calls share
    /// one request. A refusal (401) marks the session lost and publishes `sessionLost`.
    ///
    /// A 409 `refresh_conflict` means another process sharing the store (an extension, a second
    /// launch) rotated the same refresh token within the server's 30 seconds: the session is NOT
    /// lost. The session is read again from the store and, when its refresh token changed, used as it
    /// is (no call); otherwise the refresh is sent once more. A second conflict that the store still
    /// does not explain fails with `AuthError.refreshConflict`, and the session stays.
    @discardableResult
    public func refresh() async throws(AuthError) -> FiresioSession {
        let task: Task<Result<FiresioSession, AuthError>, Never>
        if let refreshTask {
            task = refreshTask
        } else {
            task = Task { await self.performRefresh() }
            refreshTask = task
        }
        let result = await task.value
        if refreshTask == task { refreshTask = nil }
        return try result.get()
    }

    private func performRefresh() async -> Result<FiresioSession, AuthError> {
        do {
            try loadIfNeeded()
        } catch {
            return .failure(error)
        }
        guard let current = session else { return .failure(.noSession) }
        if lost { return .failure(.sessionLost) }
        let first = await rotate(current)
        guard case .failure(.refreshConflict) = first else { return first }
        logger.notice("refresh_conflict: another process rotated the session; reading the store again")
        if let stored = adoptStoredRotation(of: current) { return .success(stored) }
        if options.refreshConflictDelay > .zero {
            try? await Task.sleep(for: options.refreshConflictDelay)
            if let stored = adoptStoredRotation(of: current) { return .success(stored) }
        }
        let second = await rotate(current)
        guard case .failure(.refreshConflict) = second else { return second }
        if let stored = adoptStoredRotation(of: current) { return .success(stored) }
        logger.notice("refresh_conflict again; the session is kept and the refresh fails for now")
        return second
    }

    /// One `POST /auth/refresh` with `current`'s refresh token; a 401 marks the session lost.
    private func rotate(_ current: FiresioSession) async -> Result<FiresioSession, AuthError> {
        let fresh: FiresioSession
        do throws(FiresioError) {
            let request = try FiresioRequest.json(.post, path: path("auth/refresh"), body: RefreshBody(refreshToken: current.refreshToken), requiresAuth: false)
            fresh = try await http.send(request, decoding: FiresioSession.self)
        } catch {
            if error.apiError?.status == 401 {
                markLost()
                return .failure(.sessionLost)
            }
            return .failure(AuthError(error))
        }
        guard session?.refreshToken == current.refreshToken else { return .failure(.noSession) }
        guard fresh.account.id == current.account.id else {
            logger.error("Refresh answered another account; the session is kept as it was")
            return .failure(.request(.invalidResponse))
        }
        adopt(fresh)
        return .success(fresh)
    }

    /// The session another process stored after rotating `current` (same account, another refresh
    /// token), made this one's; `nil` when the store holds nothing newer or this one moved on.
    private func adoptStoredRotation(of current: FiresioSession) -> FiresioSession? {
        guard session?.refreshToken == current.refreshToken,
              let stored = try? store.load(),
              stored.account.id == current.account.id,
              stored.refreshToken != current.refreshToken else { return nil }
        adopt(stored)
        return stored
    }

    private func markLost() {
        lost = true
        if endingSession == 0 {
            logger.notice("The server refused the refresh token; the session is lost")
            broadcaster.publish(.sessionLost)
        }
    }

    // MARK: - Bootstrap

    private func ensureSession(profile: [String: FiresioJSONValue]?) async throws(AuthError) -> FiresioSession {
        try loadIfNeeded()
        if let session {
            if lost { throw .sessionLost }
            return session
        }
        return try await runBootstrap(profile: profile)
    }

    private func runBootstrap(profile: [String: FiresioJSONValue]?) async throws(AuthError) -> FiresioSession {
        let task: Task<Result<FiresioSession, AuthError>, Never>
        if let bootstrapTask {
            task = bootstrapTask
        } else {
            task = Task { await self.makeAnonymousAccount(profile: profile) }
            bootstrapTask = task
        }
        let result = await task.value
        if bootstrapTask == task { bootstrapTask = nil }
        return try result.get()
    }

    private func makeAnonymousAccount(profile: [String: FiresioJSONValue]?) async -> Result<FiresioSession, AuthError> {
        let result = await attemptAnonymousAccount(profile: profile)
        switch result {
        case .success(let made):
            adopt(made)
        case .failure(let error):
            logger.error("No anonymous account was made: \(String(describing: error), privacy: .public)")
            broadcaster.publish(.bootstrapFailed(error))
        }
        return result
    }

    private func attemptAnonymousAccount(profile: [String: FiresioJSONValue]?) async -> Result<FiresioSession, AuthError> {
        guard await attestor.isSupported else { return .failure(.attestationUnsupported) }
        let channel = await options.channel()
        var attempt = 0
        while true {
            do throws(AuthError) {
                return .success(try await anonymousAccount(channel: channel, profile: profile))
            } catch {
                guard error == .keyTaken, attempt < options.keyTakenRetries else { return .failure(error) }
                attempt += 1
                logger.notice("key_taken: trying again with a new key")
            }
        }
    }

    /// One try: a new challenge, a new key attested over it, the account.
    private func anonymousAccount(channel: AppStoreChannel, profile: [String: FiresioJSONValue]?) async throws(AuthError) -> FiresioSession {
        let challenge = try await call(FiresioRequest(.post, path: path("auth/challenge"), requiresAuth: false), decoding: ChallengeAnswer.self)
        let keyId: String
        let attestation: Data
        do throws(DeviceAttestationError) {
            keyId = try await attestor.generateKey()
            let hash = Data(SHA256.hash(data: Data(challenge.challenge.utf8)))
            attestation = try await attestor.attestKey(keyId, clientDataHash: hash)
        } catch {
            throw error == .unsupported ? .attestationUnsupported : .attestationFailed
        }
        let body = AnonymousBody(
            keyId: keyId,
            attestation: attestation.base64EncodedString(),
            challenge: challenge.challenge,
            channel: channel,
            deviceLabel: options.deviceLabel,
            profile: profile
        )
        let request = try encoded(.post, "auth/anonymous", body, requiresAuth: false)
        return try await call(request, decoding: FiresioSession.self)
    }

    // MARK: - Shared steps

    /// Makes `next` the session: in memory at once, then in the store. A store that refuses only
    /// costs the next launch its session; this run keeps it, so it never makes a second account.
    func adopt(_ next: FiresioSession) {
        let previous = session?.account
        session = next
        loaded = true
        lost = false
        do {
            try store.save(next)
        } catch {
            logger.error("The session could not be stored: \(String(describing: error), privacy: .public)")
        }
        if previous != next.account {
            broadcaster.publish(.accountChanged(next.account))
        }
    }

    /// Forgets the session (logout, deletion).
    func forget() {
        let had = session != nil
        session = nil
        lost = false
        loaded = true
        do {
            try store.clear()
        } catch {
            logger.error("The stored session could not be removed: \(String(describing: error), privacy: .public)")
        }
        if had { broadcaster.publish(.accountChanged(nil)) }
    }

    func loadIfNeeded() throws(AuthError) {
        guard !loaded else { return }
        do {
            session = try store.load()
            loaded = true
        } catch .corrupt {
            logger.error("The stored session is unreadable data; it is ignored")
            session = nil
            loaded = true
        } catch {
            throw .storeUnreadable
        }
    }

    func beginEnding() { endingSession += 1 }
    func endEnding() { endingSession -= 1 }
    var hasLiveSession: Bool { session != nil && !lost }

    /// Refreshes first when the stored access token is about to expire.
    func freshenIfExpiring() async throws(AuthError) {
        guard let session, session.accessExpired(at: options.now(), leeway: options.refreshLeeway) else { return }
        try await refresh()
    }

    /// Sends a call that carries the bearer token; a 401 `unauthorized` refreshes once and sends it again.
    func sendAuthorized(_ request: FiresioRequest) async throws(AuthError) -> FiresioResponse {
        do throws(AuthError) {
            return try await send(request)
        } catch where error.isUnauthorized {
            try await refresh()
            return try await send(request)
        }
    }

    func send(_ request: FiresioRequest) async throws(AuthError) -> FiresioResponse {
        do throws(FiresioError) {
            return try await http.send(request)
        } catch {
            throw AuthError(error)
        }
    }

    func call<T: Decodable & Sendable>(_ request: FiresioRequest, decoding type: T.Type) async throws(AuthError) -> T {
        do throws(FiresioError) {
            return try await http.send(request, decoding: type)
        } catch {
            throw AuthError(error)
        }
    }

    func encoded(_ method: FiresioHTTPMethod, _ relative: String, _ body: some Encodable, requiresAuth: Bool) throws(AuthError) -> FiresioRequest {
        do throws(FiresioError) {
            return try FiresioRequest.json(method, path: path(relative), body: body, requiresAuth: requiresAuth)
        } catch {
            throw .request(error)
        }
    }

    func path(_ relative: String) -> String {
        let prefix = options.apiPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return prefix.isEmpty ? relative : "\(prefix)/\(relative)"
    }
}
