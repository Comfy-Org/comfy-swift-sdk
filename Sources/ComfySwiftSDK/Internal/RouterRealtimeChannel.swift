import Foundation

/// A value that arrives once, from whichever of several callbacks gets there first.
///
/// Cancelling the awaiting task settles it with ``ComfyError/cancelled``.
internal final class RouterRealtimeOneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var continuation: CheckedContinuation<Value, any Error>?

    internal var isSettled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    /// Returns whether this call decided the outcome.
    @discardableResult
    internal func settle(_ result: Result<Value, any Error>) -> Bool {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return false
        }
        self.result = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
        return true
    }

    /// Awaits the outcome. Called once per instance.
    internal func value() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            settle(.failure(ComfyError.cancelled))
        }
    }
}

/// Drives one ``RouterRealtimeSocket`` from upgrade to close.
///
/// Owns every rule that does not depend on `URLSession`. The socket's callbacks hold this
/// weakly, so releasing the last reference closes the socket and stops the billing.
internal final class RouterRealtimeChannel: @unchecked Sendable {

    internal struct Opened: Sendable {
        internal let subprotocol: String?
        internal let requestId: String?
    }

    private let socket: any RouterRealtimeSocket
    private let opening = RouterRealtimeOneShot<Opened>()

    private let lock = NSLock()
    // All guarded by `lock`.
    private var closure: RouterRealtimeClose?
    private var hasEnded = false
    private var isReceiving = false
    private var waiters: [RouterRealtimeOneShot<RouterRealtimeFrame?>] = []
    /// A frame whose receiver was cancelled before it arrived, kept for the next one.
    private var unclaimed: RouterRealtimeFrame?

    internal init(socket: any RouterRealtimeSocket) {
        self.socket = socket
    }

    deinit {
        if closure == nil { socket.close(code: RouterRealtimeCloseCode.normal.rawValue, reason: nil) }
    }

    /// Why the session ended, or `nil` while it is open.
    internal var closeInfo: RouterRealtimeClose? { locked { closure } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Opening

    /// Sends the upgrade and returns once the server has accepted it.
    ///
    /// Any failure, cancellation included, closes the socket before it is thrown.
    internal func open() async throws -> Opened {
        guard !Task.isCancelled else { throw ComfyError.cancelled }
        socket.start { [weak self] event in self?.handle(event) }
        do {
            return try await opening.value()
        } catch {
            close()
            throw error
        }
    }

    private func handle(_ event: RouterRealtimeSocketEvent) {
        switch event {
        case .opened(let subprotocol, let response):
            let headers = response.map(RouterTransport.headerFields(of:)) ?? [:]
            opening.settle(.success(Opened(
                subprotocol: subprotocol.flatMap { $0.isEmpty ? nil : $0 },
                requestId: RouterErrorMapping.successMetadata(headers: headers).requestId
            )))
        case .closed(let code, let reason):
            locked { recordClose(code: RouterRealtimeCloseCode(rawValue: code), reason: reason) }
        case .completed(let response, let error):
            // Checked first: translating the routine end of an open session would log a failure.
            if !opening.isSettled {
                opening.settle(.failure(Self.handshakeError(response: response, error: error)))
            }
            end()
        }
    }

    /// The error for a handshake that ended without a `101`.
    ///
    /// `URLSession` does not expose a refusal's body, so the status and headers are all there is.
    internal static func handshakeError(response: HTTPURLResponse?, error: (any Error)?) -> ComfyError {
        guard let response, response.statusCode >= 300 else {
            return translate(error ?? URLError(.badServerResponse))
        }
        if response.statusCode == 401, RouterTransport.isUnauthorizedCredential(response) {
            return .authInvalid
        }
        let refusal = RouterErrorMapping.routerError(
            status: response.statusCode,
            headers: RouterTransport.headerFields(of: response),
            body: Data(),
            idempotencyKey: nil
        )
        SDKLog.routerRealtimeRefused(status: response.statusCode, errorType: refusal.errorType)
        return .router(refusal)
    }

    /// ``Transport/translate(_:)`` on a copy without `userInfo`, which can hold the upgrade
    /// request and so the credential in its headers.
    internal static func translate(_ error: any Error) -> ComfyError {
        if let error = error as? ComfyError { return error }
        let bridged = error as NSError
        if bridged.domain == NSURLErrorDomain {
            return Transport.translate(URLError(URLError.Code(rawValue: bridged.code)))
        }
        return Transport.translate(NSError(domain: bridged.domain, code: bridged.code))
    }

    // MARK: - Closing

    internal func close(code: RouterRealtimeCloseCode = .normal, reason: String? = nil) {
        let code = code.isSendable ? code : .normal
        let reason = reason.map(Self.closeReason)
        let isFirst = locked {
            let isFirst = closure == nil
            recordClose(code: code, reason: reason)
            // Together, so a frame arriving before `end()` cannot be kept for a later receiver.
            hasEnded = true
            unclaimed = nil
            return isFirst
        }
        end()
        if isFirst { socket.close(code: code.rawValue, reason: reason) }
    }

    /// `reason` cut to the 123 UTF-8 bytes a close frame has room for, never inside a character.
    private static func closeReason(_ reason: String) -> Data {
        var kept = Data()
        for character in reason {
            let bytes = String(character).utf8
            guard kept.count + bytes.count <= 123 else { break }
            kept.append(contentsOf: bytes)
        }
        return kept
    }

    /// Keeps the first close only: whichever side closed first is why the session ended.
    /// Requires `lock`.
    private func recordClose(code: RouterRealtimeCloseCode, reason: Data?) {
        guard closure == nil else { return }
        let text = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closure = RouterRealtimeClose(code: code, reason: text.isEmpty ? nil : text)
    }

    /// Marks the session over and releases every receiver.
    private func end() {
        let released = locked {
            recordClose(code: .noCloseFrame, reason: nil)
            hasEnded = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in released { waiter.settle(.success(nil)) }
    }

    // MARK: - Messages

    internal func send(_ frame: RouterRealtimeFrame) async throws {
        guard !Task.isCancelled else { throw ComfyError.cancelled }
        if let closeInfo { throw ComfyError.network(underlying: closeInfo) }
        let sent = RouterRealtimeOneShot<Void>()
        socket.send(frame) { error in
            sent.settle(error.map { .failure($0) } ?? .success(()))
        }
        do {
            try await sent.value()
        } catch ComfyError.cancelled {
            throw ComfyError.cancelled
        } catch {
            // The close explains a failed send better than the socket's own error does.
            throw closeInfo.map { ComfyError.network(underlying: $0) } ?? Self.translate(error)
        }
    }

    /// The next frame, or `nil` once the session has ended.
    internal func receive() async throws -> RouterRealtimeFrame? {
        guard !Task.isCancelled else { throw ComfyError.cancelled }
        let waiter = RouterRealtimeOneShot<RouterRealtimeFrame?>()
        let shouldRead = locked {
            if let frame = unclaimed {
                unclaimed = nil
                waiter.settle(.success(frame))
                return false
            }
            guard !hasEnded else {
                waiter.settle(.success(nil))
                return false
            }
            waiters.append(waiter)
            defer { isReceiving = true }
            return !isReceiving
        }
        if shouldRead { read() }
        do {
            return try await waiter.value()
        } catch {
            // Cancelled. Removed now, so repeated short waits on a quiet session do not pile up.
            locked { waiters.removeAll { $0 === waiter } }
            throw error
        }
    }

    /// Asks the socket for one frame. At most one read is outstanding, so frames keep their order
    /// and an unread session applies back-pressure rather than filling memory.
    private func read() {
        socket.receive { [weak self] result in self?.finishRead(result) }
    }

    private func finishRead(_ result: Result<RouterRealtimeFrame, any Error>) {
        // A read fails only because the connection is over, and it fails just BEFORE the close
        // code is reported. The receivers are left for `end()`, which has the code.
        guard case .success(let frame) = result else {
            // Should the connection survive after all, the next `receive()` reads again.
            locked { isReceiving = false }
            return
        }

        let shouldRead = locked {
            // After a local close the caller has said it is finished; the frame is dropped.
            guard !hasEnded else {
                isReceiving = false
                return false
            }
            var isClaimed = false
            while !isClaimed, !waiters.isEmpty {
                // `false` when that receiver was cancelled first: offer it to the next one.
                isClaimed = waiters.removeFirst().settle(.success(frame))
            }
            if !isClaimed { unclaimed = frame }
            isReceiving = !waiters.isEmpty
            return isReceiving
        }
        if shouldRead { read() }
    }
}

extension RouterTransport {

    /// Opens a session with `path`: the catalog read, the upgrade, and the check of what the
    /// server selected, all inside one `timeout`.
    internal func realtimeConnect(
        model: String,
        path: ModelPath,
        idToken: String?,
        protocols: [String],
        timeout: TimeInterval,
        makeSocket: @escaping RouterRealtime.SocketFactory
    ) async throws -> RouterRealtimeSession {
        try Self.validateTimeout(timeout)
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))

        let attempt: @Sendable () async throws -> RouterRealtimeSession = {
            var (connection, request) = try await self.realtimeUpgrade(
                path: path, idToken: idToken, protocols: protocols, timeout: timeout
            )
            // Bounds the handshake alone: an open WebSocket task outlives it, idle or not.
            // Without it the session's 60 seconds would cut a longer `timeout` short.
            request.timeoutInterval = timeout
            // A stored refusal must not answer for the server.
            request.cachePolicy = .reloadIgnoringLocalCacheData

            let channel = RouterRealtimeChannel(socket: makeSocket(request))
            let opened = try await channel.open()
            guard !Task.isCancelled else {
                channel.close()
                throw ComfyError.cancelled
            }
            guard RouterRealtimePlan.accepts(
                subprotocol: opened.subprotocol, connection: connection, extras: protocols
            ) else {
                channel.close(code: .protocolError)
                throw Self.invalidResponse(
                    route: "realtime", detail: "the server did not select the offered subprotocol"
                )
            }
            return RouterRealtimeSession(
                model: model, url: request.url ?? self.baseURL, connection: connection,
                subprotocol: opened.subprotocol, requestId: opened.requestId, channel: channel
            )
        }

        return try await Self.withWallClockDeadline(deadline) {
            // A refused ID token is the caller's to replace: refreshing the client's own OAuth
            // session would change nothing about the credential that was refused.
            guard idToken == nil else { return try await attempt() }
            return try await self.transport.withAuthRetry { try await attempt() }
        }
    }
}

extension RouterRealtimePlan {
    /// Whether a session may be used with the subprotocol the server selected.
    ///
    /// When `comfy-realtime.v1` was offered, only that will do. Otherwise nothing, or one of the
    /// caller's own. The bearer entry is never acceptable, since its name is the ID token.
    internal static func accepts(
        subprotocol selected: String?,
        connection: RouterRealtimeConnection,
        extras: [String]
    ) -> Bool {
        if connection.auth.contains(subprotocol) { return selected == subprotocol }
        return selected.map(extras.contains) ?? true
    }
}
