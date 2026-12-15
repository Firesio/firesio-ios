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

## Development

```sh
swift build
swift test
```

Tests use swift-testing and a `URLProtocol` fake server (`Tests/FiresioTestSupport`), one host per server so suites run in parallel.
