import FiresioCore
import Foundation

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
        let withBearer: Bool
        switch mode {
        case .link:
            try await bootstrap()
            try await freshenIfExpiring()
            withBearer = true
        case .auto:
            withBearer = hasLiveSession
            if withBearer { try await freshenIfExpiring() }
        case .signin:
            withBearer = false
        }
        // Only `auto` without a session makes an account: the channel classifies it on the server.
        let makesAccount = mode == .auto && !withBearer
        let body = AppleBody(
            identityToken: credential.identityToken,
            nonce: nonce.raw,
            mode: mode,
            displayName: displayName ?? credential.displayName,
            channel: makesAccount ? await options.channel() : nil,
            authorizationCode: credential.authorizationCode,
            givenName: credential.givenName,
            familyName: credential.familyName,
            email: credential.email,
            realUserStatus: credential.realUserStatus,
            profile: mode == .auto ? profile ?? options.profile : nil
        )
        let request = try encoded(.post, "auth/apple", body, requiresAuth: withBearer)
        let response = withBearer ? try await sendAuthorized(request) : try await send(request)
        let answer: AppleAnswer
        do throws(FiresioError) {
            answer = try response.decode(AppleAnswer.self)
        } catch {
            throw .request(error)
        }
        adopt(answer.session)
        return AppleSignInOutcome(session: answer.session, linked: answer.linked ?? false, switchedFrom: answer.switchedFrom)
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

    /// Signs this device out: `POST /auth/logout` revokes the session's family on the server, then
    /// the stored session goes whatever the answer (offline, already revoked).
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
    /// 401 means the deletion already went through (the tokens die with the account): it is done.
    ///
    /// - Parameter appleAuthorizationCode: a FRESH one-time code from Apple, asked for when the
    ///   person confirms (`AppleAuthorizationSheet.authorizationCode()`), so the server revokes the
    ///   Sign in with Apple grant. `nil` for an anonymous account or when the person cancelled Apple's
    ///   sheet: the deletion goes ahead.
    /// - Throws: `.noSession` when there is no account, `.sessionLost` when the session was already
    ///   refused before this call (sign in again first), or the failure of the request.
    func deleteAccount(appleAuthorizationCode: String? = nil) async throws(AuthError) {
        try loadIfNeeded()
        guard currentSession != nil else { throw .noSession }
        guard !isSessionLost else { throw .sessionLost }
        beginEnding()
        defer { endEnding() }
        let body = DeleteBody(confirm: true, appleAuthorizationCode: appleAuthorizationCode)
        do throws(AuthError) {
            try await freshenIfExpiring()
            _ = try await sendAuthorized(try encoded(.delete, "account", body, requiresAuth: true))
        } catch where error == .sessionLost || error.isUnauthorized {
            logger.notice("The server no longer knows this session: the deletion is done")
        }
        forget()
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
