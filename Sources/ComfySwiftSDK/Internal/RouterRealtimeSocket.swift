import Foundation

/// What a realtime socket reports about itself. `opened` arrives at most once, and `completed`
/// is always last.
internal enum RouterRealtimeSocketEvent: Sendable {
    case opened(subprotocol: String?, response: HTTPURLResponse?)
    /// A close frame arrived. `code` is as sent, already corrected for ``RouterRealtimeCloseFrame``.
    case closed(code: Int, reason: Data?)
    case completed(response: HTTPURLResponse?, error: (any Error)?)
}

/// One WebSocket, reduced to what a realtime session needs.
///
/// A protocol because `URLProtocol` does not intercept WebSocket tasks: this is the only seam
/// at which the session logic can be tested without a server.
internal protocol RouterRealtimeSocket: AnyObject, Sendable {
    /// Sends the upgrade. Called at most once.
    func start(onEvent: @escaping @Sendable (RouterRealtimeSocketEvent) -> Void)
    func send(_ frame: RouterRealtimeFrame, completion: @escaping @Sendable ((any Error)?) -> Void)
    func receive(completion: @escaping @Sendable (Result<RouterRealtimeFrame, any Error>) -> Void)
    /// Ends the socket in any state, before or during the handshake included. Safe to repeat.
    func close(code: Int, reason: Data?)
}

/// Undoes how `URLSession` reports the close codes it has no name for.
///
/// Measured on macOS 15: a server's `1012` arrives as `1005` ("no status") with the whole frame
/// payload, the two code bytes included, as the reason. A genuine `1005` has no payload at all,
/// so the two cannot be confused.
internal enum RouterRealtimeCloseFrame {
    internal static func decode(code: Int, reason: Data?) -> (code: Int, reason: Data?) {
        guard code == RouterRealtimeCloseCode.noStatusReceived.rawValue,
              let reason, reason.count >= 2 else { return (code, reason) }
        let bytes = [UInt8](reason)
        return (Int(bytes[0]) << 8 | Int(bytes[1]), Data(bytes.dropFirst(2)))
    }
}

/// The production socket: one `URLSessionWebSocketTask` on the client's shared session.
internal final class URLSessionRealtimeSocket: RouterRealtimeSocket {

    /// The largest message accepted, in place of `URLSession`'s 1 MiB.
    ///
    /// A `websocket_media_frames` session carries whole images in one message, and an oversized
    /// message does not fail alone: it ends the billed session. 16 MiB leaves room for an
    /// uncompressed 1080p RGBA frame (8 MiB) while still bounding what a server can make the
    /// app hold.
    internal static let maximumMessageSize = 16 * 1024 * 1024

    private let task: URLSessionWebSocketTask

    internal init(session: URLSession, request: URLRequest) {
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maximumMessageSize
    }

    internal func start(onEvent: @escaping @Sendable (RouterRealtimeSocketEvent) -> Void) {
        // A task delegate rather than a session one: the session is shared, and a task lets go
        // of its delegate when it completes, where a session holds its own until invalidated.
        task.delegate = RouterRealtimeSocketDelegate(onEvent: onEvent)
        task.resume()
    }

    internal func send(
        _ frame: RouterRealtimeFrame,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) {
        switch frame {
        case .text(let text): task.send(.string(text), completionHandler: completion)
        case .data(let data): task.send(.data(data), completionHandler: completion)
        }
    }

    internal func receive(
        completion: @escaping @Sendable (Result<RouterRealtimeFrame, any Error>) -> Void
    ) {
        task.receive { [weak self] result in
            switch result {
            case .success(.string(let text)): completion(.success(.text(text)))
            case .success(.data(let data)): completion(.success(.data(data)))
            // A message kind this SDK predates. Skipped, since it cannot be represented.
            case .success: self?.receive(completion: completion)
            case .failure(let error): completion(.failure(error))
            }
        }
    }

    internal func close(code: Int, reason: Data?) {
        task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: reason)
    }
}

/// Turns one task's delegate callbacks into ``RouterRealtimeSocketEvent``s.
internal final class RouterRealtimeSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {

    private let onEvent: @Sendable (RouterRealtimeSocketEvent) -> Void
    private let lock = NSLock()
    private var challengeResponse: HTTPURLResponse?

    internal init(onEvent: @escaping @Sendable (RouterRealtimeSocketEvent) -> Void) {
        self.onEvent = onEvent
    }

    internal func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol subprotocol: String?
    ) {
        onEvent(.opened(subprotocol: subprotocol, response: webSocketTask.response as? HTTPURLResponse))
    }

    internal func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let frame = RouterRealtimeCloseFrame.decode(code: closeCode.rawValue, reason: reason)
        onEvent(.closed(code: frame.code, reason: frame.reason))
    }

    internal func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let refused = challengeResponse
        lock.unlock()
        onEvent(.completed(response: refused ?? task.response as? HTTPURLResponse, error: error))
    }

    /// Refuses every redirect: the upgrade would be re-sent to the new address with the
    /// credential header still attached. The `3xx` itself becomes the answer.
    internal func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    /// Stops a `401` with a `WWW-Authenticate: Basic` header from sending a second upgrade.
    ///
    /// Every other disposition does send one, `.rejectProtectionSpace` included. Cancelling also
    /// drops `task.response`, so the refusal is kept from the challenge.
    internal func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let response = challenge.failureResponse as? HTTPURLResponse,
              !challenge.protectionSpace.isProxy() else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        lock.lock()
        challengeResponse = response
        lock.unlock()
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
