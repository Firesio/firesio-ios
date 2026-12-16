import FiresioCore
import Foundation

/// What one Sign in with Apple call is made of, kept apart so it can be sent twice.
private struct AppleCall: Sendable {
    let credential: AppleIDCredential
    let nonce: AppleNonce
    let mode: AppleSignInMode
    let displayName: String?
    let profile: [String: FiresioJSONValue]?
}

public extension AuthSession {
    // MARK: - Sign in with Apple

    /// Sends Apple's credential to `POST /auth/apple` and stores the session it answers.
    ///
    /// - `link` attaches the Apple ID to this session's account (made first when there is none);
    ///   `AuthError.accountExists` when another account has it, `AuthError.alreadyLinked` when this
    ///   account already has another Apple ID.
    /// - `signin` moves this device to the account that has the Apple ID, without the bearer;
    ///   `AuthError.noAccount` when none has it. This is the way back after `sessionLost`.
    /// - `auto` sends the bearer when the session is live: the server upgrades this anonymous account
    ///   in place, or switches to the account that has the Apple ID (`switchedFrom`), or, with no
    ///   session, makes a new Apple account (sent with `options.channel`, so the server classifies it).
    /// - Parameters:
    ///   - credential: what Apple's sheet gave (`AppleIDCredential(_:)`).
    ///   - nonce: the nonce whose `hashed` value went into Apple's request; its `raw` value is sent.
    ///   - mode: `link`, `signin` or `auto`.
    ///   - displayName: overrides the name Apple shared.
    ///   - profile: the app's first-launch answers, sent with `auto` (the one mode that can make an
    ///     account), default `options.profile`, as the anonymous bootstrap sends them. A server on
    ///     `@firesio/app` 6.1 hands them to `onCreated` only when this call makes the account and
    ///     ignores them otherwise; an older server ignores them.
    @discardableResult
    func signInWithApple(
        _ credential: AppleIDCredential,
        nonce: AppleNonce,
        mode: AppleSignInMode,
        displayName: String? = nil,
        profile: [String: FiresioJSONValue]? = nil
    ) async throws(AuthError) -> AppleSignInOutcome {
        try loadIfNeeded()
        let apple = AppleCall(credential: credential, nonce: nonce, mode: mode, displayName: displayName, profile: profile)
        let withBearer = try await bearerForApple(mode)
        let response: FiresioResponse
        do throws(AuthError) {
            response = try await sendApple(apple, withBearer: withBearer)
        } catch where mode == .auto && withBearer && error == .sessionLost {
            // The bearer and its refresh were both refused: the session is gone. The server reads the
            // bearer before the Apple token, so nothing of this attempt was spent: send it again
            // the way a device with no session does.
            response = try await sendApple(apple, withBearer: false)
        }
        let answer: AppleAnswer
        do throws(FiresioError) {
            answer = try response.decode(AppleAnswer.self)
        } catch {
            throw .request(error)
        }
        var session = answer.session
        session.appleUserID = credential.userID ?? (mode == .link ? currentSession?.appleUserID : nil)
        adopt(session)
        observeAppleRevocations()
        return AppleSignInOutcome(session: session, linked: answer.linked ?? false, switchedFrom: answer.switchedFrom)
    }

    // MARK: - Account

    /// Reads the account and `extra` again (`GET /me`) and stores them.
    @discardableResult
    func reloadAccount() async throws(AuthError) -> FiresioAccount {
        guard var current = try await bootstrapIfAllowed() else { throw .noSession }
        let response = try await sendAuthorized(FiresioRequest(.get, path: path("me")))
        let answer: MeAnswer
        do throws(FiresioError) {
            answer = try response.decode(MeAnswer.self)
        } catch {
            throw .request(error)
        }
        if let latest = currentSession { current = latest }
        current.account = answer.account
        current.extra = answer.extra ?? current.extra
        adopt(current)
        return answer.account
    }

    /// Signs this device out: the `beforeLogout(_:)` hooks run first (the push token goes here, with
    /// the session that owns it), then `POST /auth/logout` revokes the session's family on the
    /// server, then the stored session goes whatever the answer (offline, already revoked).
    ///
    /// An anonymous account cannot be reached again after this: offer it only to an account with an
    /// Apple ID, or warn. The next call that needs a session makes a new anonymous account.
    /// - Returns: whether the server confirmed (or had already ended) the session.
    @discardableResult
    func logout() async -> Bool {
        try? loadIfNeeded()
        beginEnding()
        defer { endEnding() }
        var confirmed = false
        if hasLiveSession {
            await runLogoutHooks()
            do throws(AuthError) {
                _ = try await sendAuthorized(FiresioRequest(.post, path: path("auth/logout")))
                confirmed = true
            } catch {
                confirmed = error == .sessionLost || error.isUnauthorized
            }
        }
        forget()
        return confirmed
    }

    /// Deletes the account on the server (`DELETE /account`, `{ confirm: true }`), then forgets the
    /// session. Calling it again after an interruption is safe: the server finishes the deletion. A
    /// 401 answer to the DELETE itself means the deletion already went through (the tokens die with
    /// the account): it is done.
    ///
    /// The DELETE goes with an access token that is good when it starts: an expiring one is
    /// refreshed FIRST, and when that refresh is refused the session is lost, the account is
    /// not known to be deleted, and nothing is wiped: `.sessionLost` is thrown and the stored session
    /// stays until the person signs in again (Sign in with Apple `signin`, then ask again).
    ///
    /// - Parameter appleAuthorizationCode: a FRESH one-time code from Apple, asked for when the
    ///   person confirms (`AppleAuthorizationSheet.authorizationCode()`), so the server revokes the
    ///   Sign in with Apple grant. `nil` for an anonymous account or when the person cancelled Apple's
    ///   sheet: the deletion goes ahead.
    /// - Throws: `.noSession` when there is no account, `.sessionLost` when the session was already
    ///   refused before this call or its refresh is refused now (sign in again first), or the
    ///   failure of the request.
    func deleteAccount(appleAuthorizationCode: String? = nil) async throws(AuthError) {
        try loadIfNeeded()
        adoptNewerStoredSession()
        guard currentSession != nil else { throw .noSession }
        guard !isSessionLost else { throw .sessionLost }
        try await freshenIfExpiring()
        beginEnding()
        defer { endEnding() }
        let body = DeleteBody(confirm: true, appleAuthorizationCode: appleAuthorizationCode)
        do throws(AuthError) {
            _ = try await sendAuthorized(try encoded(.delete, "account", body, requiresAuth: true))
        } catch where error == .sessionLost || error.isUnauthorized {
            logger.notice("The server no longer knows this session: the deletion is done")
        }
        forget()
    }

    /// Whether `POST /auth/apple` goes with the bearer. `link` needs a session. `auto` sends the
    /// bearer when the session is live and can be refreshed; a session whose refresh the server
    /// refuses (or whose refresh token is past its expiry) is lost, and `auto` then goes the way a
    /// device with no session does, instead of failing the first tap on it.
    private func bearerForApple(_ mode: AppleSignInMode) async throws(AuthError) -> Bool {
        switch mode {
        case .link:
            try await bootstrap()
            try await freshenIfExpiring()
            return true
        case .auto:
            adoptNewerStoredSession()
            guard hasLiveSession else { return false }
            do throws(AuthError) {
                try await freshenIfExpiring()
                return true
            } catch where error == .sessionLost {
                return false
            }
        case .signin:
            return false
        }
    }

    private func sendApple(_ apple: AppleCall, withBearer: Bool) async throws(AuthError) -> FiresioResponse {
        // Only `auto` without a session makes an account: the channel classifies it on the server.
        let makesAccount = apple.mode == .auto && !withBearer
        let body = AppleBody(
            identityToken: apple.credential.identityToken,
            nonce: apple.nonce.raw,
            mode: apple.mode,
            displayName: apple.displayName ?? apple.credential.displayName,
            channel: makesAccount ? await options.channel() : nil,
            authorizationCode: apple.credential.authorizationCode,
            givenName: apple.credential.givenName,
            familyName: apple.credential.familyName,
            email: apple.credential.email,
            realUserStatus: apple.credential.realUserStatus,
            profile: apple.mode == .auto ? apple.profile ?? options.profile : nil
        )
        let request = try encoded(.post, "auth/apple", body, requiresAuth: withBearer)
        return withBearer ? try await sendAuthorized(request) : try await send(request)
    }

    /// The live session, made first when there is none; `nil` when it is lost.
    private func bootstrapIfAllowed() async throws(AuthError) -> FiresioSession? {
        do throws(AuthError) {
            return try await bootstrap()
        } catch where error == .sessionLost {
            return nil
        }
    }
}

#if os(iOS)
public extension AuthSession {
    /// Shows Apple's sheet with a new nonce and sends its credential (see
    /// `signInWithApple(_:nonce:mode:displayName:profile:)`).
    @discardableResult
    func signInWithApple(
        mode: AppleSignInMode,
        displayName: String? = nil,
        profile: [String: FiresioJSONValue]? = nil
    ) async throws(AuthError) -> AppleSignInOutcome {
        let nonce = AppleNonce.make()
        let credential = try await AppleAuthorizationSheet().credential(nonce: nonce)
        return try await signInWithApple(credential, nonce: nonce, mode: mode, displayName: displayName, profile: profile)
    }

    /// Deletes the account after the person confirmed: an account with an Apple ID first asks Apple
    /// for a fresh authorization code (Apple's own sheet) so the grant is revoked; a cancel there
    /// does not stop the deletion. (A server on `@firesio/app` 6.0 revokes first with the refresh
    /// token it kept at sign-in; the fresh code is its fallback.)
    func deleteAccountAskingApple() async throws(AuthError) {
        var code: String?
        if currentAccount?.authType == .apple {
            code = await AppleAuthorizationSheet().authorizationCode()
        }
        try await deleteAccount(appleAuthorizationCode: code)
    }
}
#endif
