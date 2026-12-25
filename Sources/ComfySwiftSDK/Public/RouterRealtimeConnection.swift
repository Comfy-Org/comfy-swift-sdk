import Foundation

/// How to open a session with a realtime model: the `realtime` block of its Comfy Router
/// catalog entry.
///
/// Router publishes this on every realtime model and on no other. The string values are kept
/// exactly as the server sent them, so one this release does not recognise — a new
/// ``transport``, say — is still readable.
public struct RouterRealtimeConnection: Sendable, Equatable {

    /// The path that opens a session, on the same host that served the catalog. Never a full URL.
    public let connectURL: String

    /// The HTTP method ``connectURL`` is called with: `GET` for a WebSocket upgrade, `POST` for a
    /// route that sets a session up over HTTP.
    public let method: String

    /// How the session runs: `websocket`, `websocket_media_frames`, `webrtc` or `session_post`.
    public let transport: String

    /// The encoding of the session's messages: `json` or `msgpack`.
    public let wireFormat: String

    /// The ways ``connectURL`` accepts a credential: `x-api-key`, `comfy-realtime.v1` and
    /// `comfy-bearer`. A way the route does not accept is not listed.
    public let auth: [String]

    /// What a session is metered in, such as `per_second`.
    public let billingUnit: String

    /// The longest one session can run, in seconds. It ends sooner when the balance runs out.
    public let maxSessionSeconds: Int
}
