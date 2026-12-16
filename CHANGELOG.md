# Changelog

## 2.3.0 (2026-12-16)

The contract samples are pinned to `@firesio/app` 7.0.0 (`Tests/Fixtures/fixtures.lock`): a refresh whose answer was lost is answered again with the same pair (`identity/refresh-replayed`), which the client already handles.

What a review of the session, billing, diagnostics and notification lifecycles found, each with a test that fails without its fix. Only adds to the public API: no closed enum (`AuthError`, `FiresioError`, `StoreFailure`, `AuthEvent`, `FiresioEvent`, `DeviceAttestationError`) gained a case, and a provider or an app written against 2.2 compiles unchanged. Works with a server that answers a repeat of the same refresh token inside its grace with the same pair (`@firesio/app` 6.2) and with one that answers 409.

### Fixed

- **A second process that shares the Keychain item (a share extension, a widget) lost the account.** It rotated the refresh token and stored the new pair; the app kept the old pair in memory and sent it a minute later, which the server reads as theft and answers by revoking the family. The store is now compared with memory at every refresh, `accessToken()` and 401, and the same account's newer pair is adopted (no call when its access token is good, nothing written back, an older pair never replaces a newer one). The refresh is told which token was refused, so a request that lost a race does not rotate again.
- A refresh and the store write that follows run inside a background task, and an answer that may have been lost on the way (dropped connection, timeout) is asked again at once with the same token.
- A 401 on refresh no longer marks lost a session that replaced the one the refresh was sent for; a refresh token past its `refreshExpiresAt` is not sent.
- `deleteAccount` refreshed an expiring token inside the "401 means already deleted" rule, so a refused refresh wiped a session whose account still existed (and App Review's 5.1.1(v) wants the account deleted). It refreshes first, outside that rule: `.sessionLost` is thrown and the session stays until the person signs in again. A 401 to the DELETE itself still counts as done.
- `signInWithApple(.auto)` on a session that is gone failed the first tap with `.sessionLost`; it now goes the way a device with no session does (also when the bearer itself is refused). A refresh that merely fails for now still throws.
- `FiresioHTTPClient` threw the request's 401 when a refresh could not be made now (offline, 5xx, a conflict), which callers read as a sign-out and `BillingEngine.load()` did not cover with its cache. It throws the refresh's own failure.
- `DiagnosticsReporter` removed "the first entry" after an await: `clear()` during a send trapped, and a full queue could drop a different unsent report. It removes by key. A crash report no longer makes an anonymous account (`FiresioRequest.createsSession`), as its README already said.
- `BillingEngine`: a read sent before a restore and answered after it showed the free plan after a purchase (the newest `evaluatedAt` now wins); the offline snapshot is scoped to the account it was read for (`accounts:`); `start()` sends the unfinished transactions in one request, not one after the other; a transaction the server did not take is asked for again in the same session; a consumable with no handler that the server did not apply is not finished.
- `PushTokenRegistrar.unregister()` after `logout()` made a new anonymous account and deleted nothing. It never makes a session, and `removeTokenAtLogout(of:)` removes the token inside `logout()`.
- `NotificationPreferencesStore.setEnabled` rolled the whole list back to a snapshot, undoing every toggle made since.
- `UIApplication.shared` in `FiresioAuth` and `FiresioNotifications` did not compile into an app extension target. Every library now compiles for `arm64-apple-ios17.0` with `-application-extension`.
- `KeychainSessionStore.write` failed with `errSecDuplicateItem` when two processes saved a first session at once; a stored session that cannot be read is logged as a fault and exposed (`AuthSession.droppedUnreadableSession`); a failed bootstrap that a call started is not repeated on every call (5 s doubling to 5 minutes); App Attest's `serverUnavailable` is asked again with the same key.
- `FiresioConfiguration.fromBundle` refuses an `http` base URL outside Debug; a `Retry-After` that is an HTTP date is read; `SupportClient` and `SupportDeepLink` accept only ids of letters, digits, `-` and `_`.

### Added

- `FiresioCore`: `TokenProvider.refreshToken(replacing:)` (`TokenRefreshResult`) and `accessTokenIfSignedIn()` (both with defaults), `FiresioRequest.createsSession`, `FiresioError.isTransient`, `BackgroundExecution` (`SystemBackgroundExecution`, `ImmediateBackgroundExecution`), `FiresioApplication`, `LogoutHooks`, `SessionAccountSource`.
- `FiresioAuth`: `AuthSession.beforeLogout(_:)`; `Options.backgroundExecution`, `logoutHookTimeout`, `appleCredentials`, `bootstrapRetryBase`, `bootstrapRetryMax`; `AuthSession.droppedUnreadableSession`; the Apple ID's standing (`AppleIDCredential.userID`, `FiresioSession.appleUserID`, `AppleCredentialState`, `AppleCredentialSource`, `checkAppleCredential()`, `appleCredentialStates()`, `appleCredentialState`, `AuthStatus.appleCredentialState`); `AppleAuthorizationSheet(anchor:)`; `FiresioSession.refreshExpired(at:)`. `AuthSession` is a `LogoutHooks` and a `SessionAccountSource`.
- `FiresioBilling`: `BillingEngine(accounts:retryDelay:)`, `start(awaitingUnfinished:)`, `waitForUnfinished()`, `retryUnfinished()`, `process(_:)` for several transactions, `accountChanged(to:)`, `CachedBilling.accountID`.
- `FiresioNotifications`: `PushTokenRegistrar.removeTokenAtLogout(of:)`. `FiresioSupport`: `SupportIdentifier`.

### Changed

- `BillingEngine.start()` sends the unfinished transactions in one request (up to 100) instead of one per transaction. A consumable without a handler is finished only when the server applied it (`restored` above 0). `unfinishedAtStart` in the tests pinned the old one-per-transaction requests and was changed to pin the batch.
- A session that was lost and is replaced now publishes `accountChanged` too, so `AuthStatus` reads it anew.
- `AuthSession.deleteAccount` throws `.sessionLost` (and keeps the session) when an expiring token cannot be refreshed, where it used to forget the session.

### Notes

- Not changed, because it would break an exhaustive `switch` in an app (next major): `DeviceAttestationError` has no case for "Apple's service is unavailable, try later" (retried inside `AppAttestDeviceAttestor` instead); `AuthEvent` has no case for an Apple ID revoked (its own stream); `BillingEngine.start()` still awaits the unfinished transactions by default (`awaitingUnfinished: true`); `AuthError`/`FiresioError` cannot say that a refresh failed for a reason that passes (the client throws the refresh's own error).
- Not verified here: a real app-extension target, the Keychain (a fake `SecItem` seam stands in), StoreKit, Apple's credential-state service, `FiresioApplication.shared`'s lookup on a device (its mechanism is tested on a stand-in class).

## 2.2.0 (2026-12-16)

What DetailDock's move onto the shared packages found missing (with `@firesio/app` 6.1, ticket 65 section 3 item 9 of the platform repo). Only adds: nothing an app wrote stops compiling, and a server before 6.1 ignores the new field.

### Added

- `signInWithApple(_:nonce:mode:displayName:profile:)` and, on iOS, `signInWithApple(mode:displayName:profile:)`: `auto` sends the app's first-launch `profile` (the argument, else `AuthSession.Options.profile`, as the anonymous bootstrap does), so an account Sign in with Apple makes reaches the server's `onCreated` with the same answers as an anonymous one (`@firesio/app` 6.1 hands it over only when that call makes the account). `link` and `signin` never send it; a nil one is left out of the JSON.
- `RefusingDeviceAttestor` (every build: it never makes a proof), for an app's own tests of the paths without App Attest: `RefusingDeviceAttestor()` is a device that cannot attest (no request is sent, `AuthError.attestationUnsupported`), `RefusingDeviceAttestor(.failed)` one whose attestation fails (`AuthError.attestationFailed`).
- Contract case `identity/apple-auto-created-profile`; samples resynced from the published `@firesio/app` 6.1.0 (`Tests/Fixtures/fixtures.lock`).

### Notes

- `AuthType` keeps its name: an app with its own type of that name writes `FiresioAuth.AuthType` (README).

## 2.1.0 (2026-12-15)

Sends everything Apple gives at a Sign in with Apple, for `@firesio/app` 6.0 to keep (ticket 65 of the platform repo). Nothing breaks: a server before 6.0 ignores the new fields and the new header.

### Added

- `AppleIDCredential` gains `givenName`, `familyName`, `email` and `realUserStatus` (`ASUserDetectionStatus.rawValue`); `AppleIDCredential(_:)` reads them off `ASAuthorizationAppleIDCredential`. Its initializer takes them as optional arguments, so existing calls compile unchanged.
- `signInWithApple` sends `authorizationCode`, `givenName`, `familyName`, `email` and `realUserStatus` on `POST /auth/apple` (a nil one is left out of the JSON). The server trades the code for Apple's refresh token and revokes that at account deletion; `deleteAccountAskingApple()` still sends a fresh code as its fallback.
- `FiresioHTTPClient` sends `X-OS-Version` (`iOS 26.1`; `osVersion:` overrides it, `FiresioHTTPClient.currentOSVersion()` is the default): the server keeps it on the session with the app's version, build, language and country.
- Contract case `identity/apple-auto-created-full`; samples resynced from the published `@firesio/app` 6.0.0 (`Tests/Fixtures/fixtures.lock`).

### Changed

- `AppleAuthorizationSheet.credential(nonce:scopes:)` asks for `[.fullName, .email]` by default (was `[.fullName]`): Apple gives the name and the address only at the first sign-in. The README's `SignInWithAppleButton` example asks for both.

## 2.0.0 (2026-12-15)

The package becomes `FiresioKit`: one shared core (`FiresioCore`) under every library. Plan: ticket 61 of the platform repo.

### Breaking changes and their replacements

- **Package name** `FiresioSupport` is now `FiresioKit`. The products keep their names (`FiresioSupport`, `FiresioNotifications`) and `FiresioCore` is new. A dependency written `.product(name: "FiresioSupport", package: "FiresioSupport")` becomes `package: "firesio-ios"` (the repository's identity).
- **`SupportClientConfig`**: `baseURL`, `authToken`, `appVersion`, `appBuild` and `session` are removed. Pass `http: FiresioHTTPClient` instead, built once per app from a `FiresioConfiguration` (base URL, version, build) and a `TokenProvider`. An app that had an `authToken` closure wraps it: `ClosureTokenProvider(accessToken: authToken)`. `apiPrefix`, `context`, `locale` and `defaultReplyEmail` are unchanged.
- **`NotificationPreferencesClientConfig`**: `baseURL`, `authToken` and `session` are removed; pass `http: FiresioHTTPClient`. `endpointPath` and `extraHeaders` are unchanged.
- **`SupportTheme.init`**: the color parameters (`accent`, `canvas`, `card`, `incomingBubble`, `incomingText`, `outgoingBubble`, `outgoingText`, `secondaryText`, `danger`) are removed. Pass `colors:` any `FiresioTheme` (`FiresioDefaultTheme(accent: ...)` or the app's own type). `appName`, `teamName`, `earlyAccessBanner` and `showOptionalEmailField` are unchanged. The stored color properties stay, and `onAccent`, `primaryText`, `border` and `notificationTheme` are added.
- **`NotificationTheme.init(accent:onAccent:card:primaryText:secondaryText:danger:border:)`** is removed; use `NotificationTheme(_ theme: some FiresioTheme)`. `SupportChatView` no longer builds its own `NotificationTheme` from the support colors: it uses `SupportTheme.notificationTheme`, which comes from the same `FiresioTheme`.
- **Default colors**: `FiresioDefaultTheme` uses the platform's grouped backgrounds for `canvas` and `card` (they follow dark mode), where 1.x used a fixed light gray and white for support and a translucent card for notifications. Pass the old values to keep the old look.
- **Error handling** of both clients now goes through `FiresioHTTPClient`: a 401 asks the `TokenProvider` for a fresh token once and retries once (a `ClosureTokenProvider` without `refresh` behaves as 1.x did). The failure cases (`SupportFailure`, `NotificationPreferencesFailure`) keep their cases and their mapping; the preferences timeout is the client's (30 s by default, was 15 s).

### Added

- `FiresioCore`: `FiresioHTTPClient` (actor; bearer token, `X-App-Version`, `X-App-Build`, `Accept-Language`, `Idempotency-Key`, timeout, JSON helpers, refresh once on 401 shared by concurrent requests), `FiresioRequest`, `FiresioResponse`, `FiresioJSON`, `FiresioAPIError` (the error envelope `{ code, message?, requestId, details? }` and its `kind`; an unknown code falls back to the status), `FiresioError`, `TokenProvider` and `ClosureTokenProvider`, `FiresioEvents` (`updateRequired(minBuild:)` on a 426, `accountBlocked` on a 403 `account_blocked`), `FiresioConfiguration` (base URL from Info.plist, `http://localhost:8787` in Debug on the simulator, an environment override), the `FiresioTheme` protocol and `FiresioDefaultTheme`, `FiresioLog`.
- `FiresioAuth` (new library): `AuthSession` (actor and `TokenProvider`: anonymous account by App Attest with a new key per bootstrap, `.atLaunch` or `.whenNeeded`, `key_taken` retried with a new key, single-flight refresh that rotates and stores both tokens, `sessionLost` without ever making a new account on its own, `startNewAccount()`, `signInWithApple` in `link | signin | auto` with `switchedFrom`, `logout`, `deleteAccount(appleAuthorizationCode:)` where a 401 is done, `reloadAccount`), `KeychainSessionStore` (`AfterFirstUnlockThisDeviceOnly`, optional access group, `locked` before the first unlock) and `InMemorySessionStore`, `FiresioSession`, `FiresioAccount`, `AuthType`, `AuthEvent`, `AuthError`, `AuthStatus` (`@Observable`), `DeviceAttestor` with `AppAttestDeviceAttestor` and the Debug-only `UnattestedDevelopmentAttestor`, `AppStoreChannel`, `AppleNonce`, `AppleIDCredential`, and on iOS `AppleAuthorizationSheet`.
- `FiresioNotifications`: `PushTokenRegistrar` (`PUT` and `DELETE /api/v1/push/token`, `enabled` from the answer), `APNsEnvironment`, `FiresioPushPayload.url(fromUserInfo:)` (reads `url`, else `aps.url`).
- `FiresioBilling` (new product): `BillingEngine` (StoreKit 2 behind `StoreGateway`/`AppStoreGateway`; products, purchase with `appAccountToken`, `Transaction.updates` and `.unfinished`, finish after the server took it, `restorePurchases()` and `syncEntitlements()` to `POST /api/v1/billing/restore`, `GET /api/v1/billing` into `BillingSnapshot`, offline cache with a grace the app chooses, 72 hours by default), `BillingClient`, `BillingSnapshot`, `BillingState`, `BillingFeature`, `BillingRestoreResult`, `BillingReading`, `BillingCache` (`UserDefaultsBillingCache`, `MemoryBillingCache`).
- `FiresioDiagnostics` (new product): `MetricKitDiagnostics` (iOS, `MXMetricManager` subscriber), `DiagnosticSummarizer` (crash, hang, CPU, disk-write summarised on the device; a stable `signature` of the top frames; no paths, e-mails, Objective-C messages or UUIDs), `DiagnosticsReporter` (queue on disk, `POST /api/v1/diagnostics`, exponential backoff, `retry-after`), `DiagnosticReport`, `DiagnosticKind`, `DiagnosticDevice`, `DiagnosticsBackoff`, `MetricKitPayload`.
- `FiresioNews` (new product): `NewsClient` (`GET /api/v1/news`, `POST /api/v1/news/{id}/dismiss`), `NewsItem`, `NewsStore` (optimistic dismiss with rollback), `NewsCard` (any `FiresioTheme`), `NewsStrings`; `en`, `vi`, `es`.
- `SupportFailure.init(_:)` and `NotificationPreferencesFailure.init(_:)` from a `FiresioError`.
- Contract tests (`FiresioContractTests`): every JSON sample of `@firesio/app`'s phone API, copied by `scripts/sync-fixtures.sh` into `Tests/Fixtures/server-api` and pinned by SHA-256 in `Tests/Fixtures/fixtures.lock`, is read by the client that owns its endpoint, and each sample's request is checked against what the client sends.
- `FiresioAuth`: a 409 `refresh_conflict` (another process rotated the same refresh token within 30 seconds) is never a lost session: the session is read again from the store and used when its token changed, else the refresh is sent once more (`Options.refreshConflictDelay`, 0.5 s, lets the other process store its pair first); `AuthError.refreshConflict` when that conflicts again. `AuthError.alreadyLinked` for 409 `already_linked` on `link`. `signInWithApple(mode: .auto)` without a session sends the build's `channel`, so the server classifies the new Apple account.
- `FiresioDiagnostics`: each queued report carries its own `Idempotency-Key` (kept on disk with it), so a report sent again after a lost answer counts once; 409 `idempotency_key_reused` drops the report like a 400.
- `FiresioConfiguration.fromBundle` logs a fault when `CFBundleVersion` is not an integer: a server with `MIN_SUPPORTED_BUILD` answers 426 to any other `X-App-Build`.

## 1.1.0

- `FiresioNotifications`: permission manager and card, preferences client, store and toggle rows; `SupportChatView` uses its permission banner.

## 1.0.2

- Support categories ordered bug, question, feature request, billing.

## 1.0.1

- No em dashes in the `en`, `vi`, `es` strings.

## 1.0.0

- `FiresioSupport`: hub, compose sheet, chat, screenshots, unread badge, deep links.
