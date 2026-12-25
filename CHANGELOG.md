# Changelog

All notable changes to ComfySwiftSDK are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions 0.6.0 and
earlier are described in the [GitHub Releases](https://github.com/Comfy-Org/comfy-swift-sdk/releases).

## [Unreleased]

### Added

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

### Changed

- `RouterRequestStatus` has a log-safe `description` that reports whether `upstreamDetail` is
  present without printing it.

[Unreleased]: https://github.com/Comfy-Org/comfy-swift-sdk/compare/0.6.0...HEAD
