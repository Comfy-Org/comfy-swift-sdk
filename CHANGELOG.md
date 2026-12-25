# Changelog

All notable changes to ComfySwiftSDK are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions 0.6.0 and
earlier are described in the [GitHub Releases](https://github.com/Comfy-Org/comfy-swift-sdk/releases).

## [Unreleased]

### Added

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
- `RouterRealtimeConnection`: a typed form of the `realtime` block Comfy Router publishes on a
  realtime model's catalog entry. Groundwork for opening realtime sessions; nothing in the public
  API returns it yet.

### Changed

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

- With a refreshable OAuth client, a new sign-in no longer mixes with requests already in progress.
  A call made after the new sign-in no longer joins the previous sign-in's token refresh, so it is not
  sent with the old access token and does not get the old sign-in's `ComfyError.authExpired`. A request
  that gets a `401` after the new sign-in throws `ComfyError.cancelled` instead of being sent again,
  and possibly billed, as the new one. Signing in again as the same user also counts as a new sign-in.
  Sign-ins are told apart by the `fam` claim in the access token; tokens without one behave as before.

[Unreleased]: https://github.com/Comfy-Org/comfy-swift-sdk/compare/0.6.0...HEAD
