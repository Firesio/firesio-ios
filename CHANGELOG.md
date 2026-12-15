# Changelog

## 2.0.0 (unreleased)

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

## 1.1.0

- `FiresioNotifications`: permission manager and card, preferences client, store and toggle rows; `SupportChatView` uses its permission banner.

## 1.0.2

- Support categories ordered bug, question, feature request, billing.

## 1.0.1

- No em dashes in the `en`, `vi`, `es` strings.

## 1.0.0

- `FiresioSupport`: hub, compose sheet, chat, screenshots, unread badge, deep links.
