import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("RateLimited: one view over both surfaces' rate_limited errors", .serialized)
struct RateLimitedTests {

    // MARK: - Fixtures

    private func installStub(status: Int, headers: [String: String], body: String = "{}") {
        TestURLProtocol.install { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
            )!
            return (response, Data(body.utf8))
        }
    }

    private func makeTransport(session: URLSession) -> Transport {
        Transport(
            session: session,
            baseURL: URL(string: "https://example.test")!,
            credential: .apiKey("test-key")
        )
    }

    /// The error a workflow-surface call throws for a `429` with these headers.
    private func workflowError(headers: [String: String]) async throws -> ComfyError {
        installStub(status: 429, headers: headers)
        defer { TestURLProtocol.uninstall() }
        let transport = makeTransport(session: TestURLProtocol.makeStubSession())
        do {
            _ = try await transport.fetchJobStatus(id: "job-1")
        } catch {
            return try #require(error as? ComfyError)
        }
        throw NoErrorThrown()
    }

    /// The error a Router run throws for a `429` in this bucket.
    ///
    /// The run's budget is 5 seconds, so a longer `Retry-After` does not fit in it and the
    /// refusal is thrown at once instead of being waited out.
    private func routerError(bucket: String, headers: [String: String] = [:]) async throws -> ComfyError {
        installStub(
            status: 429,
            headers: headers.merging(["X-Comfy-Error-Type": bucket]) { $1 },
            body: #"{"error_type":"\#(bucket)","detail":"slow down"}"#
        )
        defer { TestURLProtocol.uninstall() }
        let session = TestURLProtocol.makeStubSession()
        let models = RouterModels(
            baseURL: RouterModels.defaultBaseURL,
            transport: RouterTransport(
                session: session,
                baseURL: RouterModels.defaultBaseURL,
                transport: makeTransport(session: session)
            )
        )
        do {
            _ = try await models.run("bfl/flux-2-pro", input: ["prompt": "a cat"], timeout: 5)
        } catch {
            return try #require(error as? ComfyError)
        }
        throw NoErrorThrown()
    }

    private struct NoErrorThrown: Error {}

    // MARK: - Workflow surface

    @Test("a workflow 429 yields its Retry-After and no request id")
    func workflow_429() async throws {
        let error = try await workflowError(headers: ["Retry-After": "30", "X-Comfy-Request-Id": "req-1"])
        guard case .rateLimited(retryAfter: 30) = error else {
            Issue.record("the thrown case changed: \(error)")
            return
        }
        #expect(error.rateLimit == RateLimited(retryAfter: 30, requestId: nil))
    }

    @Test("a workflow 429 without a usable Retry-After is still a rate limit, with a nil delay",
          arguments: [nil, "0", "-5", "soon", "inf", "nan", "1e300", "9223372036854775807",
                      "0x1p40", "1.5", "604801", "Wed, 21 Oct 2026 07:28:00 GMT"] as [String?])
    func workflow_429_without_usable_delay(header: String?) async throws {
        let error = try await workflowError(headers: header.map { ["Retry-After": $0] } ?? [:])
        let limit = try #require(error.rateLimit)
        #expect(limit.retryAfter == nil)
    }

    // MARK: - Router surface

    @Test("a Router 429 rate_limited yields its Retry-After and request id")
    func router_429() async throws {
        let error = try await routerError(
            bucket: "rate_limited",
            headers: ["Retry-After": "120", "X-Comfy-Request-Id": "req-abc"]
        )
        guard case .router(let router) = error else {
            Issue.record("the thrown case changed: \(error)")
            return
        }
        #expect(router.detail == "slow down")
        #expect(router.idempotencyKey != nil)
        #expect(error.rateLimit == RateLimited(retryAfter: 120, requestId: "req-abc"))
    }

    @Test("a Router 429 rate_limited without a Retry-After has a nil delay and keeps its request id")
    func router_429_without_delay() async throws {
        let error = try await routerError(bucket: "rate_limited", headers: ["X-Comfy-Request-Id": "req-abc"])
        #expect(error.rateLimit == RateLimited(retryAfter: nil, requestId: "req-abc"))
    }

    @Test("the other Router 429 buckets are not rate limits",
          arguments: ["concurrency_limit_exceeded", "queue_backlog_full", "a_future_bucket"])
    func other_router_429_buckets(bucket: String) async throws {
        let error = try await routerError(bucket: bucket, headers: ["Retry-After": "120"])
        guard case .router(let router) = error else {
            Issue.record("expected a Router error, got \(error)")
            return
        }
        #expect(router.httpStatus == 429)
        #expect(router.errorType.rawValue == bucket)
        #expect(error.rateLimit == nil)
    }

    // MARK: - The view itself

    @Test("among the known Router buckets only rate_limited is a rate limit")
    func only_one_router_bucket_maps() {
        let mapped = RouterErrorType.known.filter { bucket in
            let error = RouterError(errorType: bucket, httpStatus: 429, detail: "", idempotencyKey: nil)
            return ComfyError.router(error).rateLimit != nil
        }
        #expect(mapped == [.rateLimited])
    }

    @Test("every unrelated ComfyError case yields nil")
    func unrelated_cases() {
        let cases: [ComfyError] = [
            .authInvalid, .authExpired, .authStateMismatch, .authCancelled,
            .authCodeRejected(code: nil, detail: nil),
            .network(underlying: URLError(.timedOut)),
            .offline, .timeout,
            .serverRejected(reason: .quotaExceeded),
            .contentFiltered,
            .jobFailed(phase: "execution"),
            .cancelled,
            .unknown(underlying: URLError(.badServerResponse)),
        ]
        for error in cases {
            #expect(error.rateLimit == nil, "\(error)")
        }
    }

    @Test("an unusable delay reads nil, never 0",
          arguments: [0, -1, 0.5, 1.5, 604_801, 1e300, .infinity, -.infinity, .nan] as [TimeInterval])
    func unusable_delays(delay: TimeInterval) {
        #expect(RateLimited(retryAfter: delay).retryAfter == nil)
    }

    @Test("a whole-second delay up to a week is kept", arguments: [1, 120, 604_800] as [TimeInterval])
    func usable_delays(delay: TimeInterval) {
        #expect(RateLimited(retryAfter: delay).retryAfter == delay)
    }

    @Test("the description is safe to log")
    func description_is_bounded_and_single_line() {
        #expect("\(RateLimited(retryAfter: nil))" == "RateLimited(retryAfter: nil, requestId: nil)")
        #expect("\(RateLimited(retryAfter: 2, requestId: "req-1"))"
            == "RateLimited(retryAfter: 2.0s, requestId: req-1)")
        let hostile = RateLimited(retryAfter: 1, requestId: "a\nb" + String(repeating: "x", count: 5_000))
        #expect(!"\(hostile)".contains("\n"))
        #expect(String(reflecting: hostile).utf8.count < 600)
    }
}
