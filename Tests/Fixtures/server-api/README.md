# Phone API fixtures

The JSON samples of the phone API (`/api/v1`, ticket 60 §2–3). This package's tests check that its handlers answer exactly these; `firesio-ios` copies the folder from a pinned `@firesio/app` release (published at `node_modules/@firesio/app/src/server/api/fixtures`) and tests that its client reads every one. Changing a sample after a release is a breaking change for both sides.

## Layout

`<group>/<name>.json`, one file per sample. Groups so far:

- `errors/`: one sample per code of the error table (ticket 60 §2.1), as `apiError` writes it, plus `key_taken` as an example of an app's own 409 code. No request: the error is the same whatever asked.
- `read-json/`: what `readJson` refuses (content type, malformed or empty body, schema, size).
- `version-gate/`: what `versionGate` refuses, with `MIN_SUPPORTED_BUILD` 42.
- `identity/`: the endpoints of `@firesio/app/server/identity` (ticket 60 §2.2): the challenge, anonymous sign-in, refresh, Sign in with Apple (`link`, `signin`, `auto`), logout, `me` and the deletion of the account, each answered by the real handler (`server/features/identity/fixtures.test.ts`). A sample that needs a proof made at run time (an attestation, an identity token, a session) has no `request`: its description says what is sent. Tokens, ids and times are examples, ignored. (6.0) `/auth/apple` also takes `authorizationCode`, `givenName`, `familyName`, `email` and `realUserStatus` (each optional, left out when nil): `apple-auto-created-full` is a first sign-in that sends them all, and its answer is the same as without them (the server keeps them; a failed trade of the code never fails the sign-in). (6.1) It also takes `profile`, the same optional object `/auth/anonymous` takes, handed to the app's `onCreated` only when the call makes the account: `apple-auto-created-profile`. (6.2) `refresh-replayed`: the SAME refresh token sent again within the 30 s grace (the answer was lost, or two processes refreshed at once) is answered `200` with the same pair; `refresh-conflict` (`409`) is now only for a token whose new pair was already refreshed itself.
- `billing/`: `billingApiHandler` (`GET /api/v1/billing`, `POST /api/v1/billing/restore`), every answer and error; the catalogue the samples use is in `get-free`'s description.
- `push/`: `pushTokenApiHandler` (`PUT` and `DELETE /api/v1/push/token`).
- `diagnostics/`: `diagnosticsApiHandler` (`POST /api/v1/diagnostics`, with `diagnosticsFeature` listed).
- `news/`: `newsApiHandler` (`GET /api/v1/news`, `POST /api/v1/news/{id}/dismiss`, with `newsFeature` listed).

A handler's samples are signed in as `Authorization: Bearer token-<account>` (the test's stand-in for the identity feature: a handler takes the account from `authenticate` and never reads the token); their `unauthorized` sample is the 401 that stand-in answers.

## Format

```json
{
  "description": "What the sample shows (free text).",
  "request": {
    "method": "POST",
    "path": "/api/v1/sample",
    "headers": { "content-type": "application/json", "x-request-id": "req_fixture_0001" },
    "body": { "any": "JSON value, sent as JSON text" },
    "bodyText": "or the body exactly as sent, when it is not JSON"
  },
  "response": {
    "status": 400,
    "headers": { "content-type": "application/json; charset=utf-8", "x-request-id": "req_fixture_0001" },
    "body": { "code": "invalid_request", "requestId": "req_fixture_0001" }
  },
  "ignore": ["body.requestId", "headers.x-request-id"]
}
```

- `request` is optional (absent when the sample is not tied to one request, or the request is too big to store; the description then says how the test builds it). `method` defaults to `GET`; `body` and `bodyText` are never both given. Header names are lower case.
- `response.status` is compared exactly. Each header in `response.headers` must be present with that value; headers the sample does not list (the security headers, for example) are not compared. `response.body` is compared as JSON, exactly: a missing key and a key the sample does not have are both differences; an absent `body` means an empty body (a 204).
- `ignore` lists paths, from the response, whose value may differ between runs (an id the server mints, a time): the field must still be there, its value is not compared. A path is dot-separated: `body.account.id`, `headers.x-request-id`; an array index is a number (`body.items.0.id`) and `*` matches any key or index (`body.items.*.createdAt`).
- A sample whose request sends `x-request-id` gets the same id back (`requestIdOf` reuses a safe one), so it needs no `ignore` for it.

## Errors

Every error is `{ "code": string, "message"?: string, "requestId": string, "details"?: object }` with `x-request-id` (the same id) and `cache-control: no-store`; a 401 adds `www-authenticate: Bearer`, a 429 or 503 may add `retry-after` (seconds). `message` is English for a log, never shown to a person: the app translates by `code`, and a code it does not know is handled by its status.

## In a test

`@firesio/app/server/testing`: `parseApiFixture(json)` checks a file against this format, `requestOfFixture(fixture)` builds its request, `fixtureMismatches(response, fixture)` lists every difference and `assertMatchesFixture(response, fixture)` throws with them.
