//
//  RouterRealtimeTests.swift
//  ComfySwiftSDKTests
//
//  Opening, using and closing a realtime session, against a scripted socket. The catalog read goes
//  through the URLProtocol stub; `URLProtocol` does not intercept WebSocket tasks, so the socket
//  itself is a fake here and a real one in `RouterRealtimeLoopbackTests`.
//

import Testing
import Foundation
@testable import ComfySwiftSDK

private let apiKey = "secret-api-key"
private let idToken = "eyJhbGci.eyJzdWIi.c2ln_-"

private final class FakeSocket: RouterRealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var onEvent: (@Sendable (RouterRealtimeSocketEvent) -> Void)?
    private var readers: [@Sendable (Result<RouterRealtimeFrame, any Error>) -> Void] = []
    private var _sent: [RouterRealtimeFrame] = []
    private var _closes: [(code: Int, reason: String?)] = []
    private let onStart: @Sendable (FakeSocket) -> Void
    private let sendError: (any Error)?

    init(sendError: (any Error)? = nil, onStart: @escaping @Sendable (FakeSocket) -> Void) {
        self.sendError = sendError
        self.onStart = onStart
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var sent: [RouterRealtimeFrame] { locked { _sent } }
    var closes: [(code: Int, reason: String?)] { locked { _closes } }
    var pendingReads: Int { locked { readers.count } }

    func start(onEvent: @escaping @Sendable (RouterRealtimeSocketEvent) -> Void) {
        locked { self.onEvent = onEvent }
        onStart(self)
    }
    func send(_ frame: RouterRealtimeFrame, completion: @escaping @Sendable ((any Error)?) -> Void) {
        locked { _sent.append(frame) }
        completion(sendError)
    }
    func receive(completion: @escaping @Sendable (Result<RouterRealtimeFrame, any Error>) -> Void) {
        locked { readers.append(completion) }
    }
    func close(code: Int, reason: Data?) {
        locked { _closes.append((code, reason.map { String(decoding: $0, as: UTF8.self) })) }
    }

    func emit(_ event: RouterRealtimeSocketEvent) { locked { onEvent }?(event) }

    func accept(_ subprotocol: String? = "comfy-realtime.v1") {
        emit(.opened(subprotocol: subprotocol, response: response(101, ["X-Comfy-Request-Id": "rid-open"])))
    }
    func refuse(_ status: Int, _ headers: [String: String] = [:]) {
        emit(.completed(response: response(status, headers), error: URLError(.badServerResponse)))
    }
    func failRead() { locked { readers.removeFirst() }(.failure(URLError(.unknown))) }
    func deliver(_ frame: RouterRealtimeFrame) { locked { readers.removeFirst() }(.success(frame)) }

    /// The order `URLSession` was measured to use: the read fails first, then the code arrives.
    func serverClose(code: Int?, reason: String? = nil) {
        let dropped = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN))
        for reader in locked({ defer { readers = [] }; return readers }) { reader(.failure(dropped)) }
        if let code { emit(.closed(code: code, reason: reason.map { Data($0.utf8) })) }
        emit(.completed(response: response(101), error: code == nil ? dropped : nil))
    }

    private func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.comfy.org/v2/rt")!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: headers
        )!
    }
}

/// Hands out sockets and records the upgrades they were made for.
private final class Factory: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let make: @Sendable (Int) -> FakeSocket

    init(_ make: @escaping @Sendable (Int) -> FakeSocket) { self.make = make }
    convenience init(script: @escaping @Sendable (FakeSocket) -> Void) {
        self.init { _ in FakeSocket(onStart: script) }
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    func socket(_ request: URLRequest) -> any RouterRealtimeSocket {
        lock.lock(); defer { lock.unlock() }
        let socket = make(_requests.count)
        _requests.append(request)
        return socket
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    func raise() { lock.lock(); _count += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func isCancelled(_ error: ComfyError?) -> Bool { if case .cancelled? = error { true } else { false } }
private func isTimeout(_ error: ComfyError?) -> Bool { if case .timeout? = error { true } else { false } }
private func router(_ error: ComfyError?) -> RouterError? { if case .router(let e)? = error { e } else { nil } }

@Suite("RouterRealtime — connect", .serialized)
struct RouterRealtimeConnectTests {

    /// Answers the catalog read, with a `401` for `authorization` when one is given, and the token
    /// endpoint.
    private func stubCatalog(
        auth: [String] = ["x-api-key", "comfy-realtime.v1", "comfy-bearer"],
        refusing authorization: String? = nil,
        _ refused: Flag = Flag()
    ) throws {
        let body = try JSONSerialization.data(withJSONObject: ["realtime": [
            "connect_url": "/v2/rt", "method": "GET", "transport": "websocket", "wire_format": "json",
            "auth": auth, "billing_unit": "per_second", "max_session_seconds": 120,
        ] as [String: Any]])
        let refreshed = Data(#"{"access_token":"new-token","refresh_token":"r2","expires_in":900}"#.utf8)
        TestURLProtocol.install { request in
            let isCatalog = request.url!.path.hasPrefix("/v2/models/")
            let isRefused = isCatalog && authorization != nil
                && request.value(forHTTPHeaderField: "Authorization") == authorization
            if isRefused { refused.raise() }
            return (HTTPURLResponse(url: request.url!, statusCode: isRefused ? 401 : 200, httpVersion: nil, headerFields: nil)!,
                    isCatalog ? body : refreshed)
        }
    }

    private func connect(
        _ factory: Factory,
        credential: ComfyCredential = .apiKey(apiKey),
        idToken: String? = nil,
        protocols: [String] = [],
        timeout: TimeInterval = 30
    ) async throws -> RouterRealtimeSession {
        let session = TestURLProtocol.makeStubSession()
        let transport = RouterTransport(
            session: session, baseURL: RouterModels.defaultBaseURL,
            transport: Transport(
                session: session, baseURL: URL(string: "https://cloud.comfy.org")!, credential: credential
            )
        )
        return try await RouterRealtime(transport: transport, makeSocket: { factory.socket($0) })
            .connect("google/genie-4", idToken: idToken, protocols: protocols, timeout: timeout)
    }

    private func failure(
        _ factory: Factory, credential: ComfyCredential = .apiKey(apiKey), idToken: String? = nil,
        protocols: [String] = [], timeout: TimeInterval = 30
    ) async -> ComfyError? {
        await #expect(throws: ComfyError.self) {
            _ = try await connect(
                factory, credential: credential, idToken: idToken, protocols: protocols, timeout: timeout
            )
        }
    }

    @Test func success_describes_the_session() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let factory = Factory { $0.accept() }

        let session = try await connect(factory, timeout: 90)

        #expect(session.model == "google/genie-4")
        #expect(session.url.absoluteString == "wss://api.comfy.org/v2/rt")
        #expect(session.connection.wireFormat == "json")
        #expect(session.connection.maxSessionSeconds == 120)
        #expect(session.subprotocol == "comfy-realtime.v1")
        #expect(session.requestId == "rid-open")
        #expect(session.closeInfo == nil)
        let request = try #require(factory.requests.first)
        #expect(request.value(forHTTPHeaderField: "X-API-Key") == apiKey)
        #expect(request.timeoutInterval == 90)
        #expect(factory.requests.count == 1)
    }

    @Test(arguments: [
        (400, "invalid_input"), (402, "insufficient_credits"), (403, "forbidden"), (404, "model_not_found"),
        (409, "invalid_input"), (429, "concurrency_limit_exceeded"), (429, "rate_limited"),
        (500, "internal_error"), (503, "service_unavailable"),
    ])
    func refusal_is_typed_and_sent_once(status: Int, type: String) async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let factory = Factory {
            $0.refuse(status, ["X-Comfy-Error-Type": type, "X-Comfy-Request-Id": "rid-9", "Retry-After": "7"])
        }

        let error = await failure(factory)

        let refusal = try #require(router(error))
        #expect(refusal.httpStatus == status)
        #expect(refusal.errorType == RouterErrorType(rawValue: type))
        #expect(refusal.requestId == "rid-9")
        #expect(refusal.retryAfter == 7)
        #expect(factory.requests.count == 1)
        #expect(!String(reflecting: error).contains(apiKey))
    }

    @Test func redirect_is_a_refusal() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let factory = Factory { $0.refuse(302, ["Location": "https://evil.test/"]) }
        #expect(router(await failure(factory))?.httpStatus == 302)
        #expect(factory.requests.count == 1)
    }

    @Test func transport_failure_is_translated_without_user_info() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let leaky = URLError(.cannotConnectToHost, userInfo: ["request": "X-API-Key: \(apiKey)"])
        let factory = Factory { $0.emit(.completed(response: nil, error: leaky)) }

        let error = await failure(factory)

        guard case .network(let underlying)? = error else {
            Issue.record("expected .network")
            return
        }
        #expect((underlying as? URLError)?.code == .cannotConnectToHost)
        #expect(!String(describing: underlying).contains(apiKey))
        #expect(!String(reflecting: error).contains(apiKey))
        #expect(factory.requests.count == 1)
    }

    @Test(arguments: [nil, "other", "comfy-bearer.\(idToken)"] as [String?])
    func wrong_subprotocol_closes_and_throws(selected: String?) async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let closed = Flag()
        let sockets = Factory { _ in
            FakeSocket { socket in
                socket.accept(selected)
                Task {
                    if await eventually({ socket.closes.first?.code == 1002 }) { closed.raise() }
                }
            }
        }

        let error = await failure(sockets, idToken: idToken, protocols: ["other"])

        guard case .unknown(let underlying)? = error else {
            Issue.record("expected .unknown")
            return
        }
        #expect((underlying as? RouterInvalidResponseError)?.route == "realtime")
        #expect(!String(reflecting: error).contains(idToken))
        #expect(await eventually { closed.count == 1 })
    }

    @Test func unlisted_subprotocol_accepts_none_or_the_callers_own() async throws {
        try stubCatalog(auth: ["x-api-key"])
        defer { TestURLProtocol.uninstall() }
        #expect(try await connect(Factory { $0.accept(nil) }).subprotocol == nil)
        #expect(try await connect(Factory { $0.accept("mine") }, protocols: ["mine"]).subprotocol == "mine")
        #expect(await failure(Factory { $0.accept("theirs") }) != nil)
    }

    @Test func timeout_closes_the_socket() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let kept = FakeSocket { _ in }
        #expect(isTimeout(await failure(Factory { _ in kept }, timeout: 1)))
        #expect(kept.closes.map(\.code) == [1000])
    }

    @Test func cancellation_closes_the_socket_even_if_it_then_opens() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let started = Flag()
        let kept = FakeSocket { _ in started.raise() }
        let task = Task { await failure(Factory { _ in kept }) }
        #expect(await eventually { started.count == 1 })
        task.cancel()
        #expect(isCancelled(await task.value))
        kept.accept()
        #expect(kept.closes.map(\.code) == [1000])
    }

    private func refreshable(_ refreshes: Flag) -> ComfyCredential {
        .oauthRefreshable(
            tokenProvider: { refreshes.count == 0 ? "old-token" : "new-token" },
            refreshProvider: { "r1" },
            tokenStore: { _ in refreshes.raise() },
            expiryProvider: { Date().addingTimeInterval(3600) }
        )
    }

    @Test func credential_401_refreshes_once() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let refreshes = Flag()
        let factory = Factory { attempt in
            FakeSocket { attempt == 0 ? $0.refuse(401) : $0.accept() }
        }
        _ = try await connect(factory, credential: refreshable(refreshes))
        #expect(refreshes.count == 1)
        #expect(factory.requests.map { $0.value(forHTTPHeaderField: "Authorization") }
            == ["Bearer old-token", "Bearer new-token"])

        let stillRefused = Factory { $0.refuse(401) }
        guard case .authExpired? = await failure(stillRefused, credential: refreshable(Flag())) else {
            Issue.record("expected .authExpired")
            return
        }
        #expect(stillRefused.requests.count == 2)
    }

    /// A second upgrade here would open a session billed to the new account.
    @Test func credential_401_after_a_new_sign_in_is_not_retried() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        func token(_ fam: String) -> String {
            "header.\(Data(#"{"fam":"\#(fam)"}"#.utf8).base64EncodedString()).sig"
        }
        let (old, new) = (token("A"), token("B"))
        let signedInAgain = Flag()
        let refreshes = Flag()
        let factory = Factory { attempt in
            FakeSocket {
                signedInAgain.raise()
                if attempt == 0 { $0.refuse(401) } else { $0.accept() }
            }
        }
        let error = await failure(factory, credential: .oauthRefreshable(
            tokenProvider: { signedInAgain.count == 0 ? old : new },
            refreshProvider: { refreshes.raise(); return "r1" },
            tokenStore: { _ in },
            expiryProvider: { Date().addingTimeInterval(3600) }
        ))
        #expect(isCancelled(error))
        #expect(factory.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer \(old)"])
        #expect(refreshes.count == 0)
    }

    /// The upgrade must carry the refreshed token, not the one the catalog has just refused.
    @Test(arguments: [nil, idToken] as [String?])
    func credential_401_from_the_catalog_refreshes_once(idToken: String?) async throws {
        let refused = Flag()
        try stubCatalog(refusing: "Bearer old-token", refused)
        defer { TestURLProtocol.uninstall() }
        let refreshes = Flag()
        let factory = Factory { $0.accept() }

        _ = try await connect(factory, credential: refreshable(refreshes), idToken: idToken)

        #expect(refused.count == 1)
        #expect(refreshes.count == 1)
        #expect(factory.requests.map { $0.value(forHTTPHeaderField: "Authorization") }
            == [idToken == nil ? "Bearer new-token" : nil])
    }

    @Test func refused_id_token_refreshes_nothing() async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let refreshes = Flag()
        let factory = Factory { $0.refuse(401, ["X-Comfy-Error-Type": "unauthorized"]) }
        guard case .authInvalid? = await failure(
            factory, credential: refreshable(refreshes), idToken: idToken
        ) else {
            Issue.record("expected .authInvalid")
            return
        }
        #expect(refreshes.count == 0)
        #expect(factory.requests.count == 1)
    }

    /// Where in `connect` the refresh is needed: before the catalog read, or after a refused upgrade.
    @Test(arguments: [true, false], [true, false])
    func stalled_refresh_holds_neither_the_timeout_nor_a_cancellation(
        nearExpiry: Bool, cancels: Bool
    ) async throws {
        try stubCatalog()
        defer { TestURLProtocol.uninstall() }
        let started = Flag()
        let stored = Flag()
        let gate = RouterRealtimeOneShot<String>()
        let session = TestURLProtocol.makeStubSession()
        let shared = Transport(
            session: session, baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .oauthRefreshable(
                tokenProvider: { "old-token" },
                refreshProvider: { started.raise(); return try await gate.value() },
                tokenStore: { _ in stored.raise() },
                expiryProvider: { Date().addingTimeInterval(nearExpiry ? 0 : 3600) }
            )
        )
        let factory = Factory { $0.refuse(401) }
        let realtime = RouterRealtime(
            transport: RouterTransport(
                session: session, baseURL: RouterModels.defaultBaseURL, transport: shared
            ),
            makeSocket: { factory.socket($0) }
        )
        // Lets the refresh go if `connect` is still stuck on it, so a regression fails, not hangs.
        let rescue = Task {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            gate.settle(.success("r1"))
        }
        defer { rescue.cancel() }

        let connecting = Task {
            await #expect(throws: ComfyError.self) {
                _ = try await realtime.connect("google/genie-4", timeout: cancels ? 30 : 1)
            }
        }
        #expect(await eventually { started.count == 1 })
        if cancels { connecting.cancel() }
        let error = await connecting.value
        #expect(cancels ? isCancelled(error) : isTimeout(error))
        #expect(stored.count == 0)
        #expect(factory.requests.count == (nearExpiry ? 0 : 1))
        #expect(await shared.refreshWaiters.isEmpty)

        // The refresh outlives the caller that started it, and the next caller joins it.
        let refusals = Flag()
        let joining = Task {
            try await shared.withAuthRetry {
                if refusals.count == 0 { refusals.raise(); throw ComfyError.authInvalid }
            }
        }
        #expect(await eventually { refusals.count == 1 })
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.settle(.success("r1"))
        try await joining.value
        #expect(started.count == 1)
        #expect(stored.count == 1)
    }

    @Test(arguments: [0, -1, .infinity, .nan] as [TimeInterval])
    func bad_timeout_sends_nothing(timeout: TimeInterval) async {
        let reads = Flag()
        TestURLProtocol.install { _ in reads.raise(); throw URLError(.badURL) }
        defer { TestURLProtocol.uninstall() }
        let factory = Factory { $0.accept() }
        guard case .serverRejected(.other("invalid_timeout"))? = await failure(factory, timeout: timeout) else {
            Issue.record("expected invalid_timeout")
            return
        }
        #expect(reads.count == 0)
        #expect(factory.requests.isEmpty)
    }
}

@Suite("RouterRealtime — open session")
struct RouterRealtimeSessionTests {

    private func open(sendError: (any Error)? = nil) async throws -> (RouterRealtimeSession, FakeSocket) {
        let socket = FakeSocket(sendError: sendError) { $0.accept() }
        let channel = RouterRealtimeChannel(socket: socket)
        let opened = try await channel.open()
        return (RouterRealtimeSession(
            model: "a/b", url: URL(string: "wss://api.comfy.org/v2/rt")!,
            connection: RouterRealtimeConnection(
                connectURL: "/v2/rt", method: "GET", transport: "websocket", wireFormat: "json",
                auth: [], billingUnit: "per_second", maxSessionSeconds: 1
            ),
            subprotocol: opened.subprotocol, requestId: opened.requestId, channel: channel
        ), socket)
    }

    @Test func sends_text_and_data() async throws {
        let (session, socket) = try await open()
        try await session.send("{}")
        try await session.send(Data([1, 2]))
        #expect(socket.sent == [.text("{}"), .data(Data([1, 2]))])
    }

    @Test func send_failure_is_translated() async throws {
        let (session, _) = try await open(sendError: URLError(.networkConnectionLost))
        let error = await #expect(throws: ComfyError.self) { try await session.send("x") }
        guard case .offline? = error else { Issue.record("expected .offline"); return }
    }

    @Test(arguments: [(1000, 1000), (1008, 1008), (1011, 1011), (1012, 1012), (nil, 1006)] as [(Int?, Int)])
    func frames_end_with_the_close_code(sent: Int?, expected: Int) async throws {
        let (session, socket) = try await open()
        let reader = Task {
            var frames: [RouterRealtimeFrame] = []
            for try await frame in session.frames { frames.append(frame) }
            return frames
        }
        // Required, not expected: `deliver` traps without a waiting read.
        try #require(await eventually { socket.pendingReads == 1 })
        socket.deliver(.text("a"))
        try #require(await eventually { socket.pendingReads == 1 })
        socket.deliver(.data(Data([9])))
        #expect(await eventually { socket.pendingReads == 1 })
        socket.serverClose(code: sent, reason: sent == nil ? nil : "why\nnot")

        #expect(try await reader.value == [.text("a"), .data(Data([9]))])
        let close = try #require(session.closeInfo)
        #expect(close.code.rawValue == expected)
        #expect(close.reason == (sent == nil ? nil : "why\nnot"))
        #expect(!close.description.contains("\n"))
        #expect(try await session.receive() == nil)

        let error = await #expect(throws: ComfyError.self) { try await session.send("late") }
        guard case .network(let underlying)? = error else { Issue.record("expected .network"); return }
        #expect(underlying as? RouterRealtimeClose == close)
        // A session the server ended is not closed a second time.
        session.close()
        #expect(socket.closes.isEmpty)
        #expect(session.closeInfo == close)
    }

    @Test func local_close_releases_a_waiting_reader() async throws {
        let (session, socket) = try await open()
        let reader = Task { try await session.receive() }
        #expect(await eventually { socket.pendingReads == 1 })
        session.close(reason: "done")
        session.close(code: .policyViolation)
        #expect(try await reader.value == nil)
        #expect(session.closeInfo == RouterRealtimeClose(code: .normal, reason: "done"))
        #expect(socket.closes.map(\.code) == [1000])
        #expect(socket.closes.first?.reason == "done")
    }

    @Test func unsendable_close_arguments_still_close() async throws {
        for code in [0, 999, 1005, 1006, 1015, 5000, -1] {
            let (session, socket) = try await open()
            session.close(code: RouterRealtimeCloseCode(rawValue: code), reason: String(repeating: "é", count: 99))
            #expect(socket.closes.map(\.code) == [1000])
            #expect(socket.closes.first?.reason == String(repeating: "é", count: 61))
        }
    }

    @Test func cancelled_receive_keeps_the_session_and_the_message() async throws {
        let (session, socket) = try await open()
        let reader = Task { await #expect(throws: ComfyError.self) { _ = try await session.receive() } }
        try #require(await eventually { socket.pendingReads == 1 })
        reader.cancel()
        #expect(isCancelled(await reader.value))
        #expect(session.closeInfo == nil)
        socket.deliver(.text("kept"))
        #expect(try await session.receive() == .text("kept"))
        #expect(socket.pendingReads == 0)
    }

    @Test func failed_read_on_a_live_socket_does_not_stop_later_reads() async throws {
        let (session, socket) = try await open()
        let first = Task { try await session.receive() }
        try #require(await eventually { socket.pendingReads == 1 })
        socket.failRead()
        let second = Task { try await session.receive() }
        try #require(await eventually { socket.pendingReads == 1 })
        socket.deliver(.text("a"))
        #expect(try await first.value == .text("a"))
        try #require(await eventually { socket.pendingReads == 1 })
        socket.deliver(.text("b"))
        #expect(try await second.value == .text("b"))
    }

    @Test func dropping_the_session_closes_the_socket() async throws {
        // In a function of its own, so nothing here still holds the session afterwards.
        func openThenDrop() async throws -> FakeSocket {
            let (session, socket) = try await open()
            // A read left outstanding must not keep the session alive.
            let reader = Task { _ = try? await session.receive() }
            #expect(await eventually { socket.pendingReads == 1 })
            reader.cancel()
            await reader.value
            #expect(socket.closes.isEmpty)
            return socket
        }
        let socket = try await openThenDrop()
        #expect(await eventually { socket.closes.map(\.code) == [1000] })
    }

    @Test func unnamed_close_codes_are_recovered() {
        func decode(_ code: Int, _ bytes: [UInt8]?) -> (code: Int, reason: Data?) {
            RouterRealtimeCloseFrame.decode(code: code, reason: bytes.map { Data($0) })
        }
        #expect(decode(1005, [0x03, 0xF4, 0x68, 0x69]) == (1012, Data("hi".utf8)))
        #expect(decode(1005, [0x03, 0xF4]) == (1012, Data()))
        #expect(decode(1005, nil) == (1005, nil))
        #expect(decode(1005, []) == (1005, Data()))
        #expect(decode(1008, [0x03, 0xF4]) == (1008, Data([0x03, 0xF4])))
    }
}
