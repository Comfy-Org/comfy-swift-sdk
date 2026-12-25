import Testing
import Foundation
@testable import ComfySwiftSDK

/// A call, and the refresh it shares, stay with the sign-in that started them.
@Suite("Sign-in scope", .serialized)
struct SignInScopeTests {

    typealias EventLog = RefreshOn401Tests.EventLog
    typealias Latch = RefreshOn401Tests.AsyncLatch

    // MARK: - Fixtures

    /// `header.<base64url payload>.sig`; `name` keeps two tokens of one sign-in distinct.
    private static func token(_ fam: String, _ name: String = "1") -> String {
        jwt(#"{"fam":"\#(fam)","jti":"\#(name)"}"#)
    }

    private static func jwt(_ payload: String) -> String {
        let encoded = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "header.\(encoded).sig"
    }

    private static func stored(_ fam: String, _ name: String = "1") -> ComfyStoredTokens {
        ComfyStoredTokens(
            accessToken: token(fam, name),
            refreshToken: "refresh-\(fam)-\(name)",
            expiresAt: Date().addingTimeInterval(900)
        )
    }

    private final class Store: ComfyTokenStore, @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: ComfyStoredTokens?
        private let afterSave: (@Sendable () async -> Void)?

        init(_ tokens: ComfyStoredTokens, afterSave: (@Sendable () async -> Void)? = nil) {
            self.tokens = tokens
            self.afterSave = afterSave
        }

        /// What a new sign-in, or another client, does to the shared store. Synchronous, so a stub
        /// handler can do it in the middle of a request.
        func put(_ new: ComfyStoredTokens?) { lock.withLock { tokens = new } }

        func load() async throws -> ComfyStoredTokens? { lock.withLock { tokens } }

        func save(_ new: ComfyStoredTokens) async throws {
            put(new)
            await afterSave?()
        }

        func clear() async throws { put(nil) }
    }

    /// Blocks the stub's loading thread until opened, so a test can hold the token endpoint. The
    /// bound turns a broken test into a failure rather than a hang.
    private final class Gate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        func open() { semaphore.signal() }
        func wait() { _ = semaphore.wait(timeout: .now() + 10) }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private static func transport(_ store: Store, expiresIn: TimeInterval) -> Transport {
        Transport(
            session: TestURLProtocol.makeStubSession(),
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: ComfyAuth.makeRefreshableCredential(
                store: store,
                initialExpiry: Date().addingTimeInterval(expiresIn)
            )
        )
    }

    private static func respond(
        _ request: URLRequest, _ status: Int, _ body: String = "{}"
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(body.utf8))
    }

    /// The token endpoint's answer to `request`: a rotated pair in the sign-in that was redeemed.
    private static func rotated(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        let fam = redeemed(request).split(separator: "-")[1]
        return respond(request, 200, """
            {"access_token":"\(token(String(fam), "rotated"))","refresh_token":"refresh-\(fam)-rotated","expires_in":900}
            """)
    }

    private static func redeemed(_ request: URLRequest) -> String {
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: OAuthExchangeTests.bodyData(of: request), as: UTF8.self)
        return form.queryItems?.first { $0.name == "refresh_token" }?.value ?? "refresh-none-0"
    }

    private static func isRefresh(_ request: URLRequest) -> Bool { request.url?.path == "/oauth/token" }

    private static func bearer(_ request: URLRequest) -> String {
        String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst("Bearer ".count))
    }

    private static func outcome(_ call: () async throws -> Void) async -> String {
        do {
            try await call()
            return "success"
        } catch {
            return "\(error)"
        }
    }

    /// Time for a just-started call to reach the refresh it has to wait for. If it were too short the
    /// call would find no refresh running and the test would pass without covering the wait, never
    /// fail spuriously.
    private static func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    // MARK: - Shared refresh

    @Test("a call made after a new sign-in does not take the old refresh's token")
    func new_call_does_not_join_saved_old_refresh() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                refreshes.record(Self.redeemed(request))
                return Self.rotated(request)
            }
            sends.record(Self.bearer(request))
            return Self.respond(request, 200)
        }
        defer { TestURLProtocol.uninstall() }

        let saved = Latch()
        let release = Latch()
        let store = Store(Self.stored("A")) {
            saved.signal()
            await release.wait()
        }
        let transport = Self.transport(store, expiresIn: 10)

        let old = Task { await Self.outcome { try await transport.validateAuth() } }
        await saved.wait()
        store.put(Self.stored("B"))
        let new = Task { await Self.outcome { try await transport.validateAuth() } }
        try await Self.settle()
        release.signal()

        #expect(await new.value == "success")
        #expect(await old.value == "success")
        #expect(sends.events.sorted() == [Self.token("A", "rotated"), Self.token("B")].sorted())
        #expect(refreshes.events == ["refresh-A-1"])
    }

    @Test("a call made after a new sign-in does not get the old refresh's authExpired")
    func new_call_survives_failed_old_refresh() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        let refreshStarted = Latch()
        let gate = Gate()
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                let redeemed = Self.redeemed(request)
                refreshes.record(redeemed)
                guard redeemed == "refresh-A-1" else { return Self.rotated(request) }
                refreshStarted.signal()
                gate.wait()
                return Self.respond(request, 400, #"{"error":"invalid_grant"}"#)
            }
            sends.record(Self.bearer(request))
            return Self.respond(request, 200)
        }
        defer { TestURLProtocol.uninstall() }

        let store = Store(Self.stored("A"))
        let transport = Self.transport(store, expiresIn: 10)

        let old = Task { await Self.outcome { try await transport.validateAuth() } }
        await refreshStarted.wait()
        store.put(Self.stored("B"))
        let new = Task { await Self.outcome { try await transport.validateAuth() } }
        try await Self.settle()
        // Waiting, not refreshing alongside the old one.
        #expect(refreshes.events == ["refresh-A-1"])
        gate.open()

        #expect(await new.value == "success")
        // Not `authExpired`: an app that signs out on it would clear the new sign-in.
        #expect(await old.value == "ComfyError.cancelled")
        #expect(sends.events == [Self.token("B", "rotated")])
        #expect(refreshes.events == ["refresh-A-1", "refresh-B-1"])
    }

    @Test("cancelling a call that waits out another sign-in's refresh throws .cancelled")
    func cancelled_while_waiting() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        let refreshStarted = Latch()
        let gate = Gate()
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                let redeemed = Self.redeemed(request)
                refreshes.record(redeemed)
                guard redeemed == "refresh-A-1" else { return Self.rotated(request) }
                refreshStarted.signal()
                gate.wait()
                return Self.respond(request, 400, #"{"error":"invalid_grant"}"#)
            }
            sends.record(Self.bearer(request))
            return Self.respond(request, 200)
        }
        defer { TestURLProtocol.uninstall() }

        let store = Store(Self.stored("A"))
        let transport = Self.transport(store, expiresIn: 10)

        let old = Task { await Self.outcome { try await transport.validateAuth() } }
        await refreshStarted.wait()
        store.put(Self.stored("B"))
        let new = Task { await Self.outcome { try await transport.validateAuth() } }
        try await Self.settle()
        #expect(await transport.refreshWaiters.count == 2)
        new.cancel()

        // At once, while the refresh is still held, and leaving only the old call's waiter.
        #expect(await new.value == "ComfyError.cancelled")
        #expect(await transport.refreshWaiters.count == 1)
        gate.open()
        #expect(await old.value == "ComfyError.cancelled")
        #expect(sends.events.isEmpty)
        #expect(refreshes.events == ["refresh-A-1"])

        // Nothing is left behind: the next call refreshes and sends normally.
        try await transport.validateAuth()
        #expect(sends.events == [Self.token("B", "rotated")])
        #expect(refreshes.events == ["refresh-A-1", "refresh-B-1"])
    }

    // MARK: - 401 retry

    @Test("a 401 after a new sign-in throws .cancelled, with one send and no refresh")
    func unauthorized_after_sign_in() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                refreshes.record(Self.redeemed(request))
                return Self.rotated(request)
            }
            sends.record(Self.bearer(request))
            store.put(Self.stored("B"))
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        let transport = Self.transport(store, expiresIn: 900)
        #expect(await Self.outcome { try await transport.validateAuth() } == "ComfyError.cancelled")
        #expect(sends.events == [Self.token("A")])
        #expect(refreshes.events.isEmpty)
    }

    @Test("a Router run that gets a 401 after a new sign-in is not re-sent")
    func router_run_unauthorized_after_sign_in() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                refreshes.record(Self.redeemed(request))
                return Self.rotated(request)
            }
            sends.record(Self.bearer(request))
            store.put(Self.stored("B"))
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        let client = ComfyCloudClient(
            credential: ComfyAuth.makeRefreshableCredential(
                store: store, initialExpiry: Date().addingTimeInterval(900)
            ),
            config: .comfyIOSRouter,
            projectId: nil,
            session: TestURLProtocol.makeStubSession()
        )
        let outcome = await Self.outcome {
            _ = try await client.models.run("bfl/flux-2-pro", input: ["prompt": "a cat"])
        }
        #expect(outcome == "ComfyError.cancelled")
        #expect(sends.events == [Self.token("A")])
        #expect(refreshes.events.isEmpty)
    }

    @Test("a sign-in between the refresh and the re-send throws .cancelled and sends nothing as it")
    func sign_in_between_refresh_and_resend() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                refreshes.record(Self.redeemed(request))
                return Self.rotated(request)
            }
            sends.record(Self.bearer(request))
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        let saved = Latch()
        let release = Latch()
        let store = Store(Self.stored("A")) {
            saved.signal()
            await release.wait()
        }
        let transport = Self.transport(store, expiresIn: 900)
        let call = Task { await Self.outcome { try await transport.validateAuth() } }
        await saved.wait()
        store.put(Self.stored("B"))
        release.signal()

        #expect(await call.value == "ComfyError.cancelled")
        #expect(sends.events == [Self.token("A")])
        #expect(refreshes.events == ["refresh-A-1"])
    }

    @Test("a sign-in before the refresh reads its token does not hand its tokens to the old call")
    func refresh_that_redeems_the_new_sign_in() async throws {
        let sends = EventLog()
        TestURLProtocol.install { request in
            sends.record(Self.isRefresh(request) ? Self.redeemed(request) : Self.bearer(request))
            return Self.isRefresh(request) ? Self.rotated(request) : Self.respond(request, 200)
        }
        defer { TestURLProtocol.uninstall() }

        let transport = Transport(
            session: TestURLProtocol.makeStubSession(),
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .oauthRefreshable(
                tokenProvider: { Self.token("A") },
                refreshProvider: { "refresh-B-1" },
                tokenStore: { _ in },
                expiryProvider: { nil }
            )
        )
        #expect(await Self.outcome { try await transport.validateAuth() } == "ComfyError.cancelled")
        #expect(sends.events == ["refresh-B-1"])
    }

    @Test("a pair rotated by another client is the same sign-in, so the 401 retry succeeds")
    func rotation_is_not_a_sign_in() async throws {
        let sends = EventLog()
        let refreshes = EventLog()
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            if Self.isRefresh(request) {
                refreshes.record(Self.redeemed(request))
                return Self.rotated(request)
            }
            sends.record(Self.bearer(request))
            guard Self.bearer(request) == Self.token("A") else { return Self.respond(request, 200) }
            store.put(Self.stored("A", "2"))
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        try await Self.transport(store, expiresIn: 900).validateAuth()
        #expect(sends.events == [Self.token("A"), Self.token("A", "rotated")])
        #expect(refreshes.events == ["refresh-A-2"])
    }

    @Test("signing out during a call still ends in authExpired")
    func sign_out_is_auth_expired() async throws {
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            store.put(nil)
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        let transport = Self.transport(store, expiresIn: 900)
        #expect(await Self.outcome { try await transport.validateAuth() } == "ComfyError.authExpired")
    }

    // MARK: - Calls made of several requests

    @Test("a call bound to the old sign-in does not refresh the new one's tokens near expiry")
    func bound_call_does_not_refresh_new_sign_in() async throws {
        let refreshes = EventLog()
        let store = Store(Self.stored("A"))
        let nearExpiry = Flag()
        let transport = Transport(
            session: TestURLProtocol.makeStubSession(),
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .oauthRefreshable(
                tokenProvider: { try await store.load()?.accessToken ?? "" },
                refreshProvider: {
                    refreshes.record("refresh")
                    throw ComfyError.authExpired
                },
                tokenStore: { _ in },
                expiryProvider: { Date().addingTimeInterval(nearExpiry.isSet ? 10 : 900) }
            )
        )
        let outcome = await Self.outcome {
            try await transport.withAuthRetry {
                var request = URLRequest(url: URL(string: "https://cloud.comfy.org/api/queue")!)
                try await transport.applyAuth(to: &request)
                store.put(Self.stored("B"))
                nearExpiry.set()
                try await transport.applyAuth(to: &request)
            }
        }
        #expect(outcome == "ComfyError.cancelled")
        #expect(refreshes.events.isEmpty)
    }

    @Test("a sign-in between an image upload and the submit sends no prompt")
    func sign_in_between_upload_and_submit() async throws {
        let sends = EventLog()
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            sends.record("\(request.url?.path ?? "") \(Self.bearer(request))")
            store.put(Self.stored("B"))
            return Self.respond(request, 200, #"{"name":"a.png","prompt_id":"job-1"}"#)
        }
        defer { TestURLProtocol.uninstall() }

        let transport = Self.transport(store, expiresIn: 900)
        let outcome = await Self.outcome {
            _ = try await transport.submitJob(WorkflowRequest(
                workflowJSON: ["1": ["class_type": "LoadImage", "inputs": ["image": "x"]]],
                inputs: [.image(Data([1]), mimeType: "image/png")]
            ))
        }
        #expect(outcome == "ComfyError.cancelled")
        #expect(sends.events == ["/api/upload/image \(Self.token("A"))"])
    }

    @Test("a new sign-in that stops subscribe leaves the queued request running")
    func subscribe_stopped_by_sign_in_does_not_cancel() async throws {
        let sends = EventLog()
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            let path = request.url?.path ?? ""
            sends.record("\(request.httpMethod ?? "") \(path.split(separator: "/").last ?? "")")
            if path.hasSuffix("/status") {
                store.put(Self.stored("B"))
                return Self.respond(request, 401)
            }
            return Self.respond(request, 201, #"{"request_id":"req-1","status":"IN_QUEUE"}"#)
        }
        defer { TestURLProtocol.uninstall() }

        let client = ComfyCloudClient(
            credential: ComfyAuth.makeRefreshableCredential(
                store: store, initialExpiry: Date().addingTimeInterval(900)
            ),
            config: .comfyIOSRouter,
            projectId: nil,
            session: TestURLProtocol.makeStubSession()
        )
        let outcome = await Self.outcome {
            _ = try await client.models.subscribe("bfl/flux-2-pro", input: ["prompt": "a cat"], timeout: 30)
        }
        #expect(outcome == "ComfyError.cancelled")
        #expect(sends.events == ["POST requests", "GET status"])
    }

    // MARK: - Reading the stored sign-in

    @Test("a store that cannot be read stops the 401 retry instead of skipping the sign-in check")
    func failed_read_is_not_an_unknown_sign_in() async throws {
        let refreshes = EventLog()
        let unreadable = Flag()
        TestURLProtocol.install { request in
            unreadable.set()
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        let transport = Transport(
            session: TestURLProtocol.makeStubSession(),
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .oauthRefreshable(
                tokenProvider: {
                    guard !unreadable.isSet else { throw ComfyError.timeout }
                    return Self.token("A")
                },
                refreshProvider: {
                    refreshes.record("refresh")
                    return "refresh-A-1"
                },
                tokenStore: { _ in },
                expiryProvider: { Date().addingTimeInterval(900) }
            )
        )
        #expect(await Self.outcome { try await transport.validateAuth() } == "ComfyError.timeout")
        #expect(refreshes.events.isEmpty)
    }

    @Test("a refresh that finishes while the sign-in is being read is not repeated")
    func refresh_finished_during_read() async throws {
        let refreshes = EventLog()
        let fresh = Flag()
        TestURLProtocol.install { Self.respond($0, 200) }
        defer { TestURLProtocol.uninstall() }

        let transport = Transport(
            session: TestURLProtocol.makeStubSession(),
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .oauthRefreshable(
                tokenProvider: {
                    fresh.set()
                    return Self.token("A")
                },
                refreshProvider: {
                    refreshes.record("refresh")
                    throw ComfyError.authExpired
                },
                tokenStore: { _ in },
                expiryProvider: { Date().addingTimeInterval(fresh.isSet ? 900 : 10) }
            )
        )
        #expect(await Self.outcome { try await transport.validateAuth() } == "success")
        #expect(refreshes.events.isEmpty)
    }

    @Test("a sign-in during a re-send that is refused again throws .cancelled, not authExpired")
    func sign_in_during_refused_resend() async throws {
        let sends = EventLog()
        let store = Store(Self.stored("A"))
        TestURLProtocol.install { request in
            if Self.isRefresh(request) { return Self.rotated(request) }
            sends.record(Self.bearer(request))
            if sends.events.count == 2 { store.put(Self.stored("B")) }
            return Self.respond(request, 401)
        }
        defer { TestURLProtocol.uninstall() }

        let transport = Self.transport(store, expiresIn: 900)
        #expect(await Self.outcome { try await transport.validateAuth() } == "ComfyError.cancelled")
        #expect(sends.events == [Self.token("A"), Self.token("A", "rotated")])
    }

    // MARK: - SignInID

    @Test("SignInID.of reads fam, and is nil for anything else")
    func sign_in_id() {
        #expect(SignInID.of(Self.token("A")) == "A")
        // Payloads of every length modulo 3, so every base64 padding is restored, and one whose
        // encoding needs the URL-safe alphabet.
        for fam in ["a", "ab", "abc", "~~~???>>>\u{00FF}\u{00FE}"] {
            #expect(SignInID.of(Self.token(fam)) == fam)
        }
        #expect(SignInID.of(Self.jwt(#"{"sub":"u"}"#)) == nil)
        #expect(SignInID.of(Self.jwt(#"{"fam":""}"#)) == nil)
        #expect(SignInID.of(Self.jwt(#"{"fam":7}"#)) == nil)
        #expect(SignInID.of(Self.jwt("not json")) == nil)
        #expect(SignInID.of("header.!!!!.sig") == nil)
        #expect(SignInID.of(Self.token("A").replacingOccurrences(of: ".sig", with: "")) == nil)
        #expect(SignInID.of("opaque") == nil)
        #expect(SignInID.of("") == nil)
    }

    @Test("SignInID.differ is false when either side is unknown")
    func sign_in_differ() {
        #expect(SignInID.differ("A", "B"))
        #expect(!SignInID.differ("A", "A"))
        #expect(!SignInID.differ("A", nil))
        #expect(!SignInID.differ(nil, "B"))
        #expect(!SignInID.differ(nil, nil))
    }
}
