# Changelog

All notable changes to ComfySwiftSDK are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions 0.6.0 and
earlier are described in the [GitHub Releases](https://github.com/Comfy-Org/comfy-swift-sdk/releases).

## [Unreleased]

## [0.8.0] - 2026-12-30

### Added

- `RouterWarning` and `RouterCostEstimate.warnings`: the non-blocking input notes the Router contract
  now allows inside a cost quote. Expect it to be empty on `RouterRequestHandle.estimate`: a queued
  submit returns its warnings beside the quote, and the SDK does not read those yet.
- `client.models.estimate(_:input:modelProvider:timeout:)`: prices a Comfy Router model call
  before running it, without running it — the same body `run` would send, to the model's
  `/estimate` route instead of its own. Nothing is dispatched to a provider and nothing is
  charged either way, and the route reserves no `Idempotency-Key`. Returns the same
  `RouterCostEstimate` `RouterRequestHandle.estimate` carries, with `warnings` populated when
  Router has non-blocking notes about the body — this route's response is the one place that
  array is set. A list-price estimate, not the final charge, and not a price lock; an absent
  `amount` never means "free".

## [0.7.0]

### Added

- `client.models.list(cursor:limit:timeout:)`: reads the live Comfy Router model catalog. Iterate it
  to walk every page, or call `page()` for one. Entries are `RouterCatalogModel` values.
- `client.models.schema(_:etag:timeout:)`: reads one model's input and output schemas as a
  `RouterSchemaResult`. Pass the `etag` you hold to learn that your copy is still current without
  downloading it again.
- `OAuthClientConfig.comfyIOSRouter` and `OAuthClientConfig.resource`: let OAuth sign-in request
  Comfy Router access instead of Comfy Cloud. `resource` defaults to Comfy Cloud, as before. Sessions
  that already exist keep the access they were issued with until the user signs in again.
- `usageSource:`: an optional argument on the client initializers and `ComfyAuth.signIn` /
  `restoreClient` that names the product surface calls come from, sent in the `Comfy-Usage-Source`
  header. No header is sent by default.
- `client.models.run(respondAsync: true)`: lets Router hand a long run to its queue instead of
  holding the connection (`Prefer: respond-async`). The SDK polls for the output and returns the
  same `RouterRunResult`, whose new `handedOff` says it did. `timeout:` still bounds the whole call;
  if it elapses after the handoff, or the finished output cannot be downloaded, the error wraps a
  `RouterRequestDetached` carrying the handle, and nothing is cancelled. Off by default, when no `Prefer` header is sent.
- `RouterRequestHandle.estimate`, `RouterCostEstimate` and `RouterCostEstimateSource`: the
  list-price cost quote Router sends with a fresh queued submit. `nil` means no quote is
  available, never "free".
- `RateLimited` and `ComfyError.rateLimit`: one typed view of a `rate_limited` refusal, with
  `retryAfter` and `requestId`, whether it came from the workflow surface
  (`ComfyError.rateLimited`) or from Comfy Router (`ComfyError.router`). The errors the SDK throws
  are unchanged.
- `ComfyClientIdentity`: an optional argument on the client initializers, the OAuth code exchange,
  and `ComfyAuth.signIn` / `restoreClient` that adds your app's name and version to the
  `X-Comfy-Client` header.
- `RouterError.upstreamDetail` and `RouterRequestStatus.upstreamDetail`: a short, human-readable
  reason for a refused Router request, when Router sends one.
- `RouterError.refusalCategory` and `RouterRefusalCategory`: why a synchronous Router run was
  refused on content-policy grounds, when Router says so.
- `client.realtime.connect(_:idToken:protocols:timeout:)`: opens a live WebSocket session with a
  Comfy Router realtime model and returns a `RouterRealtimeSession` to send, receive and close.
  `RouterRealtimeFrame`, `RouterRealtimeClose` and `RouterRealtimeCloseCode` describe its messages
  and how it ended.
- `RouterRealtimeConnection`: a typed form of the `realtime` block Comfy Router publishes on a
  realtime model's catalog entry, available as `RouterRealtimeSession.connection`.
- `ComfyTokenStore.save(_:replacing:)`: saves refreshed tokens only if the stored refresh token is
  still the one the refresh used. Existing stores compile unchanged and get a default that loads and
  then saves; implement it as one step to close the gap between the two. `KeychainTokenStore` does,
  within one process.

### Changed

- When the server refuses a sign-in and says why on the callback, `ComfyAuth.signIn` and
  `OAuthAuthorizationRequest.extractCode(fromCallback:)` throw `ComfyError.authCodeRejected` instead
  of `ComfyError.authCancelled`. The callback must carry the request's `state`; without it, and for
  `access_denied`, the error is still `authCancelled`.
- A token refresh the server refuses with `invalid_target` throws `ComfyError.authExpired`, so the
  user is sent back to sign-in.
- `client.models.run` follows a `202` queue handoff even without `respondAsync:`, instead of throwing:
  one that replays an earlier handoff under the same `Idempotency-Key`, or that carries
  `Preference-Applied: respond-async`. Such a call can overrun `timeout:` to read the queue once and
  download a finished output, and if time runs out it throws a `RouterRequestDetached` (inside
  `ComfyError.unknown`) rather than `ComfyError.timeout`. Any other `202` still throws.
- `RouterRunResult.replayed` is `true` only when `Idempotent-Replayed` says `true`, not whenever the
  header is present.
- `RouterRequestStatus` has a log-safe `description` that reports whether `upstreamDetail` is
  present without printing it.

### Fixed

- A call that is waiting for an OAuth token refresh now stops when it is cancelled or its `timeout:`
  passes, instead of waiting for the refresh to finish. The refresh itself still completes, so the
  new token is stored and other waiting calls get it.
- A client from `ComfyAuth.restoreClient` no longer saves refreshed tokens over a store that was
  cleared or signed in again while the refresh was running. When the save finds such a change, calls
  waiting on that refresh throw `ComfyError.authExpired` (signed out) or `ComfyError.cancelled` (signed
  in again) instead of continuing. A change that lands after the save does not stop them, except a new
  sign-in found by a `401` retry (see the next entry). A store that keeps the default
  `save(_:replacing:)` can still overwrite a change that lands between its load and its save. If you
  supply your own `tokenStore` closure, it needs a check of its own.
- With a refreshable OAuth client, a new sign-in no longer mixes with requests already in progress.
  A call made after the new sign-in no longer joins the previous sign-in's token refresh, so it is not
  sent with the old access token and does not get the old sign-in's `ComfyError.authExpired`. A request
  sent with the client's own token that gets a `401` after the new sign-in throws `ComfyError.cancelled`
  instead of being sent again, and possibly billed, as the new one. A realtime upgrade opened with your
  own `idToken` is never sent again, and still throws `ComfyError.authInvalid` on a `401`. Signing in
  again as the same user also counts as a new sign-in.
  A workflow submit stays with the sign-in that uploaded its images. `subscribe` and a run handed to the
  queue still use the stored sign-in for each request they make. When one of those requests gets a `401`
  after a new sign-in, or the stored token cannot be read, or a token refresh gets an unusable
  response, the queued request is left running rather than cancelled on the server, and the caller gets its handle: `subscribeDetaching` returns it, and `subscribe` and a queued run throw a
  `RouterRequestDetached` (inside `ComfyError.unknown`) carrying it.
  Sign-ins are told apart by the `fam` claim in the access token; tokens without one behave as before.

[Unreleased]: https://github.com/Comfy-Org/comfy-swift-sdk/compare/0.8.0...HEAD
[0.8.0]: https://github.com/Comfy-Org/comfy-swift-sdk/compare/0.7.0...0.8.0
[0.7.0]: https://github.com/Comfy-Org/comfy-swift-sdk/compare/0.6.0...0.7.0
