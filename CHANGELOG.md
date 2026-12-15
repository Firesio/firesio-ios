# Changelog

## 2.2.0 (unreleased)

What DetailDock's move onto the shared packages found missing (with `@firesio/app` 6.1, ticket 65 section 3 item 9 of the platform repo). Only adds: nothing an app wrote stops compiling, and a server before 6.1 ignores the new field.

### Added

- `signInWithApple(_:nonce:mode:displayName:profile:)` and, on iOS, `signInWithApple(mode:displayName:profile:)`: `auto` sends the app's first-launch `profile` (the argument, else `AuthSession.Options.profile`, as the anonymous bootstrap does), so an account Sign in with Apple makes reaches the server's `onCreated` with the same answers as an anonymous one (`@firesio/app` 6.1 hands it over only when that call makes the account). `link` and `signin` never send it; a nil one is left out of the JSON.
- `RefusingDeviceAttestor` (every build: it never makes a proof), for an app's own tests of the paths without App Attest: `RefusingDeviceAttestor()` is a device that cannot attest (no request is sent, `AuthError.attestationUnsupported`), `RefusingDeviceAttestor(.failed)` one whose attestation fails (`AuthError.attestationFailed`).
- Contract case `identity/apple-auto-created-profile`; samples resynced from the platform branch (`Tests/Fixtures/fixtures.lock` names the commit; resync from the published `@firesio/app` 6.1.0 at release).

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
