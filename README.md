# FiresioKit (Firesio iOS SDK)

Shared Swift libraries for Firesio iOS apps (`DropNook`, `DetailDock` and the next ones), built against the server side of `@firesio/app` (`/api/v1`). Zero external dependencies, Swift 6 language mode with strict concurrency, iOS 17+ (macOS 14+ for tests). What changed in each release: `CHANGELOG.md`.

```swift
.package(url: "https://github.com/Firesio/firesio-ios", from: "2.0.0")
// .product(name: "FiresioCore", package: "firesio-ios"), and the libraries the app uses
```

## Libraries

### FiresioCore

What every other library stands on. Build one HTTP client per app and hand it to every library.

- `FiresioConfiguration.fromBundle(baseURLKey:environmentVariable:)`: the base URL from the Info.plist key the app names; a Debug build on the simulator defaults to `http://localhost:8787`, and in Debug the environment variable the app names (set in the scheme) overrides it. Version and build come from the bundle.
- `FiresioHTTPClient` (actor): sends `Authorization: Bearer`, `X-App-Version`, `X-App-Build`, `Accept-Language` and an optional `Idempotency-Key`; reads an error answer into `FiresioAPIError` (`status`, `code`, `message`, `requestId`, `details`, `kind`; an app's own code falls back to the status); on a 401 asks the `TokenProvider` for a fresh token once, shared by every request rejected at the same time, and retries once.
- `TokenProvider`: the session's access token and its refresh (`FiresioAuth` implements it); `ClosureTokenProvider` wraps closures.
- `FiresioEvents`: `updateRequired(minBuild:)` (426) and `accountBlocked` (403 `account_blocked`) for the app's ForceUpdate and Blocked screens: `for await event in FiresioEvents.shared.stream() { ... }`.
- `FiresioTheme`: the app's colors once (accent, onAccent, canvas, card, primary and secondary text, danger, border, chat bubbles); `FiresioDefaultTheme` follows light and dark mode.
- `FiresioLog.logger(category:)`: an `os.Logger` under the app's subsystem.

```swift
let configuration = try FiresioConfiguration.fromBundle(baseURLKey: "FiresioAPIBaseURL", environmentVariable: "FIRESIO_API_BASE_URL")
let http = FiresioHTTPClient(configuration: configuration, tokenProvider: ClosureTokenProvider(accessToken: { await session.token() }))
let theme = FiresioDefaultTheme(accent: .orange)
```

### FiresioSupport

Support and feedback for `@firesio/app/server/support` (`/api/v1/support/*`, `>= 5.1.0`), localized in `en`, `vi`, `es`.

- `SupportHubView` (early-access banner, quick topics, conversation history), `SupportComposeSheet` (screenshots normalized to JPEG, opens the chat on submit), `SupportChatView` (two-way chat, inline screenshots and lightbox, push priming, foreground live reload).
- `FiresioSupportClient(config: SupportClientConfig(http: http, context: { ... }))`, `SupportController`, `SupportTheme(appName:colors:)`, `SupportDeepLink`, `SupportSettingsRowLabel`, `SupportPromptCard`, `SupportUnreadBadge`.

### FiresioNotifications

Notification permission, server-side topic preferences (`@firesio/app/notify/preferences`) and push registration, localized in `en`, `vi`, `es`.

- `NotificationPermissionManager` and `NotificationPermissionCard` (never prompts again once granted, routes a denial to Settings).
- `NotificationPreferencesClient(config: NotificationPreferencesClientConfig(http: http))`, `NotificationPreferencesStore` (optimistic toggles with rollback), `NotificationTopicToggleRow`, `NotificationTheme(theme)`.
- `PushTokenRegistrar(http:)`: `register(deviceToken:)` from `didRegisterForRemoteNotificationsWithDeviceToken` (`PUT /api/v1/push/token`, `enabled` tells whether the server will push), `unregister()` at logout.
- `FiresioPushPayload.url(fromUserInfo:)`: the deep link of a push (`url`, else `aps.url`).

### FiresioBilling

The App Store engine for `@firesio/app/server` billing (`GET /api/v1/billing`, `POST /api/v1/billing/restore`, ticket 60 section 2.3). No paywall UI: the app draws its own (or uses StoreKit's views) and asks the engine.

- `BillingEngine(http:store:cache:offlineGrace:handler:)` (actor): `start()` at launch listens to `Transaction.updates` and handles `Transaction.unfinished`; `products(_:)` in the order asked; `purchase(_:appAccountToken:)` with the account's UUID; `restorePurchases()` (`AppStore.sync`, then every `currentEntitlements` JWS to the server); `syncEntitlements()` without the sync (after an account is made); `refresh()`, `load()` and `current()` for the server's `BillingSnapshot`; `snapshots()` streams every new one; `forget()` at logout.
- Every verified transaction is sent to `/billing/restore` and finished only once the server took it, so a crash or a lost network never loses a purchase (StoreKit hands it out again). Products the app delivers itself (a consumable with its own endpoint) go through `handler` (`.handled`, `.later`, `.standard`).
- `BillingSnapshot`: `plan`, `source`, `state` (the contract's `SubscriptionState`, `isPaying`), `environment`, `periodEndsAt`, `willRenew`, `features` (`allows(_:)`, `feature(_:)`, `remaining`), `evaluatedAt`, `extra`. An unknown word reads as `.unknown`, never as a failure.
- Offline: the last snapshot is kept (`UserDefaultsBillingCache`, an App Group suite for extensions) and `load()` serves it when the server cannot be reached (offline, 5xx, 429) for `offlineGrace` (72 hours by default) after the device received it. A refusal (401, 403) is never covered by the cache.
- A purchase made by a StoreKit view: give it `.inAppPurchaseOptions { _ in [.appAccountToken(token)] }` and hand its result to `engine.process(result)`.
- StoreKit sits behind `StoreGateway` (`AppStoreGateway` is the real one), so the app's tests give a fake.

```swift
let billing = BillingEngine(http: http, cache: UserDefaultsBillingCache(suiteName: "group.com.example.app"))
await billing.start()
let products = try await billing.products(["pro.monthly", "pro.yearly"])
if case .purchased(_, let snapshot) = try await billing.purchase("pro.yearly", appAccountToken: accountID) { ... }
let reading = await billing.load()   // .live, .cached within the grace, or .unavailable
if reading.snapshot?.allows("exports") == true { ... }
```

### FiresioDiagnostics

Crash, hang, CPU and disk-write reports from MetricKit to `POST /api/v1/diagnostics` (ticket 60 section 2.4), summarised on the device.

- `MetricKitDiagnostics(reporter:summarizer:)` (iOS only): `start()` subscribes to `MXMetricManager` and sends what an earlier launch kept; each delivery is summarised and queued.
- `DiagnosticSummarizer`: one `DiagnosticReport` `{ kind, signature, summary, osVersion, device }` per diagnostic. The stack is the attributed thread's, down its heaviest path. `signature` is a SHA-256 of the kind, exception type, signal and top 8 frames: the app's own binaries (`ownBinaries`, the bundle's executable by default) keep their offset, a system frame only its name, so the same crash on every device of one build (and across OS updates) gives the same signature. `summary` holds the exception and signal names, the termination reason, the build and the top frames (binary and offset). Never read: the Objective-C exception message, memory regions, binary UUIDs, the bundle id; file paths, e-mail addresses and long hex addresses are replaced.
- `DiagnosticsReporter(http:)` (actor): a small queue on disk (Application Support, out of backups, the newest 30), sent oldest first, one report a request. A failure waits with an exponential backoff (`DiagnosticsBackoff`, 30 s doubling to 1 h) or the server's `retry-after` (429, 503), kept on disk; a report refused as it is (400, 413) is dropped; without a session nothing is sent and nothing is lost. Call `flush()` when the app comes back to the foreground.
- `MetricKitPayload` decodes `jsonRepresentation()`, so summaries are tested on every platform.

```swift
let reporter = DiagnosticsReporter(http: http)
let diagnostics = MetricKitDiagnostics(reporter: reporter)
diagnostics.start()                       // at launch
Task { await reporter.flush() }           // on scenePhase == .active
```

### FiresioNews

The team's news inside the app, written and published from the portal (`@firesio/app/server` `newsFeature`, `GET /api/v1/news`, `POST /api/v1/news/{id}/dismiss`, ticket 60 section 2.4), localized in `en`, `vi`, `es`.

- `NewsClient(http:)`: `list()` and `dismiss(id:)`.
- `NewsStore(http:)` (`@MainActor`, `@Observable`): `load()` keeps the items shown when it fails; `dismiss(_:)` removes the item at once and puts it back where it was if the server does not take it (`failure` says why); an item the server no longer knows (404) stays dismissed; a second tap while the first runs does nothing.
- `NewsCard(item:theme:onOpen:onDismiss:)`: title, date, body (plain text), "Learn more" when the item has a link, a dismiss button, in any `FiresioTheme`.

```swift
@State private var news = NewsStore(http: http)

ForEach(news.items) { item in
    NewsCard(item: item, theme: theme) { Task { await news.dismiss(item) } }
}
.task { await news.load() }
```

## Development

```sh
swift build
swift test
```

Tests use swift-testing and a `URLProtocol` fake server (`Tests/FiresioTestSupport`), one host per server so suites run in parallel.
