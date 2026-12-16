import FiresioCore
import Foundation

extension AuthSession {
    /// Rotates the session (`POST /auth/refresh`) and stores both new tokens. Concurrent calls share
    /// one request. A refusal (401) marks the session lost and publishes `sessionLost`.
    ///
    /// Another process sharing the store (an extension, a widget) may have rotated the tokens since
    /// this one read them: the stored pair is used as it is when it belongs to the same account and
    /// its access token is still good (no call), and is rotated from when it is not. Sending the
    /// old refresh token after the other process rotated it would look like theft to the server.
    ///
    /// A 409 `refresh_conflict` means another process rotated the same refresh token within the
    /// server's 30 seconds: the session is NOT lost. The session is read again from the store and,
    /// when its refresh token changed, used as it is (no call); otherwise the refresh is sent once
    /// more. A second conflict that the store still does not explain fails with
    /// `AuthError.refreshConflict`, and the session stays.
    ///
    /// The refresh and the store write that follows it run inside `Options.backgroundExecution`, so
    /// a person leaving the app does not cut them in two (a new pair the server made and the app
    /// never saw is a lost session once the 30 seconds are over).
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

    /// `refresh()` unless the session already moved on from `rejected` (the token the server just
    /// refused): then the session as it is, so a request that lost the race does not rotate again.
    @discardableResult
    func refresh(replacing rejected: String?) async throws(AuthError) -> FiresioSession {
        try loadIfNeeded()
        adoptNewerStoredSession()
        if let rejected, let current = session, !lost, current.accessToken != rejected,
           !current.accessExpired(at: options.now()) {
            return current
        }
        return try await refresh()
    }

    /// What another process sharing the store saved after rotating this session, made this one's:
    /// the same account with another refresh token and an access token that expires no earlier (so
    /// an older pair left in the store by a refused write never replaces a newer one in memory).
    /// Nothing is written back. A session that was lost and is replaced this way is not lost.
    @discardableResult
    func adoptNewerStoredSession() -> Bool {
        guard loaded, let current = session, let stored = try? store.load(),
              stored.account.id == current.account.id,
              stored.refreshToken != current.refreshToken,
              stored.accessExpiresAt >= current.accessExpiresAt else { return false }
        logger.notice("Another process rotated the session; its tokens are used")
        adopt(stored, persist: false)
        return true
    }

    private func performRefresh() async -> Result<FiresioSession, AuthError> {
        do {
            try loadIfNeeded()
        } catch {
            return .failure(error)
        }
        guard session != nil else { return .failure(.noSession) }
        if adoptNewerStoredSession(), let adopted = session,
           !adopted.accessExpired(at: options.now(), leeway: options.refreshLeeway) {
            return .success(adopted)
        }
        guard let current = session else { return .failure(.noSession) }
        if lost { return .failure(.sessionLost) }
        return await options.backgroundExecution.perform("firesio.session.refresh") {
            await self.rotateHandlingConflict(current)
        }
    }

    private func rotateHandlingConflict(_ current: FiresioSession) async -> Result<FiresioSession, AuthError> {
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

    /// One `POST /auth/refresh` with `current`'s refresh token. A 401 (or a refresh token already
    /// past its expiry, which is not sent) marks the session lost, unless it moved on meanwhile.
    private func rotate(_ current: FiresioSession) async -> Result<FiresioSession, AuthError> {
        if current.refreshExpired(at: options.now()) {
            logger.notice("The refresh token is past its expiry; it is not sent")
            return refused(current)
        }
        let fresh: FiresioSession
        do throws(FiresioError) {
            fresh = try await sendRefresh(current)
        } catch {
            if error.apiError?.status == 401 { return refused(current) }
            return .failure(AuthError(error))
        }
        guard session?.refreshToken == current.refreshToken else { return movedOn() }
        guard fresh.account.id == current.account.id else {
            logger.error("Refresh answered another account; the session is kept as it was")
            return .failure(.request(.invalidResponse))
        }
        var kept = fresh
        kept.appleUserID = current.appleUserID
        adopt(kept)
        return .success(kept)
    }

    /// The request, sent a second time at once when its answer may have been lost on the way (the
    /// connection dropped, a timeout): the server may have rotated the token already. A server that
    /// repeats its answer for the same refresh token within its grace (`@firesio/app` 6.2) gives the
    /// same pair back; an older one answers 409, which the conflict path above reads.
    private func sendRefresh(_ current: FiresioSession) async throws(FiresioError) -> FiresioSession {
        let request = try FiresioRequest.json(.post, path: path("auth/refresh"), body: RefreshBody(refreshToken: current.refreshToken), requiresAuth: false)
        do throws(FiresioError) {
            return try await http.send(request, decoding: FiresioSession.self)
        } catch where error.mayHaveLostItsAnswer {
            logger.notice("The refresh may have been made without its answer reaching this device; asking again")
            return try await http.send(request, decoding: FiresioSession.self)
        }
    }

    private func refused(_ current: FiresioSession) -> Result<FiresioSession, AuthError> {
        guard let now = session else { return .failure(.noSession) }
        guard now.refreshToken == current.refreshToken else { return .success(now) }
        markLost()
        return .failure(.sessionLost)
    }

    /// The session replaced `current` while the call was in flight (a Sign in with Apple, another
    /// refresh): it is the answer, and `current`'s outcome says nothing about it.
    private func movedOn() -> Result<FiresioSession, AuthError> {
        session.map { .success($0) } ?? .failure(.noSession)
    }

    /// The session another process stored after rotating `current` (same account, another refresh
    /// token), made this one's; `nil` when the store holds nothing newer or this one moved on.
    private func adoptStoredRotation(of current: FiresioSession) -> FiresioSession? {
        guard session?.refreshToken == current.refreshToken, adoptNewerStoredSession() else { return nil }
        return session
    }

    private func markLost() {
        lost = true
        if !isEnding {
            logger.notice("The server refused the refresh token; the session is lost")
            broadcaster.publish(.sessionLost)
        }
    }
}

extension FiresioError {
    /// Whether the request may have reached the server although no answer came back.
    fileprivate var mayHaveLostItsAnswer: Bool {
        if case .transport(let code) = self { return code == .timedOut || code == .networkConnectionLost }
        return false
    }
}

extension AuthError {
    /// What a refresh that failed tells `FiresioHTTPClient`: a session that is gone leaves the 401
    /// (`unavailable`), a failure that passes (offline, a server error, a conflict) does not.
    var tokenRefreshResult: TokenRefreshResult {
        switch self {
        case .refreshConflict:
            return .transient(.api(FiresioAPIError(status: 409, code: "refresh_conflict")))
        case .request(let error) where error.isTransient:
            return .transient(error)
        default:
            return .unavailable
        }
    }
}
