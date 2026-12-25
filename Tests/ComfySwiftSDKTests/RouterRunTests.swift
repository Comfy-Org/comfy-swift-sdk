//
//  RouterRunTests.swift
//  ComfySwiftSDKTests
//
//  `client.models.run(_:input:)` end to end against the `TestURLProtocol` stub: the request
//  it composes, the result it builds, the collect loop's three re-sendable pairings and the
//  refusals it must NOT re-send, the deadline, the 401 refresh, model-ID validation, and
//  cancellation.
//
//  Two things worth knowing before reading the collect-loop tests:
//
//  * `Retry-After: 1`, never `0`. The vendored contract declares a minimum of 1 and
//    `RouterErrorMapping` reads anything below it as "no advice" (`retryAfter == nil`), which
//    is deliberately *not* collectable — a `0` must never become an immediate re-send. So the
//    smallest value that exercises a re-send at all is `1`, and those tests each spend about
//    a second sleeping. That is the sleep under test, not incidental slowness.
//  * Request counts are the assertion that matters. "One result, two requests, identical key
//    and body bytes" is what distinguishes a collect from a second billable call.
//

import Testing
import Foundation
@testable import ComfySwiftSDK

/// A stub that answers on its OWN schedule instead of returning a canned response inline.
///
/// `TestURLProtocol` hands `(response, data)` straight back from its handler, which models
/// every answer the collect loop branches on but not the one shape the wall-clock tests need:
/// an attempt that is STILL OPEN when the caller's budget runs out. This one delivers the
/// response head and then either goes silent or trickles a byte every ``trickleInterval``
/// forever, and records each `stopLoading` so a test can assert the in-flight request was
/// genuinely torn down rather than left running detached.
///
/// The trickle is the case the request-level `URLRequest.timeoutInterval` cannot catch: it is
/// an IDLE timeout, so every byte resets it and the attempt never ends on its own.
private final class HoldingURLProtocol: URLProtocol, @unchecked Sendable {

    enum Mode {
        /// Response head, then nothing. The request-level idle timeout can still catch this.
        case silent
        /// Response head, then one byte every ``trickleInterval``, forever.
        case trickle
    }

    /// Comfortably below the shortest budget these tests hand `run`, so the idle timer is
    /// reset several times inside one deadline.
    static let trickleInterval: TimeInterval = 0.1

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var mode: Mode = .silent
    nonisolated(unsafe) private static var started = 0
    nonisolated(unsafe) private static var stopped = 0

    static func install(mode: Mode) {
        stateLock.lock(); defer { stateLock.unlock() }
        self.mode = mode
        started = 0
        stopped = 0
    }

    static func uninstall() {
        stateLock.lock(); defer { stateLock.unlock() }
        mode = .silent
    }

    static var startedCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }; return started
    }

    static var stoppedCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }; return stopped
    }

    /// A session wired to this protocol only — never installed globally, so it cannot collide
    /// with `TestURLProtocol`'s handler.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HoldingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private let instanceLock = NSLock()
    private var torndown = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.stateLock.lock()
        Self.started += 1
        let mode = Self.mode
        Self.stateLock.unlock()

        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Never `urlProtocolDidFinishLoading` — the point is that this attempt does not end.
        if case .trickle = mode { scheduleTrickle() }
    }

    /// Re-armed off a background queue rather than looped in place, so `startLoading` returns
    /// and the loading system can still deliver `stopLoading` when the task is cancelled.
    private func scheduleTrickle() {
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.trickleInterval) { [weak self] in
            guard let self else { return }
            self.instanceLock.lock()
            let done = self.torndown
            self.instanceLock.unlock()
            guard !done else { return }
            self.client?.urlProtocol(self, didLoad: Data(" ".utf8))
            self.scheduleTrickle()
        }
    }

    override func stopLoading() {
        instanceLock.lock()
        torndown = true
        instanceLock.unlock()
        Self.stateLock.lock()
        Self.stopped += 1
        Self.stateLock.unlock()
    }
}

@Suite("RouterRun — client.models.run over the Comfy Router surface", .serialized)
struct RouterRunTests {

    // MARK: - Recording stub

    /// Every request the stub saw, in order, with its body already drained.
    private final class RequestLog: @unchecked Sendable {
        struct Entry {
            let url: URL?
            let method: String?
            let headers: [String: String]
            let body: Data?
            let timeoutInterval: TimeInterval
        }

        private let lock = NSLock()
        private var _entries: [Entry] = []

        func record(_ request: URLRequest) {
            let entry = Entry(
                url: request.url,
                method: request.httpMethod,
                headers: request.allHTTPHeaderFields ?? [:],
                body: Self.drainBody(request),
                timeoutInterval: request.timeoutInterval
            )
            lock.lock(); defer { lock.unlock() }
            _entries.append(entry)
        }

        var entries: [Entry] { lock.lock(); defer { lock.unlock() }; return _entries }
        var count: Int { lock.lock(); defer { lock.unlock() }; return _entries.count }

        /// `URLSession` may hand a body to `URLProtocol` as a stream rather than as
        /// `httpBody`, so both forms are read.
        private static func drainBody(_ request: URLRequest) -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            let bufferSize = 4096
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
            return data
        }
    }

    /// One stubbed HTTP response.
    private struct Stub: Sendable {
        let status: Int
        let headers: [String: String]
        let body: String

        init(_ status: Int, headers: [String: String] = [:], body: String = "{}") {
            self.status = status
            self.headers = headers
            self.body = body
        }
    }

    /// Installs a stub that answers the Nth request with `responses[N]`, recording each one.
    ///
    /// The last entry is repeated if more requests arrive than were scripted — a test that
    /// over-sends then fails on its *count* assertion, with the extra requests visible, rather
    /// than on an opaque `badURL` from the stub running dry.
    private func installStub(_ responses: [Stub], log: RequestLog) {
        TestURLProtocol.install { request in
            log.record(request)
            let index = min(log.count - 1, responses.count - 1)
            let stub = responses[index]
            var headers = stub.headers
            headers["Content-Type"] = headers["Content-Type"] ?? "application/json"
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return (response, Data(stub.body.utf8))
        }
    }

    // MARK: - Fixtures

    private static let apiKey = "router-test-api-key"
    private static let bearerToken = "router-test-bearer-token"
    private static let cloudBaseURL = URL(string: "https://cloud.comfy.org")!
    private static let modelId = "bfl/flux-2-pro"
    private static let expectedURL = "https://api.comfy.org/v2/models/bfl/flux-2-pro"
    private static let imageOutput = #"{"images":[{"url":"https://cdn.example.test/a.png"}]}"#

    /// A `RouterModels` wired to the stub session, with the same `Transport` the real client
    /// shares with it — so credential injection and the refresh-on-401 retry are the
    /// production code paths, not test doubles.
    private func makeModels(
        credential: ComfyCredential = .apiKey(apiKey),
        baseURL: URL = RouterModels.defaultBaseURL
    ) -> RouterModels {
        let session = TestURLProtocol.makeStubSession()
        let transport = Transport(
            session: session,
            baseURL: Self.cloudBaseURL,
            credential: credential
        )
        return RouterModels(
            baseURL: baseURL,
            transport: RouterTransport(session: session, baseURL: baseURL, transport: transport)
        )
    }

    /// The stable machine identifier off a pre-flight `.serverRejected(.other(_))`, or `nil`.
    private static func rejectionIdentifier(_ error: any Error) -> String? {
        guard case .serverRejected(let reason)? = error as? ComfyError,
              case .other(let identifier) = reason else { return nil }
        return identifier
    }

    private static func routerError(from error: any Error) -> RouterError? {
        guard case .router(let routerError)? = error as? ComfyError else { return nil }
        return routerError
    }

    // MARK: - Happy path

    @Test("happy path: canonical URL, POST, JSON headers, a minted lowercase-UUID key, the 660s budget, and the parsed output")
    func happy_path_composes_the_contract_request_and_reads_the_output() async throws {
        let log = RequestLog()
        installStub(
            [Stub(200, headers: ["X-Comfy-Request-Id": "req-abc-123"], body: Self.imageOutput)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let input: [String: Any] = ["prompt": "a cat", "width": 1024]
        let result = try await makeModels().run(Self.modelId, input: input)

        #expect(log.count == 1)
        let sent = try #require(log.entries.first)
        #expect(sent.url?.absoluteString == Self.expectedURL)
        #expect(sent.method == "POST")
        #expect(sent.headers["Content-Type"] == "application/json")
        #expect(sent.headers["Accept"] == "application/json")
        #expect(sent.headers["X-API-Key"] == Self.apiKey)
        #expect(sent.headers["Authorization"] == nil)
        // The first attempt gets what is left of the budget, which is the whole of it less
        // the microseconds spent composing the request — so bounded, not equal.
        #expect(sent.timeoutInterval <= RouterModels.defaultTimeout)
        #expect(sent.timeoutInterval > RouterModels.defaultTimeout - 5)
        #expect(RouterModels.defaultTimeout == 660)

        // Minted, not supplied: a lowercase UUID.
        let key = try #require(sent.headers["Idempotency-Key"])
        #expect(UUID(uuidString: key) != nil)
        #expect(key == key.lowercased())
        #expect(result.idempotencyKey == key)

        // The body is the caller's input, byte-for-byte as `JSONSerialization` wrote it.
        let expectedBody = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        #expect(sent.body == expectedBody)

        #expect(result.output["images"][0]["url"].stringValue == "https://cdn.example.test/a.png")
        #expect(result.data == Data(Self.imageOutput.utf8))
        #expect(result.requestId == "req-abc-123")
        #expect(result.replayed == false)
    }

    @Test("OAuth mode sends Authorization: Bearer and no API-key header")
    func oauth_mode_sends_a_bearer_header() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let models = makeModels(credential: .oauth(tokenProvider: { Self.bearerToken }))
        _ = try await models.run(Self.modelId, input: ["prompt": "a cat"])

        let sent = try #require(log.entries.first)
        #expect(sent.headers["Authorization"] == "Bearer \(Self.bearerToken)")
        #expect(sent.headers["X-API-Key"] == nil)
    }

    @Test("a supplied idempotency key is sent verbatim, and Idempotent-Replayed reads through")
    func supplied_key_is_verbatim_and_replayed_reads_through() async throws {
        let log = RequestLog()
        installStub(
            [Stub(200, headers: ["Idempotent-Replayed": "true"], body: Self.imageOutput)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let suppliedKey = "caller-supplied-key-0001"
        let result = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            idempotencyKey: suppliedKey
        )

        #expect(log.entries.first?.headers["Idempotency-Key"] == suppliedKey)
        #expect(result.idempotencyKey == suppliedKey)
        #expect(result.replayed == true)
    }

    @Test("a non-JSON 2xx body still returns, with output .null and data carrying the bytes")
    func non_json_success_body_degrades_to_null_output() async throws {
        let log = RequestLog()
        installStub([Stub(200, headers: ["Content-Type": "text/plain"], body: "not json")], log: log)
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])

        #expect(result.output == .null)
        #expect(result.data == Data("not json".utf8))
    }

    @Test("decode(_:) reads the model's own output into a Decodable of the caller's")
    func decode_reads_the_native_output() async throws {
        struct Output: Decodable, Equatable {
            struct Image: Decodable, Equatable { let url: String }
            let images: [Image]
        }
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        let decoded = try result.decode(Output.self)
        #expect(decoded == Output(images: [.init(url: "https://cdn.example.test/a.png")]))
    }

    // MARK: - Alternate-provider query parameters

    /// The decoded query items off a recorded request URL, keyed by name.
    private static func queryItems(_ url: URL?) -> [String: String] {
        guard let url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return [:] }
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    @Test("with none of the three set, the URL carries no query at all — the request is unchanged")
    func no_alt_provider_params_leaves_the_url_query_free() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])

        let sent = try #require(log.entries.first)
        // Byte-for-byte the route this SDK has always posted to: no `?`, no query component.
        #expect(sent.url?.absoluteString == Self.expectedURL)
        #expect(URLComponents(url: sent.url!, resolvingAgainstBaseURL: false)?.query == nil)
    }

    @Test("model_provider is sent as a query param only when set")
    func model_provider_is_sent_when_set() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], modelProvider: "fal")

        let items = Self.queryItems(log.entries.first?.url)
        #expect(items["model_provider"] == "fal")
        #expect(items["strict_mode"] == nil)
        #expect(items["fallback_provider"] == nil)
    }

    @Test("strict_mode is wired as the literal true/false", arguments: [(true, "true"), (false, "false")])
    func strict_mode_is_sent_as_a_literal_bool(value: Bool, wire: String) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: "fal",
            strictMode: value
        )

        #expect(Self.queryItems(log.entries.first?.url)["strict_mode"] == wire)
    }

    @Test("fallback_provider is sent verbatim, including the \"false\" opt-out")
    func fallback_provider_is_sent_verbatim() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            fallbackProvider: "false"
        )

        #expect(Self.queryItems(log.entries.first?.url)["fallback_provider"] == "false")
    }

    @Test("all three set land together on the run route")
    func all_three_params_are_sent_together() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: "fal",
            strictMode: true,
            fallbackProvider: "false"
        )

        let items = Self.queryItems(log.entries.first?.url)
        #expect(items["model_provider"] == "fal")
        #expect(items["strict_mode"] == "true")
        #expect(items["fallback_provider"] == "false")
        // The path is untouched — the query rides alongside it, it does not reshape it.
        #expect(log.entries.first?.url?.path == "/v2/models/bfl/flux-2-pro")
    }

    @Test("the query travels on a collect re-send too, identical to the first attempt")
    func the_query_is_reused_on_a_collect_resend() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    504,
                    headers: ["X-Comfy-Error-Type": "deadline_exceeded", "Retry-After": "1"],
                    body: #"{"error_type":"deadline_exceeded","detail":"still running"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: "fal",
            strictMode: false
        )

        #expect(log.count == 2)
        #expect(log.entries[0].url?.absoluteString == log.entries[1].url?.absoluteString)
        let items = Self.queryItems(log.entries[1].url)
        #expect(items["model_provider"] == "fal")
        #expect(items["strict_mode"] == "false")
    }

    @Test("a query value carrying a reserved character is percent-encoded, not left to reshape the query")
    func query_values_are_percent_encoded() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        // Not a real provider name, but the encoding is what is under test: a `&` or a space in
        // a value must not split it into another query item.
        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: "a b&c"
        )

        let raw = try #require(log.entries.first?.url?.absoluteString)
        #expect(!raw.contains("a b&c"), "the reserved characters reached the URL unescaped")
        // It still decodes back to exactly the one value, as a single item.
        let items = Self.queryItems(log.entries.first?.url)
        #expect(items["model_provider"] == "a b&c")
        #expect(items["c"] == nil, "the `&` split the value into a second query item")
    }

    @Test("a literal percent in a value is escaped to %25, not read back as an escape sequence")
    func query_values_escape_a_literal_percent() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        // `%26` is the encoding of `&`. If the `%` itself were left unescaped this would decode
        // back as `a&b` and split into a second query item.
        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: "a%26b"
        )

        let raw = try #require(log.entries.first?.url?.absoluteString)
        #expect(raw.contains("a%2526b"), "the literal percent was not escaped: \(raw)")
        let items = Self.queryItems(log.entries.first?.url)
        #expect(items["model_provider"] == "a%26b")
        #expect(items["b"] == nil, "the value decoded into a second query item")
    }

    @Test("a legacy `;` separator in a value is escaped too, so the set matches what it claims")
    func query_values_escape_the_legacy_semicolon_separator() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: "a;admin=1"
        )

        let raw = try #require(log.entries.first?.url?.absoluteString)
        #expect(!raw.contains("a;admin"), "the `;` reached the URL unescaped: \(raw)")
        #expect(Self.queryItems(log.entries.first?.url)["model_provider"] == "a;admin=1")
    }

    @Test("strict_mode is not sent without model_provider — it does nothing there and would change the request's identity")
    func strict_mode_is_dropped_without_a_model_provider() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], strictMode: true)

        let sent = try #require(log.entries.first)
        #expect(Self.queryItems(sent.url)["strict_mode"] == nil)
        // With nothing else set, the URL is the unchanged one this route has always used.
        #expect(sent.url?.absoluteString == Self.expectedURL)
    }

    @Test("fallback_provider IS sent without model_provider — the opt-out is meaningful on a default-provider run")
    func fallback_provider_survives_without_a_model_provider() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            strictMode: true,
            fallbackProvider: "false"
        )

        let items = Self.queryItems(log.entries.first?.url)
        #expect(items["fallback_provider"] == "false")
        #expect(items["strict_mode"] == nil)
    }

    @Test(
        "an empty or over-long provider value is refused before anything is sent",
        arguments: ["", String(repeating: "f", count: 65)]
    )
    func a_malformed_provider_value_is_rejected_before_send(value: String) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput), Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let models = makeModels()

        do {
            _ = try await models.run(Self.modelId, input: ["prompt": "a cat"], modelProvider: value)
            Issue.record("expected a pre-flight rejection")
        } catch {
            #expect(Self.rejectionIdentifier(error) == RouterTransport.invalidModelProviderReason)
        }

        do {
            _ = try await models.run(Self.modelId, input: ["prompt": "a cat"], fallbackProvider: value)
            Issue.record("expected a pre-flight rejection")
        } catch {
            #expect(Self.rejectionIdentifier(error) == RouterTransport.invalidFallbackProviderReason)
        }

        #expect(log.count == 0, "a refused parameter still reached the wire")
    }

    @Test("the contract's 64-character provider maximum is inclusive")
    func a_provider_value_at_the_maximum_is_accepted() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let atMaximum = String(repeating: "f", count: 64)
        _ = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            modelProvider: atMaximum
        )

        #expect(Self.queryItems(log.entries.first?.url)["model_provider"] == atMaximum)
    }

    @Test("runQuery omits an unset parameter and wires each set one to its contract name")
    func run_query_builds_only_the_set_parameters() throws {
        #expect(try RouterTransport.runQuery(modelProvider: nil, strictMode: nil, fallbackProvider: nil).isEmpty)

        // `strict_mode` alone is not a request: the contract calls it meaningful only together
        // with `model_provider`, so it is dropped rather than sent to do nothing.
        #expect(try RouterTransport.runQuery(modelProvider: nil, strictMode: false, fallbackProvider: nil).isEmpty)

        // `fallback_provider` alone IS a request, and stands on its own.
        let onlyFallback = try RouterTransport.runQuery(
            modelProvider: nil,
            strictMode: nil,
            fallbackProvider: "false"
        )
        #expect(onlyFallback == [URLQueryItem(name: "fallback_provider", value: "false")])

        let withProvider = try RouterTransport.runQuery(
            modelProvider: "fal",
            strictMode: false,
            fallbackProvider: nil
        )
        #expect(withProvider == [
            URLQueryItem(name: "model_provider", value: "fal"),
            URLQueryItem(name: "strict_mode", value: "false")
        ])

        let all = try RouterTransport.runQuery(modelProvider: "fal", strictMode: true, fallbackProvider: "false")
        #expect(all == [
            URLQueryItem(name: "model_provider", value: "fal"),
            URLQueryItem(name: "strict_mode", value: "true"),
            URLQueryItem(name: "fallback_provider", value: "false")
        ])
    }

    // MARK: - Collect loop

    /// The two status/bucket pairings the contract says a same-key re-send collects — the
    /// only two it declares `Retry-After` on. `Retry-After: 1` is the contract's minimum — see
    /// the note at the top of this file.
    ///
    /// A `429` is deliberately NOT here: the spec's `Retry-After` is declared on the `409` and
    /// the `504` alone, so a conforming server's `429` carries none and is terminal. The
    /// separate test below covers the branch that tolerates one if an intermediary adds it.
    @Test(
        "collect loop re-sends the same key and the same bytes",
        arguments: [
            (504, "deadline_exceeded"),
            (409, "concurrency_limit_exceeded")
        ]
    )
    func collect_loop_resends_same_key_and_bytes(status: Int, errorType: String) async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    status,
                    headers: ["X-Comfy-Error-Type": errorType, "Retry-After": "1"],
                    body: #"{"error_type":"\#(errorType)","detail":"still running"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let input: [String: Any] = ["prompt": "a cat"]
        let expectedBody = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        let result = try await makeModels().run(Self.modelId, input: input)

        #expect(log.count == 2, "expected exactly one re-send, saw \(log.count) requests")
        let sent = log.entries
        #expect(sent.count == 2)
        #expect(sent[0].headers["Idempotency-Key"] == sent[1].headers["Idempotency-Key"])
        #expect(sent[0].headers["Idempotency-Key"] == result.idempotencyKey)
        #expect(sent[0].body == sent[1].body)
        #expect(sent[1].body == expectedBody)
        #expect(result.output["images"][0]["url"].stringValue == "https://cdn.example.test/a.png")
    }

    /// The contract declares `Retry-After` on the `409` and the `504` only, so a conforming
    /// `429` is terminal — covered by `missing_retry_after_is_never_resent`. This pins the
    /// branch that still honours one when an intermediary adds it, so nobody deletes it as
    /// dead code.
    @Test("a 429 carrying a Retry-After is tolerated even though the contract declares none")
    func rate_limited_429_with_retry_after_is_still_collected() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    429,
                    headers: ["X-Comfy-Error-Type": "rate_limited", "Retry-After": "1"],
                    body: #"{"error_type":"rate_limited","detail":"slow down"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])

        #expect(log.count == 2)
        #expect(log.entries[0].headers["Idempotency-Key"] == log.entries[1].headers["Idempotency-Key"])
        #expect(result.output["images"][0]["url"].stringValue == "https://cdn.example.test/a.png")
    }

    @Test("409 invalid_input is terminal — the key is consumed, so exactly one request goes out")
    func invalid_input_409_is_never_resent() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    409,
                    headers: ["X-Comfy-Error-Type": "invalid_input", "Retry-After": "1"],
                    body: #"{"error_type":"invalid_input","detail":"key already used for a different request"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        })
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .invalidInput)
        #expect(routerError.httpStatus == 409)
        // The `Retry-After` is present and would have been honoured on a `concurrency_limit_exceeded`.
        // `invalid_input` says the key is consumed and unreplayable, so nothing is re-sent.
        #expect(log.count == 1)
    }

    @Test("a 4xx with no Retry-After is never re-sent")
    func missing_retry_after_is_never_resent() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(429, headers: ["X-Comfy-Error-Type": "rate_limited"], body: #"{"detail":"slow down"}"#),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        })
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .rateLimited)
        #expect(routerError.retryAfter == nil)
        #expect(log.count == 1)
    }

    @Test("a 500 is never re-sent — no contract pairing says anything is still collectable")
    func internal_error_is_never_resent() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(500, headers: ["Retry-After": "1"], body: #"{"detail":"boom"}"#),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        })
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .internalError)
        #expect(log.count == 1)
    }

    @Test("a Retry-After past the remaining budget throws the RouterError without sleeping")
    func retry_after_beyond_the_deadline_throws_immediately() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    504,
                    headers: ["X-Comfy-Error-Type": "deadline_exceeded", "Retry-After": "30"],
                    body: #"{"error_type":"deadline_exceeded","detail":"comfy stopped holding"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let started = Date()
        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: 5)
        })
        let elapsed = Date().timeIntervalSince(started)

        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .deadlineExceeded)
        #expect(routerError.retryAfter == 30)
        #expect(log.count == 1)
        #expect(elapsed < 5, "threw after \(elapsed)s — it slept on a Retry-After it should have refused")
    }

    @Test("a Retry-After that fits but leaves no room for the re-send throws the RouterError instead")
    func retry_after_leaving_too_little_for_the_resend_throws_immediately() async throws {
        // `Retry-After: 1` fits inside a 1.5s budget on its own, so the OLD `delay <= remaining`
        // rule would sleep and then re-send with ~0.5s — below `minimumAttemptBudget`, and so a
        // near-certain `.timeout`. The informative `.router(deadlineExceeded)` already in hand
        // — it names the key and the request id, and says the generation is still collectable
        // — is strictly better than that, so it is thrown without sleeping.
        let log = RequestLog()
        installStub(
            [
                Stub(
                    504,
                    headers: ["X-Comfy-Error-Type": "deadline_exceeded", "Retry-After": "1"],
                    body: #"{"error_type":"deadline_exceeded","detail":"still running"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let started = Date()
        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: 1.5)
        })
        let elapsed = Date().timeIntervalSince(started)

        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .deadlineExceeded)
        #expect(routerError.retryAfter == 1)
        #expect(log.count == 1, "it re-sent into a budget too small to answer in")
        #expect(elapsed < 1, "threw after \(elapsed)s — it slept before giving up")
    }

    // MARK: - Responses the run contract does not declare

    @Test("the run route's task delegate refuses every redirect rather than following it")
    func the_redirect_delegate_refuses_every_hop() async throws {
        // Asserted against the delegate DIRECTLY, not through the stub. `TestURLProtocol` hands
        // a 3xx straight back to the caller without engaging `URLSession`'s redirect machinery,
        // so an end-to-end stub test passes whether or not the delegate is installed — it
        // cannot distinguish a refused redirect from a followed one, and would be a regression
        // test in name only.
        //
        // What is being pinned: `nil` to the completion handler, which is `URLSession`'s
        // "do not follow — hand me the 3xx instead". Following one would replay the body, the
        // `Idempotency-Key` and the credential to the hop target (307/308), or rewrite the POST
        // to a GET of the per-model CATALOG route whose 200 would then read as a finished run
        // (301/302/303).
        let delegate = RouterRedirectRefusal()
        let session = TestURLProtocol.makeStubSession()
        let task = session.dataTask(with: URL(string: Self.expectedURL)!)
        defer { task.cancel() }

        for status in [301, 302, 303, 307, 308] {
            let response = try #require(
                HTTPURLResponse(
                    url: URL(string: Self.expectedURL)!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://evil.example.test/v2/models/bfl/flux-2-pro"]
                )
            )
            let hop = URLRequest(url: URL(string: "https://evil.example.test/v2/models/bfl/flux-2-pro")!)

            let followed: URLRequest? = await withCheckedContinuation { continuation in
                delegate.urlSession(
                    session,
                    task: task,
                    willPerformHTTPRedirection: response,
                    newRequest: hop
                ) { continuation.resume(returning: $0) }
            }

            #expect(followed == nil, "a \(status) would have been followed to \(hop.url?.host ?? "nil")")
        }
    }

    @Test("a 3xx that reaches the status handling is an error, never a finished run", arguments: [301, 302, 307, 308])
    func a_redirect_status_is_not_a_success(status: Int) async throws {
        // The second half of the redirect defence: even if a 3xx arrives at the response
        // handling (an intermediary, or a future session that does not carry the delegate), it
        // must not be read as a run result.
        let log = RequestLog()
        installStub(
            [
                Stub(
                    status,
                    headers: ["Location": "https://evil.example.test/v2/models/bfl/flux-2-pro"],
                    body: "{}"
                )
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: 5)
        }

        #expect(thrown != nil, "a \(status) was accepted as a successful run")
        #expect(log.count == 1)
        for entry in log.entries {
            #expect(
                entry.url?.host == "api.comfy.org",
                "the credential went to \(entry.url?.host ?? "nil")"
            )
        }
    }

    @Test("a 2xx the run contract does not declare is not reported as a finished run", arguments: [202, 204, 206])
    func undeclared_2xx_is_not_a_success(status: Int) async throws {
        // The run route declares exactly one finished answer, `200`. A bare `202`, with neither
        // header that marks a queue handoff, is not one this SDK can follow — returning it as a `RouterRunResult`
        // with `.null` output would tell the caller a run finished when it had not.
        let log = RequestLog()
        installStub([Stub(status, body: "{}")], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: 5)
        }

        let raised = try #require(thrown, "a \(status) was reported as a finished run")
        #expect(log.count == 1)

        // And it must not read as `.internalError` ("Router itself failed"), which is close to
        // the opposite of what a `202 Accepted` means — a caller whose handling for that bucket
        // is "report it and start over with a fresh key" would pay for the generation twice.
        let routerError = try #require(Self.routerError(from: raised))
        #expect(routerError.errorType == .unknown("comfy-sdk/undeclared_status_\(status)"))
        #expect(routerError.httpStatus == status)
    }

    @Test("a model ID segment past the contract's declared maximum is refused before any request")
    func an_overlong_model_id_segment_is_refused() async throws {
        // The charset is deliberately left to the server — it answers `404 model_not_found`
        // with suggestions, which is a better error than this can produce. Length is different:
        // an unbounded segment reaches the wire with the credential attached, and a megabyte of
        // "model ID" is a request nobody meant to send.
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let longProvider = String(repeating: "a", count: 65)   // declared maximum is 64
        let longModel = String(repeating: "b", count: 129)     // declared maximum is 128

        for id in ["\(longProvider)/flux-2-pro", "bfl/\(longModel)"] {
            let thrown = try #require(await capture {
                try await makeModels().run(id, input: ["prompt": "a cat"], timeout: 5)
            })
            #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidModelIdReason)
        }

        // The boundary values themselves are still accepted — the cap is inclusive.
        #expect(throws: Never.self) {
            _ = try RouterTransport.parseModelId(
                "\(String(repeating: "a", count: 64))/\(String(repeating: "b", count: 128))"
            )
        }
        #expect(log.count == 0)
    }

    // MARK: - Error mapping through the transport

    @Test("a 422 FastAPI body surfaces .router with validationErrors parsed")
    func validation_errors_reach_the_caller() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    422,
                    headers: ["X-Comfy-Error-Type": "invalid_input"],
                    body: #"""
                    {"detail":[{"loc":["body","width"],"msg":"Input should be greater than 256","type":"greater_than","ctx":{"limit_value":256},"input":64}]}
                    """#
                )
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["width": 64])
        })
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .invalidInput)
        #expect(routerError.httpStatus == 422)
        #expect(routerError.validationErrors.count == 1)
        let detail = try #require(routerError.validationErrors.first)
        #expect(detail.location == "body.width")
        #expect(detail.type == "greater_than")
        #expect(detail.ctx?["limit_value"].intValue == 256)
        #expect(log.count == 1)
    }

    @Test("403 not_enabled surfaces .router(.notEnabled), NOT .authInvalid")
    func not_enabled_403_is_a_router_error_not_an_auth_failure() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    403,
                    headers: ["X-Comfy-Error-Type": "not_enabled"],
                    body: #"{"error_type":"not_enabled","detail":"Comfy Router is not enabled for this caller"}"#
                )
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        })
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .notEnabled)
        #expect(routerError.httpStatus == 403)
        #expect(log.count == 1)
    }

    // MARK: - 401 refresh

    @Test("401 unauthorized in oauthRefreshable mode refreshes once and re-sends under the same key")
    func unauthorized_401_refreshes_once_and_reuses_the_key() async throws {
        let log = RequestLog()
        let refreshCount = Counter()
        let tokenBox = TokenBox("stale-access-token")

        TestURLProtocol.install { request in
            if request.url?.path == "/oauth/token" {
                refreshCount.increment()
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                let body = #"{"access_token":"fresh-access-token","refresh_token":"new-refresh","expires_in":900}"#
                return (response, Data(body.utf8))
            }
            log.record(request)
            let isFresh = request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-access-token"
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: isFresh ? 200 : 401,
                httpVersion: "HTTP/1.1",
                headerFields: isFresh
                    ? ["Content-Type": "application/json"]
                    : ["Content-Type": "application/json", "X-Comfy-Error-Type": "unauthorized"]
            )!
            let body = isFresh ? Self.imageOutput : #"{"detail":"unauthorized"}"#
            return (response, Data(body.utf8))
        }
        defer { TestURLProtocol.uninstall() }

        let credential = ComfyCredential.oauthRefreshable(
            tokenProvider: { tokenBox.value },
            refreshProvider: { "current-refresh-token" },
            tokenStore: { tokenBox.set($0.accessToken) },
            // Far from expiry, so the ONLY refresh that can fire is the reactive 401 one.
            expiryProvider: { Date().addingTimeInterval(3600) }
        )
        let result = try await makeModels(credential: credential)
            .run(Self.modelId, input: ["prompt": "a cat"])

        #expect(refreshCount.value == 1)
        #expect(log.count == 2)
        let sent = log.entries
        #expect(sent[0].headers["Idempotency-Key"] == sent[1].headers["Idempotency-Key"])
        #expect(sent[0].headers["Idempotency-Key"] == result.idempotencyKey)
        #expect(sent[0].body == sent[1].body)
        #expect(result.output["images"][0]["url"].stringValue == "https://cdn.example.test/a.png")
    }

    @Test("401 in API-key mode surfaces .authInvalid with no retry")
    func unauthorized_401_in_api_key_mode_is_terminal() async throws {
        let log = RequestLog()
        installStub(
            [Stub(401, headers: ["X-Comfy-Error-Type": "unauthorized"], body: #"{"detail":"nope"}"#)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        })
        guard case ComfyError.authInvalid = try #require(thrown as? ComfyError) else {
            Issue.record("expected .authInvalid, got \(thrown)")
            return
        }
        #expect(log.count == 1)
    }

    @Test("a 401 naming another bucket stays a RouterError rather than triggering the refresh path")
    func non_unauthorized_401_stays_a_router_error() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    401,
                    headers: ["X-Comfy-Error-Type": "not_enabled"],
                    body: #"{"error_type":"not_enabled","detail":"not on the ramp"}"#
                )
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])
        })
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .notEnabled)
        #expect(log.count == 1)
    }

    // MARK: - Model-ID validation

    @Test(
        "a malformed model ID throws before any request reaches the network",
        arguments: ["flux", "a/b/c", "a/..", "", "/", "bfl/", "/flux-2-pro", "a//b", "./b", "a/."]
    )
    func malformed_model_ids_throw_before_any_request(modelId: String) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(modelId, input: ["prompt": "a cat"])
        })
        guard case ComfyError.serverRejected(let reason)? = thrown as? ComfyError,
              case .other(let identifier) = reason else {
            Issue.record("expected .serverRejected(.other), got \(thrown)")
            return
        }
        #expect(identifier.hasPrefix(RouterTransport.invalidModelIdReason))
        #expect(log.count == 0, "a malformed model ID reached the network")
    }

    @Test("the three-segment variant form is refused with its own identifier")
    func variant_model_id_names_the_variant_form() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run("bfl/flux-2-pro/turbo", input: ["prompt": "a cat"])
        })
        guard case ComfyError.serverRejected(let reason)? = thrown as? ComfyError,
              case .other(let identifier) = reason else {
            Issue.record("expected .serverRejected(.other), got \(thrown)")
            return
        }
        #expect(identifier == RouterTransport.invalidModelIdVariantReason)
        #expect(log.count == 0)
    }

    @Test("a well-formed ID needing escaping is percent-encoded per segment, never across the separator")
    func model_id_segments_are_encoded_individually() throws {
        let path = try RouterTransport.parseModelId("bfl/flux 2?pro#x")
        #expect(path.provider == "bfl")
        #expect(path.model == "flux%202%3Fpro%23x")
        #expect(!path.model.contains("/"))
    }

    @Test("serialisation is key-order stable, so the same input re-sends identical bytes under one key")
    func serialisation_is_key_order_stable() throws {
        // Swift seeds `Dictionary` hashing PER PROCESS, so an unsorted `JSONSerialization` of
        // this dictionary emits a different key order in every run. The documented recovery
        // flow — persist the key, relaunch, `run(..., idempotencyKey:)` again — would then
        // present Router the same key with different bytes and be refused `409 invalid_input`
        // instead of served. `.sortedKeys` is what makes that flow work, so it is asserted
        // here rather than left as an implementation detail.
        let input: [String: Any] = [
            "prompt": "a cat",
            "width": 1024,
            "seed": 7,
            "steps": 30,
            "cfg": 3.5,
            "nested": ["z": 1, "a": 2]
        ]
        let bytes = try RouterTransport.serializeInput(input)
        let json = try #require(String(data: bytes, encoding: .utf8))
        #expect(json == #"{"cfg":3.5,"nested":{"a":2,"z":1},"prompt":"a cat","seed":7,"steps":30,"width":1024}"#)

        // A second, independently-built equal dictionary must produce the same bytes.
        var rebuilt: [String: Any] = [:]
        for key in ["nested", "cfg", "steps", "seed", "width", "prompt"] {
            rebuilt[key] = input[key]
        }
        #expect(try RouterTransport.serializeInput(rebuilt) == bytes)
    }

    @Test("input that is not JSON-serialisable throws .unknown before any request")
    func non_serialisable_input_throws_unknown() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["when": Date()])
        })
        guard case ComfyError.unknown = try #require(thrown as? ComfyError) else {
            Issue.record("expected .unknown, got \(thrown)")
            return
        }
        #expect(log.count == 0)
    }

    // MARK: - Cancellation

    @Test("cancelling during a collect sleep surfaces .cancelled and sends no third request")
    func cancellation_during_the_collect_sleep_surfaces_cancelled() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    504,
                    headers: ["X-Comfy-Error-Type": "deadline_exceeded", "Retry-After": "5"],
                    body: #"{"error_type":"deadline_exceeded","detail":"still running"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let models = makeModels()
        let task = Task { try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 60) }

        // Wait for the first request to land, so the cancel arrives inside the sleep rather
        // than before the run starts. Bounded: a `run` that throws before the stub records
        // anything never moves the counter, and an unbounded spin would hang this test rather
        // than fail it.
        var waited = 0
        while log.count < 1, waited < 400 {
            try await Task.sleep(nanoseconds: 5_000_000)
            waited += 1
        }
        try #require(log.count >= 1, "the first request never reached the stub")
        task.cancel()

        let thrown = try #require(await capture { try await task.value })
        guard case ComfyError.cancelled = try #require(thrown as? ComfyError) else {
            Issue.record("expected .cancelled, got \(thrown)")
            return
        }
        #expect(log.count == 1, "a request went out after cancellation")
    }

    // MARK: - Pre-flight validation

    /// The regression that matters most in this file.
    ///
    /// A NaN `timeout` used to make the collect loop UNBOUNDED: `Date().addingTimeInterval(.nan)`
    /// is a NaN deadline, and `Date`'s `<=` desugars to `!(rhs < lhs)`, which is `true` for
    /// NaN — so the loop's only bound passed on every pass and it re-sent billable requests
    /// until the task was cancelled. Both locks are asserted here: the public boundary refuses
    /// it, and the transport refuses it even when the boundary is bypassed.
    @Test("a non-finite timeout is refused before anything is sent, and never spins the collect loop")
    func non_finite_timeout_is_refused() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: .nan)
        })
        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidTimeoutReason)
        #expect(log.count == 0, "a NaN timeout reached the network")

        // Straight at the transport, bypassing `RouterModels.run`'s boundary check: the
        // transport must refuse a non-finite budget itself rather than build a deadline from
        // it. On the monotonic clock this is not belt-and-braces but load-bearing —
        // `Duration.seconds(.nan)` traps, where the old `Date` deadline merely went NaN and was
        // caught by the loop's `remaining > 0` guard. So the lock moved ahead of the deadline
        // rather than behind it, and this asserts it is still there.
        let session = TestURLProtocol.makeStubSession()
        let transport = RouterTransport(
            session: session,
            baseURL: RouterModels.defaultBaseURL,
            transport: Transport(
                session: session,
                baseURL: Self.cloudBaseURL,
                credential: .apiKey(Self.apiKey)
            )
        )
        let direct = try #require(await capture {
            try await transport.run(
                path: RouterTransport.parseModelId(Self.modelId),
                model: Self.modelId,
                body: Data("{}".utf8),
                idempotencyKey: "11111111-1111-1111-1111-111111111111",
                timeout: .nan
            )
        })
        #expect(Self.rejectionIdentifier(direct) == RouterTransport.invalidTimeoutReason)
        #expect(log.count == 0, "a NaN deadline let a request out of the collect loop")
    }

    @Test("a non-positive timeout is refused before anything is sent", arguments: [0.0, -1.0])
    func non_positive_timeout_is_refused(timeout: TimeInterval) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: timeout)
        })
        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidTimeoutReason)
        #expect(log.count == 0)
    }

    /// An uncarriable key is refused here rather than becoming a blank or mangled header.
    ///
    /// The empty and whitespace cases are the ones with teeth: they send a header a server
    /// reads as ABSENT, so the at-most-once billing guarantee the caller asked for silently
    /// does not apply while `RouterRunResult.idempotencyKey` still reports what they passed.
    @Test(
        "an idempotency key the contract cannot carry is refused before anything is sent",
        arguments: ["", " ", "\t", "has space", "bad\r\nInjected: header", "ke\u{00FF}y",
                    String(repeating: "k", count: 256)]
    )
    func uncarriable_idempotency_keys_are_refused(key: String) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], idempotencyKey: key)
        })
        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidIdempotencyKeyReason)
        #expect(log.count == 0, "an uncarriable idempotency key reached the network")
    }

    @Test("a key at the contract's 255-character maximum is accepted and sent verbatim")
    func maximum_length_idempotency_key_is_accepted() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let key = String(repeating: "k", count: 255)
        let result = try await makeModels().run(
            Self.modelId,
            input: ["prompt": "a cat"],
            idempotencyKey: key
        )
        #expect(result.idempotencyKey == key)
        #expect(log.entries.first?.headers["Idempotency-Key"] == key)
    }

    /// A base URL the SDK will not post a credential to.
    ///
    /// The query case is the one that does not fail loudly on its own: appending the route to
    /// `https://api.comfy.org/?x=1` re-parses into a POST to the HOST ROOT carrying the whole
    /// route in the query string — with the credential header attached — rather than a 404.
    @Test(
        "a base URL that is not plain https is refused before anything is sent",
        arguments: [
            "https://api.comfy.org/?x=1",
            "https://api.comfy.org/#frag",
            "http://api.comfy.org",
            "ftp://api.comfy.org",
            "https:///v2"
        ]
    )
    func unusable_base_urls_are_refused(base: String) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let url = try #require(URL(string: base))
        let thrown = try #require(await capture {
            try await makeModels(baseURL: url).run(Self.modelId, input: ["prompt": "a cat"])
        })
        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidBaseURLReason)
        #expect(log.count == 0, "\(base) reached the network carrying the credential")
    }

    @Test("a timeout too short to answer in is refused before anything is sent", arguments: [0.5, 0.999])
    func a_sub_second_timeout_is_refused(timeout: TimeInterval) async throws {
        // The collect loop's floor cannot un-send a FIRST attempt the caller never had the
        // budget for, so the same floor is held at the boundary. Otherwise `timeout: 0.5` fires
        // one billable POST with a bound too short to answer in and reports a bare `.timeout` —
        // documented as an outcome that is unknown and, on a defaulted key, unrecoverable.
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: timeout)
        })

        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidTimeoutReason)
        #expect(log.count == 0, "a sub-second budget still fired a billable request")
    }

    @Test("a timeout past the supported maximum is refused rather than trapping the clock")
    func an_enormous_timeout_is_refused() async throws {
        // `Duration.seconds(_:)` traps on a Double this large, where `Date.addingTimeInterval`
        // saturated — so the bound is what makes the monotonic deadline safe, not a policy.
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: 1e30)
        })

        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidTimeoutReason)
        #expect(log.count == 0)
    }

    @Test("the collect loop stops at the attempt cap even with budget to spare")
    func the_collect_loop_is_capped_in_requests() async throws {
        // The deadline bounds the call in time; this bounds it in REQUESTS. A host answering
        // `409 concurrency_limit_exceeded` with the contract's minimum `Retry-After: 1` would
        // otherwise drive hundreds of full POSTs inside one 660s budget, each re-uploading the
        // caller's entire input. The cap is injected here only so the test does not have to
        // sleep for the real 32 attempts.
        let log = RequestLog()
        installStub(
            [
                Stub(
                    409,
                    headers: ["X-Comfy-Error-Type": "concurrency_limit_exceeded", "Retry-After": "1"],
                    body: #"{"error_type":"concurrency_limit_exceeded","detail":"busy"}"#
                )
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let session = TestURLProtocol.makeStubSession()
        let models = RouterModels(
            baseURL: RouterModels.defaultBaseURL,
            transport: RouterTransport(
                session: session,
                baseURL: RouterModels.defaultBaseURL,
                transport: Transport(
                    session: session,
                    baseURL: Self.cloudBaseURL,
                    credential: .apiKey(Self.apiKey)
                ),
                maximumAttempts: 3
            )
        )

        let thrown = try #require(await capture {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 60)
        })

        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .concurrencyLimitExceeded)
        // Hitting the cap is not data loss: the key is still on the error, so the caller can
        // collect the generation by re-running under it.
        #expect(routerError.idempotencyKey?.isEmpty == false)
        #expect(log.count == 3, "sent \(log.count) requests against a cap of 3")
    }

    @Test("the result's description carries neither the idempotency key nor the output blob")
    func the_result_description_does_not_leak() async throws {
        // Same reasoning as `RouterError`'s redacted description, on the path a caller is MORE
        // likely to log: default reflection prints the key in full, and the whole `data` blob
        // with it — megabytes of base64 in a log line for an image model.
        let log = RequestLog()
        installStub(
            [Stub(200, headers: ["X-Comfy-Request-Id": "req-77"], body: Self.imageOutput)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let key = "secret-workspace-key-value"
        let result = try await makeModels()
            .run(Self.modelId, input: ["prompt": "a cat"], idempotencyKey: key, timeout: 5)

        #expect(!"\(result)".contains(key))
        #expect(!String(reflecting: result).contains(key))
        #expect(!"\(result)".contains("cdn.example.test"), "the output blob reached the description")
        // Still useful, and the key is still readable as a property for the collect flow.
        #expect("\(result)".contains("req-77"))
        #expect(result.idempotencyKey == key)
    }

    @Test("a non-finite number in input throws instead of terminating the process", arguments: [
        Double.nan, .infinity, -.infinity
    ])
    func a_non_finite_number_in_input_is_refused(value: Double) async throws {
        // Pins the DOCUMENTED outcome — `.unknown(RouterInputSerializationError)`, nothing sent
        // — for the shape callers reach by accident: `a / b` with `b == 0`.
        //
        // Worth knowing what this does and does not prove. It passes with
        // `containsNonFiniteNumber` removed, because `isValidJSONObject` already rejects these
        // on the platforms this package targets (measured). The value here is the contract, not
        // which of the two guards delivers it: were Foundation ever to admit a non-finite
        // number, `data(withJSONObject:)` would raise an uncatchable `NSInvalidArgumentException`
        // and take the caller's process down, and this test would catch that change.
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: ["cfg": value], timeout: 5)
        })
        guard case .unknown(let underlying)? = thrown as? ComfyError else {
            Issue.record("expected .unknown, got \(thrown)")
            return
        }
        #expect(underlying is RouterInputSerializationError)
        #expect(log.count == 0)
    }

    @Test("a non-finite number nested inside input is refused too")
    func a_nested_non_finite_number_is_refused() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let nested: [String: Any] = ["opts": ["scales": [1.0, Double.nan]]]
        let thrown = try #require(await capture {
            try await makeModels().run(Self.modelId, input: nested, timeout: 5)
        })
        #expect((thrown as? ComfyError).map { if case .unknown = $0 { true } else { false } } == true)
        #expect(log.count == 0)

        // A finite payload of the same shape still goes out — the guard is not over-broad.
        #expect(throws: Never.self) {
            _ = try RouterTransport.serializeInput(["opts": ["scales": [1.0, 2.5]]])
        }
    }

    @Test("the cap holds when the final permitted send is the one that 401s")
    func the_cap_holds_when_the_last_send_is_a_401() async throws {
        // The 401 branch throws `.authInvalid` BEFORE the collect guard, so a cap checked only
        // there is skipped entirely on that path: `withAuthRetry` refreshes, `collect` re-enters
        // and the deadline-only guard at the top fires send `maximumAttempts + 1`. The earlier
        // cap test cannot catch this because its 401 lands mid-sequence rather than on the
        // cap-th send.
        let log = RequestLog()
        let refreshCount = Counter()
        let tokenBox = TokenBox("stale-access-token")

        TestURLProtocol.install { request in
            if request.url?.path == "/oauth/token" {
                refreshCount.increment()
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                let body = #"{"access_token":"fresh-access-token","refresh_token":"new-refresh","expires_in":900}"#
                return (response, Data(body.utf8))
            }
            log.record(request)
            // Sends 1 and 2 are collectable; send 3 — the cap-th — is the credential 401.
            if log.count >= 3 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 401,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "X-Comfy-Error-Type": "unauthorized"]
                )!
                return (response, Data(#"{"detail":"unauthorized"}"#.utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 409,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "X-Comfy-Error-Type": "concurrency_limit_exceeded",
                    "Retry-After": "1"
                ]
            )!
            return (response, Data(#"{"error_type":"concurrency_limit_exceeded","detail":"busy"}"#.utf8))
        }
        defer { TestURLProtocol.uninstall() }

        let credential = ComfyCredential.oauthRefreshable(
            tokenProvider: { tokenBox.value },
            refreshProvider: { "current-refresh-token" },
            tokenStore: { tokenBox.set($0.accessToken) },
            expiryProvider: { Date().addingTimeInterval(3600) }
        )
        let session = TestURLProtocol.makeStubSession()
        let models = RouterModels(
            baseURL: RouterModels.defaultBaseURL,
            transport: RouterTransport(
                session: session,
                baseURL: RouterModels.defaultBaseURL,
                transport: Transport(
                    session: session,
                    baseURL: Self.cloudBaseURL,
                    credential: credential
                ),
                maximumAttempts: 3
            )
        )

        let thrown = try #require(await capture {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 60)
        })

        #expect(log.count == 3, "sent \(log.count) requests against a cap of 3")
        // And the run reports the key-bearing RouterError from the last answered send rather
        // than a bare `.authInvalid` or `.timeout`, so the generation stays collectable.
        let routerError = try #require(Self.routerError(from: thrown))
        #expect(routerError.errorType == .concurrencyLimitExceeded)
        #expect(routerError.idempotencyKey?.isEmpty == false)
    }

    @Test("the attempt cap is a per-run budget, not a per-collect one, so a 401 does not double it")
    func the_attempt_cap_survives_the_auth_retry() async throws {
        // `withAuthRetry` re-runs the whole `collect` closure after a 401 refresh. A counter
        // local to `collect` restarts at zero there, so one `run` could spend the whole cap,
        // take a 401, and spend it again — 2x the documented ceiling, each send re-uploading
        // the caller's entire input. The counter therefore lives at `run` scope.
        //
        // Script: collectable 409s until the 401 lands, then collectable 409s forever. With a
        // cap of 3 the run must stop at 3 SENDS in total, not 3 before and 3 after.
        let log = RequestLog()
        let refreshCount = Counter()
        let tokenBox = TokenBox("stale-access-token")

        TestURLProtocol.install { request in
            if request.url?.path == "/oauth/token" {
                refreshCount.increment()
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                let body = #"{"access_token":"fresh-access-token","refresh_token":"new-refresh","expires_in":900}"#
                return (response, Data(body.utf8))
            }
            log.record(request)
            // The SECOND run request 401s, which is what re-enters `collect`. Everything else
            // is a collectable 409 the loop would happily keep re-sending.
            if log.count == 2 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 401,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "X-Comfy-Error-Type": "unauthorized"]
                )!
                return (response, Data(#"{"detail":"unauthorized"}"#.utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 409,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "X-Comfy-Error-Type": "concurrency_limit_exceeded",
                    "Retry-After": "1"
                ]
            )!
            return (response, Data(#"{"error_type":"concurrency_limit_exceeded","detail":"busy"}"#.utf8))
        }
        defer { TestURLProtocol.uninstall() }

        let credential = ComfyCredential.oauthRefreshable(
            tokenProvider: { tokenBox.value },
            refreshProvider: { "current-refresh-token" },
            tokenStore: { tokenBox.set($0.accessToken) },
            expiryProvider: { Date().addingTimeInterval(3600) }
        )
        let session = TestURLProtocol.makeStubSession()
        let models = RouterModels(
            baseURL: RouterModels.defaultBaseURL,
            transport: RouterTransport(
                session: session,
                baseURL: RouterModels.defaultBaseURL,
                transport: Transport(
                    session: session,
                    baseURL: Self.cloudBaseURL,
                    credential: credential
                ),
                maximumAttempts: 3
            )
        )

        let thrown = try #require(await capture {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 60)
        })

        #expect(refreshCount.value == 1, "the 401 refresh did not fire, so the re-entry was never exercised")
        #expect(Self.routerError(from: thrown)?.errorType == .concurrencyLimitExceeded)
        #expect(log.count == 3, "sent \(log.count) run requests against a per-run cap of 3")
    }

    @Test("a base URL smuggling the real host into userinfo is refused", arguments: [
        "https://api.comfy.org@evil.test",
        "https://api.comfy.org:token@evil.test",
        "https://user@api.comfy.org"
    ])
    func a_base_url_carrying_userinfo_is_refused(base: String) async throws {
        // `https://api.comfy.org@evil.test` parses as user `api.comfy.org`, host `evil.test` —
        // so it clears the scheme/host/query/fragment checks while READING as the real Router
        // host to anyone auditing the configured string. Every run would then post the body,
        // the `Idempotency-Key` and the credential to `evil.test`.
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let models = makeModels(baseURL: URL(string: base)!)
        let thrown = try #require(await capture {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 5)
        })

        #expect(Self.rejectionIdentifier(thrown) == RouterTransport.invalidBaseURLReason)
        #expect(log.count == 0, "the credential went out to \(log.entries.first?.url?.host ?? "nil")")
    }

    @Test("the per-attempt bound is sampled after applyAuth, so a slow refresh cannot outlive the budget")
    func the_send_budget_is_sampled_after_apply_auth() async throws {
        // `applyAuth` is not free: in `.oauth` mode it awaits a caller-supplied `tokenProvider`
        // closure, an unbounded round trip this deadline does not cover. Sampling the remainder
        // BEFORE that await would stamp the request with a bound generated before an unbounded
        // wait — so a refresh slower than the budget would still fire a billable POST past the
        // caller's wall-clock deadline, carrying an over-generous idle timeout.
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        // A token provider that burns the whole budget before the request is built.
        let credential = ComfyCredential.oauth(tokenProvider: {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return Self.bearerToken
        })

        let thrown = try #require(await capture {
            try await makeModels(credential: credential)
                .run(Self.modelId, input: ["prompt": "a cat"], timeout: 1)
        })

        guard case .timeout? = thrown as? ComfyError else {
            Issue.record("expected .timeout, got \(thrown)")
            return
        }
        #expect(log.count == 0, "a billable POST went out after the budget had already passed")
    }

    @Test("a base URL carrying a path prefix keeps it, with the route appended once")
    func base_url_path_prefix_is_preserved() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let models = makeModels(baseURL: try #require(URL(string: "https://router.staging.test/edge/")))
        _ = try await models.run(Self.modelId, input: ["prompt": "a cat"])

        #expect(
            log.entries.first?.url?.absoluteString
                == "https://router.staging.test/edge/v2/models/bfl/flux-2-pro"
        )
    }

    // MARK: - Deadline

    /// `timeout` bounds the WHOLE call, so a re-send inherits the remainder.
    ///
    /// Before this, every attempt was handed a fresh copy of `timeout`, which made the
    /// documented wall-clock bound a per-attempt bound instead.
    @Test("a re-send inherits what is left of the budget rather than a fresh copy of it")
    func resend_inherits_the_remaining_budget() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    504,
                    headers: ["X-Comfy-Error-Type": "deadline_exceeded", "Retry-After": "1"],
                    body: #"{"error_type":"deadline_exceeded","detail":"still running"}"#
                ),
                Stub(200, body: Self.imageOutput)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], timeout: 30)

        #expect(log.count == 2)
        let sent = log.entries
        #expect(sent[0].timeoutInterval <= 30)
        #expect(
            sent[1].timeoutInterval < sent[0].timeoutInterval - 0.9,
            "the re-send restarted the clock instead of inheriting the remainder"
        )
    }

    // MARK: - Wall-clock deadline

    /// What a `run` that is supposed to stop on its own actually did.
    private enum BoundedOutcome {
        case threw(any Error)
        case returned
        /// The watchdog fired first — `run` outlived the budget it was given.
        case stillRunning
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: BoundedOutcome?
        var value: BoundedOutcome? { lock.lock(); defer { lock.unlock() }; return _value }
        func set(_ new: BoundedOutcome) { lock.lock(); defer { lock.unlock() }; _value = new }
    }

    /// Runs `operation` under a watchdog several times its own budget.
    ///
    /// The watchdog is what makes an unenforced deadline a test FAILURE rather than a hung
    /// suite: without a wall-clock stop these stubs never finish, and `await`ing them directly
    /// would park the whole run instead of reporting the bug.
    private func runBounded(
        watchdog: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> RouterRunResult
    ) async -> (outcome: BoundedOutcome, elapsed: TimeInterval) {
        let started = Date()
        let box = OutcomeBox()
        let work = Task {
            do {
                _ = try await operation()
                box.set(.returned)
            } catch {
                box.set(.threw(error))
            }
        }

        while box.value == nil, Date().timeIntervalSince(started) < watchdog {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let elapsed = Date().timeIntervalSince(started)
        guard let outcome = box.value else {
            // Leave nothing holding the stub behind this test.
            work.cancel()
            return (.stillRunning, elapsed)
        }
        return (outcome, elapsed)
    }

    /// `#expect`s that `outcome` is a `ComfyError.timeout`, naming what it was instead.
    ///
    /// `.cancelled` is called out by name because it is the specific wrong answer the race is
    /// written around: the deadline is enforced BY cancelling, and `collect` translates every
    /// cancellation point to `.cancelled`, so a naive race reports the SDK's own deadline as
    /// "the caller cancelled me".
    private func expectTimeout(_ outcome: BoundedOutcome, _ what: String) {
        switch outcome {
        case .stillRunning:
            Issue.record("\(what): run outlived its budget and the watchdog had to stop it")
        case .returned:
            Issue.record("\(what): run returned a result instead of timing out")
        case .threw(let error):
            guard let comfy = error as? ComfyError else {
                Issue.record("\(what): expected ComfyError.timeout, got \(error)")
                return
            }
            if case .cancelled = comfy {
                Issue.record("\(what): the deadline surfaced as .cancelled, not .timeout")
                return
            }
            guard case .timeout = comfy else {
                Issue.record("\(what): expected ComfyError.timeout, got \(comfy)")
                return
            }
        }
    }

    /// Waits, bounded, for the loading system to finish tearing the stubbed request down.
    ///
    /// `stopLoading` is delivered by `URLSession`'s own machinery and can land a moment AFTER
    /// the cancellation error reaches the awaiting task, so reading the counter once is a
    /// race. Returns the count it settled on.
    private func awaitTeardown() async -> Int {
        var waited = 0
        while HoldingURLProtocol.stoppedCount < 1, waited < 400 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            waited += 1
        }
        return HoldingURLProtocol.stoppedCount
    }

    /// A `RouterModels` whose session is wired to ``HoldingURLProtocol`` instead of the
    /// canned-response stub, sharing the same `Transport` the real client uses.
    private func makeHoldingModels(credential: ComfyCredential = .apiKey(apiKey)) -> RouterModels {
        let session = HoldingURLProtocol.makeSession()
        let transport = Transport(
            session: session,
            baseURL: Self.cloudBaseURL,
            credential: credential
        )
        return RouterModels(
            baseURL: RouterModels.defaultBaseURL,
            transport: RouterTransport(
                session: session,
                baseURL: RouterModels.defaultBaseURL,
                transport: transport
            )
        )
    }

    /// Criterion, not proof: measured against a reverted wall-clock stop this test still
    /// PASSES, because a fully silent attempt is exactly the shape
    /// `URLRequest.timeoutInterval` already catches — it is an idle timeout and nothing is
    /// resetting it. It is here so the documented bound stays pinned for this shape too, with
    /// the right error identity. The test below it is the one that fails without the new code.
    @Test("an attempt that never answers stops at the deadline rather than hanging")
    func silent_attempt_stops_at_the_deadline() async throws {
        HoldingURLProtocol.install(mode: .silent)
        defer { HoldingURLProtocol.uninstall() }

        let models = makeHoldingModels()
        let (outcome, elapsed) = await runBounded(watchdog: 8) {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 1.5)
        }

        expectTimeout(outcome, "silent hold")
        #expect(elapsed < 4, "the deadline landed \(elapsed)s in, far past the 1.5s budget")
        #expect(HoldingURLProtocol.startedCount == 1)
        #expect(await awaitTeardown() >= 1, "the in-flight request was left running")
    }

    /// The case the per-attempt `URLRequest.timeoutInterval` clamp cannot cover.
    ///
    /// That clamp is an IDLE timeout — it measures the gap between bytes and resets every time
    /// data arrives — so a server, proxy or stalled connection that dribbles something every
    /// few seconds keeps ONE attempt alive indefinitely, with the collect loop parked inside
    /// the transport call where its top-of-loop deadline guard never runs. Measured before the
    /// wall-clock stop existed: a 0.1s trickle against a 1s request timeout was still running
    /// at 6s and would have run forever.
    @Test("an attempt that trickles data forever still stops at the deadline")
    func trickling_attempt_stops_at_the_deadline() async throws {
        HoldingURLProtocol.install(mode: .trickle)
        defer { HoldingURLProtocol.uninstall() }

        let models = makeHoldingModels()
        let (outcome, elapsed) = await runBounded(watchdog: 8) {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 1.5)
        }

        expectTimeout(outcome, "trickling hold")
        #expect(elapsed < 4, "the deadline landed \(elapsed)s in, far past the 1.5s budget")
        #expect(HoldingURLProtocol.startedCount == 1, "the loop re-sent past its own deadline")
        #expect(await awaitTeardown() >= 1, "the in-flight request was left running")
    }

    /// The other half of the same seam: caller cancellation must NOT be reported as a timeout.
    ///
    /// The existing cancellation test cancels during the collect *sleep*; this one cancels
    /// while a request is in flight, which is the path the deadline race sits on.
    @Test("cancelling while a request is in flight still surfaces .cancelled, not .timeout")
    func cancellation_in_flight_surfaces_cancelled() async throws {
        HoldingURLProtocol.install(mode: .trickle)
        defer { HoldingURLProtocol.uninstall() }

        let models = makeHoldingModels()
        // A budget far larger than this test's own patience, so anything but `.cancelled`
        // means the wrong mechanism answered.
        let task = Task {
            try await models.run(Self.modelId, input: ["prompt": "a cat"], timeout: 600)
        }

        var waited = 0
        while HoldingURLProtocol.startedCount < 1, waited < 400 {
            try await Task.sleep(nanoseconds: 5_000_000)
            waited += 1
        }
        try #require(HoldingURLProtocol.startedCount >= 1, "the request never reached the stub")
        task.cancel()

        let thrown = try #require(await capture { try await task.value })
        guard case ComfyError.cancelled = try #require(thrown as? ComfyError) else {
            Issue.record("expected .cancelled, got \(thrown)")
            return
        }
        #expect(await awaitTeardown() >= 1, "the in-flight request was left running")
    }

    // MARK: - Client wiring

    @Test("ComfyCloudClient exposes models on the contract's default host")
    func client_exposes_models_on_the_default_host() {
        let client = ComfyCloudClient(apiKey: "irrelevant")
        #expect(client.models.baseURL == RouterModels.defaultBaseURL)
        #expect(RouterModels.defaultBaseURL.absoluteString == "https://api.comfy.org")
        #expect(RouterModels.defaultBaseURL == RouterConstants.defaultBaseURL)
    }

    @Test("routerBaseURL redirects the Router surface without touching the workflow surface")
    func router_base_url_override_is_honoured() {
        let staging = URL(string: "https://router.staging.test")!
        let client = ComfyCloudClient(credential: .apiKey("irrelevant"), routerBaseURL: staging)
        #expect(client.models.baseURL == staging)
    }

    @Test("a base URL with a trailing slash resolves to the same route, not a doubled separator")
    func trailing_slash_base_url_does_not_double_the_separator() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let models = makeModels(baseURL: URL(string: "https://router.staging.test/")!)
        _ = try await models.run(Self.modelId, input: ["prompt": "a cat"])

        #expect(
            log.entries.first?.url?.absoluteString
                == "https://router.staging.test/v2/models/bfl/flux-2-pro"
        )
    }

    // MARK: - respondAsync and the 202 queue handoff

    private static let statusPath = "/v2/models/bfl/flux-2-pro/requests/queue-1/status"
    private static let resultPath = "/v2/models/bfl/flux-2-pro/requests/queue-1"
    private static let preferenceApplied = ["Preference-Applied": "respond-async"]

    /// The handoff body, whose URLs point off-origin: following any of them is a failure.
    private static let handoffBody = """
    {"request_id":"queue-1","status":"IN_QUEUE","queue_position":3,\
    "status_url":"https://evil.example.test/s","response_url":"https://evil.example.test/r",\
    "cancel_url":"https://evil.example.test/c"}
    """

    /// Answers each route from its own script, repeating the last entry. A `nil` result stub
    /// fails in transit with `resultFailure` instead of answering.
    private func installHandoffStub(
        run: [Stub],
        status: [Stub] = [Stub(200, body: #"{"request_id":"queue-1","status":"COMPLETED"}"#)],
        result: Stub? = Stub(200, headers: ["X-Comfy-Request-Id": "fetch-req"], body: imageOutput),
        resultFailure: URLError.Code = .timedOut,
        log: RequestLog
    ) {
        TestURLProtocol.install { request in
            log.record(request)
            let path = request.url?.path ?? ""
            let stub: Stub
            if request.httpMethod == "POST" {
                stub = run[min(log.entries.filter { $0.method == "POST" }.count, run.count) - 1]
            } else if path.hasSuffix("/status") {
                stub = status[min(Self.reads(log, Self.statusPath), status.count) - 1]
            } else if let result {
                stub = result
            } else {
                throw URLError(resultFailure)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
                headerFields: stub.headers.merging(["Content-Type": "application/json"]) { old, _ in old }
            )!
            return (response, Data(stub.body.utf8))
        }
    }

    private static func reads(_ log: RequestLog, _ path: String) -> Int {
        log.entries.filter { $0.url?.path == path }.count
    }

    /// One `POST`, no cancel, and nothing sent off-origin.
    private static func expectSubmittedOnce(_ log: RequestLog, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(log.entries.filter { $0.method == "POST" }.count == 1, sourceLocation: sourceLocation)
        #expect(!log.entries.contains { $0.method == "PUT" }, sourceLocation: sourceLocation)
        #expect(log.entries.allSatisfy { $0.url?.host == "api.comfy.org" }, sourceLocation: sourceLocation)
    }

    private static func detachedHandle(from error: (any Error)?) -> RouterRequestHandle? {
        guard case .unknown(let underlying)? = error as? ComfyError,
              let detached = underlying as? RouterRequestDetached,
              detached.cancellationError == nil else { return nil }
        return detached.handle
    }

    @Test("no Prefer header is sent by default, and one is when opted in; a 200 reads the same either way", arguments: [false, true])
    func a_200_is_unchanged_whether_or_not_opted_in(optedIn: Bool) async throws {
        let log = RequestLog()
        installStub([Stub(200, headers: ["X-Comfy-Request-Id": "run-req"], body: Self.imageOutput)], log: log)
        defer { TestURLProtocol.uninstall() }

        let models = makeModels()
        let result = optedIn
            ? try await models.run(Self.modelId, input: ["prompt": "a cat"], respondAsync: true)
            : try await models.run(Self.modelId, input: ["prompt": "a cat"])

        #expect(log.count == 1)
        #expect(log.entries[0].headers["Prefer"] == (optedIn ? "respond-async" : nil))
        #expect(log.entries[0].headers["Idempotency-Key"] == result.idempotencyKey)
        #expect(result.data == Data(Self.imageOutput.utf8))
        #expect(result.requestId == "run-req")
        #expect(!result.handedOff)
    }

    @Test("an in-call re-send keeps Prefer, the key and the bytes, and a 202 is polled to the native result with one accepted POST")
    func a_handoff_after_a_resend_is_polled_to_the_result() async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [
                Stub(
                    409,
                    headers: ["X-Comfy-Error-Type": "concurrency_limit_exceeded", "Retry-After": "1"],
                    body: #"{"error_type":"concurrency_limit_exceeded","detail":"in flight"}"#
                ),
                Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().run(
            Self.modelId, input: ["prompt": "a cat"], respondAsync: true, idempotencyKey: "key-1", timeout: 30
        )

        let posts = log.entries.filter { $0.method == "POST" }
        #expect(posts.count == 2)
        #expect(posts.allSatisfy { $0.headers["Prefer"] == "respond-async" })
        #expect(posts.allSatisfy { $0.headers["Idempotency-Key"] == "key-1" })
        #expect(posts[0].body == posts[1].body)
        #expect(result.handedOff)
        #expect(result.data == Data(Self.imageOutput.utf8))
    }

    @Test("a 202 handoff is polled on the contract's own routes and reports the RUN request's identity")
    func a_handoff_is_polled_and_reports_the_run_request() async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(
                202,
                headers: ["preference-applied": "respond-async", "X-Comfy-Request-Id": "run-req"],
                body: Self.handoffBody
            )],
            status: [
                Stub(200, body: #"{"request_id":"queue-1","status":"IN_PROGRESS"}"#),
                Stub(200, body: #"{"request_id":"queue-1","status":"COMPLETED"}"#)
            ],
            result: Stub(
                200,
                headers: ["X-Comfy-Request-Id": "fetch-req", "Idempotent-Replayed": "true"],
                body: Self.imageOutput
            ),
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().run(
            Self.modelId, input: ["prompt": "a cat"], respondAsync: true, idempotencyKey: "key-1", timeout: 30
        )

        Self.expectSubmittedOnce(log)
        #expect(log.entries.map { $0.url?.path } == [
            "/v2/models/bfl/flux-2-pro", Self.statusPath, Self.statusPath, Self.resultPath
        ])
        // The preference and the key belong to the run, not to the reads that follow it.
        #expect(log.entries.dropFirst().allSatisfy {
            $0.headers["Prefer"] == nil && $0.headers["Idempotency-Key"] == nil
        })
        #expect(result.output["images"][0]["url"].stringValue == "https://cdn.example.test/a.png")
        #expect(result.requestId == "run-req")
        #expect(result.idempotencyKey == "key-1")
        #expect(!result.replayed)
        #expect(result.handedOff)
    }

    @Test("a replayed 202 is followed without opting in, and a 202 with no request id reports none")
    func a_replayed_handoff_is_followed_without_opt_in() async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: ["Idempotent-Replayed": "true"], body: Self.handoffBody)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().run(Self.modelId, input: ["prompt": "a cat"])

        Self.expectSubmittedOnce(log)
        #expect(log.entries[0].headers["Prefer"] == nil)
        #expect(result.handedOff)
        #expect(result.replayed)
        #expect(result.requestId == nil)
    }

    @Test("a 202 that is not a handoff, or names no usable request_id, is an error and is not polled", arguments: [
        ([:], handoffBody),
        (["Preference-Applied": "return=minimal"], handoffBody),
        (preferenceApplied, "{}"),
        (preferenceApplied, "[]"),
        (preferenceApplied, "not json"),
        (preferenceApplied, #"{"request_id":""}"#),
        (preferenceApplied, #"{"request_id":7}"#),
        (preferenceApplied, #"{"request_id":".."}"#),
        (preferenceApplied, #"{"request_id":"a/../../b"}"#),
        (["Idempotent-Replayed": "true"], "{}"),
        (["Idempotent-Replayed": "false"], handoffBody),
        (["Idempotent-Replayed": ""], handoffBody)
    ] as [([String: String], String)])
    func an_unfollowable_202_is_an_error(headers: [String: String], body: String) async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: headers.merging(["X-Comfy-Request-Id": "run-req"]) { old, _ in old }, body: body)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(
                Self.modelId, input: ["prompt": "a cat"], respondAsync: true, idempotencyKey: "key-1", timeout: 5
            )
        }

        let routerError = try #require(thrown.flatMap(Self.routerError(from:)))
        #expect(routerError.errorType == .unknown("comfy-sdk/undeclared_status_202"))
        #expect(routerError.idempotencyKey == "key-1")
        #expect(routerError.requestId == "run-req")
        #expect(log.count == 1)
    }

    @Test("a handed-off completion that reports an error_type throws it typed, and fetches no result")
    func a_failed_completion_is_thrown_typed() async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)],
            status: [Stub(200, body: """
            {"request_id":"queue-1","status":"COMPLETED","error_type":"content_policy_violation",\
            "upstream_detail":"blocked"}
            """)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(
                Self.modelId, input: ["prompt": "a cat"], respondAsync: true, idempotencyKey: "key-1", timeout: 5
            )
        }

        let routerError = try #require(thrown.flatMap(Self.routerError(from:)))
        #expect(routerError.errorType == .contentPolicyViolation)
        #expect(routerError.upstreamDetail == "blocked")
        #expect(routerError.idempotencyKey == "key-1")
        #expect(Self.reads(log, Self.resultPath) == 0)
        Self.expectSubmittedOnce(log)
    }

    @Test("Preference-Applied is read as RFC 7240 writes it", arguments: [
        ("respond-async", true),
        ("Respond-Async", true),
        ("wait=10, respond-async", true),
        ("wait=10,\trespond-async ", true),
        ("respond-async; foo=bar", true),
        ("respond-async=1", true),
        (#"foo="a\"b, respond-async", respond-async"#, true),
        (#"foo="x, respond-async""#, false),
        (#"foo="x, respond-async; y""#, false),
        (#"foo="a\", respond-async""#, false),
        ("foo; respond-async", false),
        ("foo=respond-async", false),
        ("return=minimal", false),
        ("respond-asynchronously", false),
        ("", false)
    ])
    func preference_applied_parsing(value: String, applied: Bool) {
        #expect(RouterTransport.namesRespondAsync(value) == applied)
    }

    @Test("time running out after a handoff throws the handle and cancels nothing", arguments: [
        Stub(200, body: #"{"request_id":"queue-1","status":"IN_PROGRESS"}"#),
        // Polls that were being refused when time ran out must not lose the handle either.
        Stub(503, headers: ["X-Comfy-Error-Type": "service_unavailable"])
    ])
    private func a_timeout_after_a_handoff_carries_the_handle(status: Stub) async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)],
            status: [status],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(
                Self.modelId, input: ["prompt": "a cat"], respondAsync: true, idempotencyKey: "key-1", timeout: 1
            )
        }

        let handle = try #require(Self.detachedHandle(from: thrown), "got \(String(describing: thrown))")
        #expect(handle.requestId == "queue-1")
        #expect(handle.model == Self.modelId)
        #expect(handle.queuePosition == 3)
        #expect(handle.idempotencyKey == "key-1")
        #expect(Self.reads(log, Self.statusPath) == 1)
        Self.expectSubmittedOnce(log)

        // And the handle works: it collects the same run once the queue has finished it.
        // Released first: `install` blocks while another stub is held.
        TestURLProtocol.uninstall()
        installHandoffStub(run: [Stub(500)], log: RequestLog())
        #expect(try await handle.result(timeout: 0).data == Data(Self.imageOutput.utf8))
    }

    @Test("a result download that times out after a handoff throws the handle too")
    func a_result_fetch_timeout_carries_the_handle() async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)], result: nil, log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], respondAsync: true, timeout: 5)
        }

        #expect(Self.detachedHandle(from: thrown)?.requestId == "queue-1")
        // The floor, not the 5 s the caller gave the call.
        let fetch = try #require(log.entries.last { $0.url?.path == Self.resultPath })
        #expect(fetch.timeoutInterval > 50)
        Self.expectSubmittedOnce(log)
    }

    @Test("a result download that drops or is answered 5xx after a handoff throws the handle", arguments: [
        URLError.Code.networkConnectionLost, .notConnectedToInternet, nil
    ])
    func a_transient_result_fetch_failure_carries_the_handle(failure: URLError.Code?) async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)],
            result: failure == nil ? Stub(500, body: "{}") : nil,
            resultFailure: failure ?? .timedOut,
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(Self.modelId, input: ["prompt": "a cat"], respondAsync: true, timeout: 5)
        }

        #expect(Self.detachedHandle(from: thrown)?.requestId == "queue-1", "got \(String(describing: thrown))")
        Self.expectSubmittedOnce(log)
    }

    @Test("a result that is permanently gone is thrown typed, not as a handle to try again")
    func an_expired_result_is_thrown_typed() async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)],
            result: Stub(410, headers: ["X-Comfy-Error-Type": "result_expired"], body: "{}"),
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().run(
                Self.modelId, input: ["prompt": "a cat"], respondAsync: true, idempotencyKey: "key-1", timeout: 5
            )
        }

        let routerError = try #require(thrown.flatMap(Self.routerError(from:)))
        #expect(routerError.errorType == .resultExpired)
        #expect(routerError.idempotencyKey == "key-1")
        Self.expectSubmittedOnce(log)
    }

    @Test("a budget the POST already spent still looks at the queue once and collects a finished run")
    func a_spent_budget_still_collects_a_finished_run() async throws {
        let log = RequestLog()
        installHandoffStub(run: [Stub(500)], log: log)
        defer { TestURLProtocol.uninstall() }

        let session = TestURLProtocol.makeStubSession()
        let transport = RouterTransport(
            session: session,
            baseURL: RouterModels.defaultBaseURL,
            transport: Transport(session: session, baseURL: Self.cloudBaseURL, credential: .apiKey(Self.apiKey))
        )
        let handoff = try #require(RouterTransport.runHandoff(
            headers: Self.preferenceApplied, body: Data(Self.handoffBody.utf8)
        ))
        let result = try await transport.followHandoff(
            handoff,
            path: try RouterTransport.parseModelId(Self.modelId),
            model: Self.modelId,
            idempotencyKey: "key-1",
            deadline: ContinuousClock.now.advanced(by: .seconds(-1))
        )

        #expect(result.handedOff)
        #expect(log.entries.map { $0.url?.path } == [Self.statusPath, Self.resultPath])
    }

    @Test("a deadline that lands after the 202 was read, but before it was returned, keeps the handoff", arguments: [true, false])
    func a_deadline_winning_over_a_recognized_handoff_keeps_it(finished: Bool) async throws {
        let log = RequestLog()
        installHandoffStub(
            run: [Stub(202, headers: Self.preferenceApplied, body: Self.handoffBody)],
            status: [Stub(200, body: #"{"request_id":"queue-1","status":"\#(finished ? "COMPLETED" : "IN_PROGRESS")"}"#)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let recognized = Counter()
        let session = TestURLProtocol.makeStubSession()
        let transport = RouterTransport(
            session: session,
            baseURL: RouterModels.defaultBaseURL,
            transport: Transport(session: session, baseURL: Self.cloudBaseURL, credential: .apiKey(Self.apiKey)),
            // Holds the answer until the race cancels it, so the timer always wins.
            handoffRecognized: {
                recognized.increment()
                try? await Task.sleep(for: .seconds(60))
            }
        )
        func run() async throws -> RouterRunResult {
            try await transport.run(
                path: RouterTransport.parseModelId(Self.modelId),
                model: Self.modelId,
                body: Data("{}".utf8),
                respondAsync: true,
                idempotencyKey: "key-1",
                timeout: 1
            )
        }

        if finished {
            let result = try await run()
            #expect(result.handedOff)
            #expect(result.data == Data(Self.imageOutput.utf8))
        } else {
            let thrown = await capture { try await run() }
            let handle = try #require(Self.detachedHandle(from: thrown), "got \(String(describing: thrown))")
            #expect(handle.requestId == "queue-1")
            #expect(handle.idempotencyKey == "key-1")
        }
        #expect(recognized.value == 1)
        #expect(Self.reads(log, Self.statusPath) == 1)
        Self.expectSubmittedOnce(log)
    }

    @Test("a 401 while polling refreshes and re-polls without re-sending the POST")
    func a_401_while_polling_does_not_repost() async throws {
        let log = RequestLog()
        let refreshCount = Counter()
        let tokenBox = TokenBox("stale-access-token")

        TestURLProtocol.install { request in
            let status: Int
            var headers = ["Content-Type": "application/json"]
            let body: String
            if request.url?.path == "/oauth/token" {
                refreshCount.increment()
                (status, body) = (200, #"{"access_token":"fresh-access-token","refresh_token":"r","expires_in":900}"#)
            } else {
                log.record(request)
                if request.httpMethod == "POST" {
                    headers["Preference-Applied"] = "respond-async"
                    (status, body) = (202, Self.handoffBody)
                } else if request.value(forHTTPHeaderField: "Authorization") != "Bearer fresh-access-token" {
                    headers["X-Comfy-Error-Type"] = "unauthorized"
                    (status, body) = (401, #"{"detail":"unauthorized"}"#)
                } else if request.url?.path == Self.statusPath {
                    (status, body) = (200, #"{"request_id":"queue-1","status":"COMPLETED"}"#)
                } else {
                    (status, body) = (200, Self.imageOutput)
                }
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
            )!
            return (response, Data(body.utf8))
        }
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels(credential: .oauthRefreshable(
            tokenProvider: { tokenBox.value },
            refreshProvider: { "current-refresh-token" },
            tokenStore: { tokenBox.set($0.accessToken) },
            expiryProvider: { Date().addingTimeInterval(3600) }
        )).run(Self.modelId, input: ["prompt": "a cat"], respondAsync: true, timeout: 30)

        #expect(result.handedOff)
        #expect(refreshCount.value == 1)
        #expect(Self.reads(log, Self.statusPath) == 2)
        Self.expectSubmittedOnce(log)
    }

    // MARK: - Helpers

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0
        func increment() { lock.lock(); defer { lock.unlock() }; _value += 1 }
        var value: Int { lock.lock(); defer { lock.unlock() }; return _value }
    }

    private final class TokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: String
        init(_ initial: String) { _value = initial }
        var value: String { lock.lock(); defer { lock.unlock() }; return _value }
        func set(_ new: String) { lock.lock(); defer { lock.unlock() }; _value = new }
    }

    /// Runs `body` and returns the error it threw, or `nil` if it succeeded.
    ///
    /// `#expect(throws:)` cannot hand back the thrown value, and every error assertion in this
    /// file needs to read fields off it (`errorType`, `retryAfter`, the rejection identifier).
    private func capture<T>(_ body: () async throws -> T) async -> (any Error)? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }
}
