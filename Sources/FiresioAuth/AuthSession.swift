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
/// - `refresh()` rotates both tokens and stores them; concurrent callers share one call, and a
///   process that shares the store (an extension) may have rotated them first: its pair is used.
/// - A refresh token the server refuses ends the session: `AuthEvent.sessionLost`, and no new
///   account is ever made on its own (that would orphan the old one and what it bought). The app
///   offers Sign in with Apple or calls `startNewAccount()`.
public actor AuthSession: TokenProvider, LogoutHooks {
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
        /// Keeps the process alive while a refresh and the store write that follows it run (2.3).
        public var backgroundExecution: any BackgroundExecution
        /// How long the hooks of `beforeLogout(_:)` have in all (2.3).
        public var logoutHookTimeout: Duration
        /// Where Apple's credential state is asked (`SystemAppleCredentialSource`; tests give a fake) (2.3).
        public var appleCredentials: any AppleCredentialSource
        /// After a failed bootstrap that a call started by itself, the wait before the next try: this
        /// many seconds, doubled for each failure in a row, at most `bootstrapRetryMax` (2.3).
        public var bootstrapRetryBase: TimeInterval
        public var bootstrapRetryMax: TimeInterval

        public init(
            apiPrefix: String = "api/v1",
            deviceLabel: String? = nil,
            profile: [String: FiresioJSONValue]? = nil,
            channel: @escaping @Sendable () async -> AppStoreChannel = { await AppStoreChannel.detect() },
            refreshLeeway: TimeInterval = 60,
            keyTakenRetries: Int = 2,
            refreshConflictDelay: Duration = .milliseconds(500),
            now: @escaping @Sendable () -> Date = { Date() },
            backgroundExecution: any BackgroundExecution = SystemBackgroundExecution(),
            logoutHookTimeout: Duration = .seconds(5),
            appleCredentials: any AppleCredentialSource = SystemAppleCredentialSource(),
            bootstrapRetryBase: TimeInterval = 5,
            bootstrapRetryMax: TimeInterval = 300
        ) {
            self.apiPrefix = apiPrefix
            self.deviceLabel = deviceLabel
            self.profile = profile
            self.channel = channel
            self.refreshLeeway = refreshLeeway
            self.keyTakenRetries = keyTakenRetries
            self.refreshConflictDelay = refreshConflictDelay
            self.now = now
            self.backgroundExecution = backgroundExecution
            self.logoutHookTimeout = logoutHookTimeout
            self.appleCredentials = appleCredentials
            self.bootstrapRetryBase = bootstrapRetryBase
            self.bootstrapRetryMax = bootstrapRetryMax
        }
    }

    /// When this session makes its anonymous account.
    public nonisolated let bootstrapMode: Bootstrap

    let http: FiresioHTTPClient
    let options: Options
    let logger: Logger
    let store: any SessionStore
    private let attestor: any DeviceAttestor
    let broadcaster = EventBroadcaster<AuthEvent>()
    let credentialBroadcaster = EventBroadcaster<AppleCredentialState>()

    var session: FiresioSession?
    var loaded = false
    var lost = false
    /// Logout and deletion end the session on purpose: a refusal meanwhile is not "lost".
    private var endingSession = 0
    private var bootstrapTask: Task<Result<FiresioSession, AuthError>, Never>?
    var refreshTask: Task<Result<FiresioSession, AuthError>, Never>?
    var logoutHooks: [@Sendable () async -> Void] = []
    var appleState: AppleCredentialState?
    var revocationTask: Task<Void, Never>?
    private var bootstrapFailures = 0
    private var bootstrapRetryAt: Date?

    /// Whether the store held a session that could not be read, which `start()` or the first call
    /// then ignored (a new account is made in its place when a call needs one). Logged as a fault too.
    public internal(set) var droppedUnreadableSession = false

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

    deinit {
        revocationTask?.cancel()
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
        observeAppleRevocations()
        await checkAppleCredential()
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
    /// A bootstrap that a call started and that failed is not tried again at once: the next calls
    /// answer `nil` until its wait is over (`Options.bootstrapRetryBase`).
    public func accessToken() async -> String? {
        if session == nil, let retryAt = bootstrapRetryAt, options.now() < retryAt { return nil }
        guard let current = try? await ensureSession(profile: options.profile) else { return nil }
        return await freshAccessToken(of: current)
    }

    /// The access token of the session there is, refreshed first when it is about to expire, and
    /// never making an account: `nil` when there is none or it is lost.
    public func accessTokenIfSignedIn() async -> String? {
        try? loadIfNeeded()
        adoptNewerStoredSession()
        guard let current = session, !lost else { return nil }
        return await freshAccessToken(of: current)
    }

    private func freshAccessToken(of current: FiresioSession) async -> String? {
        guard current.accessExpired(at: options.now(), leeway: options.refreshLeeway) else { return current.accessToken }
        if let fresh = try? await refresh() { return fresh.accessToken }
        if lost { return nil }
        return current.accessToken
    }

    /// A rotated access token after a 401, or `nil` when the session cannot be refreshed.
    public func refreshAccessToken() async -> String? {
        try? await refresh().accessToken
    }

    /// The token after the server refused `rejected`: the session's current one when it already
    /// moved on (another request refreshed, or another process rotated it), else a refresh. A refresh
    /// that fails for a reason that passes (offline, a server error) is `.transient`, so the caller
    /// is not told "401" about a session that is not lost.
    public func refreshToken(replacing rejected: String) async -> TokenRefreshResult {
        do throws(AuthError) {
            return .refreshed(try await refresh(replacing: rejected).accessToken)
        } catch {
            return error.tokenRefreshResult
        }
    }

    /// The access token as stored, without a bootstrap or a refresh (the auth calls' own client).
    func storedAccessToken() -> String? {
        lost ? nil : session?.accessToken
    }

    /// Registers `hook` to run when `logout()` is called, while the session still works and before
    /// it asks the server to end it (the push token is removed here, with the OLD session).
    public func beforeLogout(_ hook: @escaping @Sendable () async -> Void) {
        logoutHooks.append(hook)
    }

    // MARK: - Bootstrap

    private func ensureSession(profile: [String: FiresioJSONValue]?) async throws(AuthError) -> FiresioSession {
        try loadIfNeeded()
        adoptNewerStoredSession()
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
            bootstrapFailures = 0
            bootstrapRetryAt = nil
            adopt(made)
        case .failure(let error):
            logger.error("No anonymous account was made: \(String(describing: error), privacy: .public)")
            // A device that cannot attest costs no request to ask again; every other failure
            // (a challenge, a key, an attestation, the account call) does, so it is not repeated at once.
            if error != .attestationUnsupported {
                bootstrapFailures += 1
                let wait = min(options.bootstrapRetryMax, options.bootstrapRetryBase * pow(2, Double(min(bootstrapFailures - 1, 20))))
                bootstrapRetryAt = options.now().addingTimeInterval(wait)
            }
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

    /// Makes `next` the session: in memory at once, then in the store (`persist`: not when it came
    /// from the store). A store that refuses only costs the next launch its session; this run keeps
    /// it, so it never makes a second account. A session that was lost and is replaced says so.
    func adopt(_ next: FiresioSession, persist: Bool = true) {
        let previous = session?.account
        let wasLost = lost
        session = next
        loaded = true
        lost = false
        if persist {
            do {
                try store.save(next)
            } catch {
                logger.error("The session could not be stored: \(String(describing: error), privacy: .public)")
            }
        }
        if previous != next.account {
            appleState = nil
        }
        if previous != next.account || wasLost {
            broadcaster.publish(.accountChanged(next.account))
        }
    }

    /// Forgets the session (logout, deletion).
    func forget() {
        let had = session != nil
        session = nil
        lost = false
        loaded = true
        appleState = nil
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
            logger.fault("The stored session is unreadable data: it is dropped, and the next call that needs a session makes a NEW account (droppedUnreadableSession)")
            droppedUnreadableSession = true
            session = nil
            loaded = true
        } catch {
            throw .storeUnreadable
        }
    }

    /// The `beforeLogout(_:)` hooks, one after another, within `Options.logoutHookTimeout` in all.
    func runLogoutHooks() async {
        let hooks = logoutHooks
        guard !hooks.isEmpty else { return }
        let timeout = options.logoutHookTimeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for hook in hooks { await hook() } }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    func beginEnding() { endingSession += 1 }
    func endEnding() { endingSession -= 1 }
    var isEnding: Bool { endingSession > 0 }
    var hasLiveSession: Bool { session != nil && !lost }

    /// Refreshes first when the stored access token is about to expire.
    func freshenIfExpiring() async throws(AuthError) {
        guard let session, session.accessExpired(at: options.now(), leeway: options.refreshLeeway) else { return }
        try await refresh()
    }

    /// Sends a call that carries the bearer token; a 401 `unauthorized` refreshes once (unless the
    /// session already moved on from the token that was refused) and sends it again.
    func sendAuthorized(_ request: FiresioRequest) async throws(AuthError) -> FiresioResponse {
        let sent = session?.accessToken
        do throws(AuthError) {
            return try await send(request)
        } catch where error.isUnauthorized {
            try await refresh(replacing: sent)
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
