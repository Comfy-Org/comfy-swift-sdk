import Foundation

/// Live, two-way sessions with Comfy Router's realtime models, over a WebSocket.
///
/// Reached as ``ComfyCloudClient/realtime``.
///
/// ```swift
/// let session = try await client.realtime.connect("google/genie-4")
/// defer { session.close() }
///
/// try await session.send(#"{"type":"start"}"#)
/// for try await frame in session.frames {
///     if case .text(let json) = frame { print(json) }
/// }
/// print("ended:", session.closeInfo?.code.rawValue ?? 0)
/// ```
///
/// An open session is billed, usually per second (``RouterRealtimeConnection/billingUnit``), until
/// it closes, and Router allows a workspace one at a time. Close it as soon as you are done.
public struct RouterRealtime: Sendable {

    internal typealias SocketFactory = @Sendable (URLRequest) -> any RouterRealtimeSocket

    private let transport: RouterTransport
    private let makeSocket: SocketFactory

    internal init(transport: RouterTransport, makeSocket: SocketFactory? = nil) {
        self.transport = transport
        self.makeSocket = makeSocket ?? { [session = transport.session] request in
            URLSessionRealtimeSocket(session: session, request: request)
        }
    }

    /// Opens a session with a realtime model, returning once the server has accepted it.
    ///
    /// Reads the model's catalog entry to learn where and how to connect, then opens the socket.
    /// The credential travels in a header, never in the URL. The read and the upgrade both use the
    /// one that was current when `connect` was called, even if the user signs in to another account
    /// in between. The retry after a `401`, described next, uses the refreshed token of that same
    /// sign-in, and throws ``ComfyError/cancelled`` without another upgrade if it finds a newer one.
    ///
    /// The SDK never repeats a refused or failed upgrade, because a session is billed. The one
    /// exception is a refreshable OAuth client whose token was refused with a `401`, by the read or
    /// the upgrade: no session was opened, so it refreshes and tries once more. When a
    /// connection drops before the server answers at all, the operating system may itself send the
    /// request again.
    ///
    /// ### Refusals
    ///
    /// A refused upgrade is a ``ComfyError/router(_:)`` built from the response's status and
    /// headers. `URLSession` does not expose the body, so ``RouterError/detail`` is only the
    /// status, and causes that share an ``RouterError/errorType`` cannot be told apart. A `429`
    /// with ``RouterErrorType/concurrencyLimitExceeded`` usually means the workspace already has
    /// a live session. Router can take a moment to release one that has just closed, so wait (for
    /// ``RouterError/retryAfter`` when it is set) and connect again.
    ///
    /// - Parameters:
    ///   - model: The canonical `{provider}/{model}` model ID.
    ///   - idToken: A Firebase ID token to open the session with, in place of the client's own
    ///     credential. The catalog read still uses the client's. An upgrade refused with a `401`
    ///     is not tried again, and throws ``ComfyError/authInvalid``.
    ///   - protocols: Extra WebSocket subprotocols to offer. The SDK adds its own.
    ///   - timeout: Bound on the catalog read and the handshake together, never on the open
    ///     session. As with `run`, it cannot pre-empt an OAuth `tokenProvider` of your own that
    ///     never returns. Must be between 1 second and 24 hours.
    /// - Returns: An open ``RouterRealtimeSession``. Keep a reference to it: releasing it closes
    ///   the session.
    /// - Throws: ``ComfyError``:
    ///   - ``ComfyError/router(_:)`` when Router refuses the read or the upgrade. A redirect is
    ///     refused too, and arrives here with its `3xx` status.
    ///   - ``ComfyError/authInvalid`` or ``ComfyError/authExpired`` when the credential is
    ///     refused.
    ///   - ``ComfyError/serverRejected(reason:)`` for a call refused before the socket opens:
    ///     `.other("realtime_unsupported_model")` when the model is not a realtime one,
    ///     `"realtime_unsupported_transport"` when it needs something other than a WebSocket,
    ///     `"realtime_unsupported_auth"` when it does not accept this credential, and
    ///     `"invalid_id_token"`, `"invalid_realtime_protocols"`, `"invalid_model_id"` or
    ///     `"invalid_timeout"` for a bad argument.
    ///   - ``ComfyError/timeout`` or ``ComfyError/cancelled``, after closing the socket.
    ///   - ``ComfyError/unknown(underlying:)`` when the catalog entry is malformed or the server
    ///     selects a subprotocol other than the SDK's.
    ///   - ``ComfyError/offline`` or ``ComfyError/network(underlying:)`` on a transport failure.
    public func connect(
        _ model: String,
        idToken: String? = nil,
        protocols: [String] = [],
        timeout: TimeInterval = 30
    ) async throws -> RouterRealtimeSession {
        try await transport.realtimeConnect(
            model: model,
            path: try RouterTransport.parseModelId(model),
            idToken: idToken,
            protocols: protocols,
            timeout: timeout,
            makeSocket: makeSocket
        )
    }
}

/// One message of a realtime session.
public enum RouterRealtimeFrame: Sendable, Equatable {
    /// A text message. Sessions whose ``RouterRealtimeConnection/wireFormat`` is `json` use these.
    case text(String)
    /// A binary message. Sessions whose ``RouterRealtimeConnection/wireFormat`` is `msgpack` use
    /// these. The SDK bundles no codec, so encoding and decoding are up to you.
    case data(Data)
}

/// Why a realtime session ended, as a WebSocket close code.
///
/// The named codes are not the only ones: Router passes on others, such as `1001`, from the model.
public struct RouterRealtimeCloseCode: RawRepresentable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// `1000`: the session finished normally, or reached its time cap.
    public static let normal = RouterRealtimeCloseCode(rawValue: 1000)
    /// `1008`: a message you sent broke the model's rules.
    public static let policyViolation = RouterRealtimeCloseCode(rawValue: 1008)
    /// `1011`: the model reported an error.
    public static let upstreamError = RouterRealtimeCloseCode(rawValue: 1011)
    /// `1012`: the server is restarting. Open a new session.
    public static let serviceRestart = RouterRealtimeCloseCode(rawValue: 1012)
    /// `1006`: the connection was lost without a close frame. Never sent by a server.
    public static let noCloseFrame = RouterRealtimeCloseCode(rawValue: 1006)

    internal static let protocolError = RouterRealtimeCloseCode(rawValue: 1002)
    /// `1005`: a close frame that carried no code.
    internal static let noStatusReceived = RouterRealtimeCloseCode(rawValue: 1005)

    /// Whether RFC 6455 lets an endpoint put this code in a close frame.
    internal var isSendable: Bool {
        switch rawValue {
        case 1000...1003, 1007...1014, 3000...4999: return true
        default: return false
        }
    }
}

/// How a realtime session ended: the close code, and the reason sent with it.
///
/// Also the error inside the ``ComfyError/network(underlying:)`` that
/// ``RouterRealtimeSession/send(_:)-(String)`` throws once the session has ended.
public struct RouterRealtimeClose: Error, Sendable, Equatable, CustomStringConvertible {
    /// Why the session ended.
    public let code: RouterRealtimeCloseCode
    /// The text sent with the close, or `nil` when there was none. Not user-facing copy.
    public let reason: String?

    /// A rendering that is safe to log: the reason is stripped of control characters and bounded.
    public var description: String {
        "RouterRealtimeClose(code: \(code.rawValue), reason: \(reason.map { LogSafeText.bounded($0) } ?? "nil"))"
    }
}

/// An open session with a realtime model, from ``RouterRealtime/connect(_:idToken:protocols:timeout:)``.
///
/// Read with ``frames`` or ``receive()``, and write with `send`. The session is billed until it
/// closes, so call ``close(code:reason:)`` when you are done. Releasing the last reference closes
/// it too, but a task still reading from the session holds one.
///
/// Keep reading while the session is open: a close by the server is noticed only by reading, and
/// comes after any frames that are still unread. A message over 16 MiB ends the session.
public final class RouterRealtimeSession: Sendable {

    /// The model ID the session was opened with.
    public let model: String
    /// The address the session is connected to. Never holds a credential.
    public let url: URL
    /// The model's catalog block: its wire format, transport, billing unit and session cap.
    public let connection: RouterRealtimeConnection
    /// The WebSocket subprotocol the server selected, or `nil` when it selected none.
    public let subprotocol: String?
    /// The `X-Comfy-Request-Id` of the upgrade, to quote in a support request.
    public let requestId: String?

    private let channel: RouterRealtimeChannel

    internal init(
        model: String,
        url: URL,
        connection: RouterRealtimeConnection,
        subprotocol: String?,
        requestId: String?,
        channel: RouterRealtimeChannel
    ) {
        self.model = model
        self.url = url
        self.connection = connection
        self.subprotocol = subprotocol
        self.requestId = requestId
        self.channel = channel
    }

    /// How the session ended, or `nil` while it is open. When both sides close, the first wins.
    public var closeInfo: RouterRealtimeClose? { channel.closeInfo }

    /// Sends a text message, for a session whose wire format is `json`.
    ///
    /// - Throws: ``ComfyError/network(underlying:)`` holding a ``RouterRealtimeClose`` once the
    ///   session is known to have ended, ``ComfyError/cancelled`` when the task is cancelled (the
    ///   message may still be sent), or another transport ``ComfyError``.
    public func send(_ text: String) async throws {
        try await channel.send(.text(text))
    }

    /// Sends a binary message, for a session whose wire format is `msgpack`.
    ///
    /// - Throws: As ``send(_:)-(String)``.
    public func send(_ data: Data) async throws {
        try await channel.send(.data(data))
    }

    /// Waits for the next message.
    ///
    /// Cancelling the calling task stops the wait without closing the session, and loses no
    /// message: one that arrives later goes to the next call.
    ///
    /// - Returns: The message, or `nil` once the session has ended **for any reason**, a lost
    ///   connection included. Read ``closeInfo`` to tell a normal end from a failure.
    /// - Throws: ``ComfyError/cancelled`` when the calling task is cancelled.
    public func receive() async throws -> RouterRealtimeFrame? {
        try await channel.receive()
    }

    /// The session's messages, ending when the session does.
    ///
    /// The loop ends the same way however the session ended, so check ``closeInfo`` after it.
    /// Each message goes to one reader: two loops over one session share its messages.
    public var frames: Frames { Frames(session: self) }

    /// Closes the session. Does nothing when it has already ended.
    ///
    /// Always closes, so billing stops whatever the arguments: a code that may not be sent, such
    /// as `1006`, is replaced by `1000`, and a reason is cut to the 123 UTF-8 bytes that fit.
    public func close(code: RouterRealtimeCloseCode = .normal, reason: String? = nil) {
        channel.close(code: code, reason: reason)
    }

    /// The messages of a ``RouterRealtimeSession``, as an async sequence.
    public struct Frames: AsyncSequence, Sendable {
        public typealias Element = RouterRealtimeFrame

        fileprivate let session: RouterRealtimeSession

        public func makeAsyncIterator() -> Iterator { Iterator(session: session) }

        /// Reads one message at a time from the session.
        public struct Iterator: AsyncIteratorProtocol {
            fileprivate let session: RouterRealtimeSession

            /// The next message, or `nil` once the session has ended.
            public mutating func next() async throws -> RouterRealtimeFrame? {
                try await session.receive()
            }
        }
    }
}
