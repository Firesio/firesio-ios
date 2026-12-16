import CryptoKit
import FiresioCore
import Foundation

extension AuthSession {
    // MARK: - Bootstrap

    func ensureSession(profile: [String: FiresioJSONValue]?) async throws(AuthError) -> FiresioSession {
        try loadIfNeeded()
        adoptNewerStoredSession()
        if let session {
            if lost { throw .sessionLost }
            return session
        }
        return try await runBootstrap(profile: profile)
    }

    func runBootstrap(profile: [String: FiresioJSONValue]?) async throws(AuthError) -> FiresioSession {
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
}
