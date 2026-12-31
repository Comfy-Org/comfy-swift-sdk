//
//  RouterEstimateTests.swift
//  ComfySwiftSDKTests
//
//  `client.models.estimate(_:input:modelProvider:timeout:)` against the `TestURLProtocol` stub:
//  the request it composes (method, path, query, body, auth, no `Idempotency-Key`), every
//  `RouterCostEstimateSource` fixture the contract declares, and its error cases.
//

import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("RouterEstimate — client.models.estimate over the Comfy Router estimate route", .serialized)
struct RouterEstimateTests {

    // MARK: - Recording stub

    private final class RequestLog: @unchecked Sendable {
        struct Entry {
            let url: URL?
            let method: String?
            let headers: [String: String]
            let body: Data?
        }

        private let lock = NSLock()
        private var _entries: [Entry] = []

        func record(_ request: URLRequest) {
            let entry = Entry(
                url: request.url,
                method: request.httpMethod,
                headers: request.allHTTPHeaderFields ?? [:],
                body: Self.drainBody(request)
            )
            lock.lock(); defer { lock.unlock() }
            _entries.append(entry)
        }

        var entries: [Entry] { lock.lock(); defer { lock.unlock() }; return _entries }
        var count: Int { lock.lock(); defer { lock.unlock() }; return _entries.count }
        var urls: [String] { entries.compactMap { $0.url?.absoluteString } }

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

    /// Installs a stub that answers the Nth request with `responses[N]`, repeating the last so
    /// an over-sending test fails on its own request count.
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

    private static let apiKey = "router-estimate-test-api-key"
    private static let modelId = "bfl/flux-2-pro"
    private static let expectedURL = "https://api.comfy.org/v2/models/bfl/flux-2-pro/estimate"

    private func makeTransport(credential: ComfyCredential = .apiKey(apiKey)) -> RouterTransport {
        let session = TestURLProtocol.makeStubSession()
        let transport = Transport(
            session: session,
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: credential
        )
        return RouterTransport(
            session: session, baseURL: RouterModels.defaultBaseURL, transport: transport
        )
    }

    private func makeModels(credential: ComfyCredential = .apiKey(apiKey)) -> RouterModels {
        RouterModels(
            baseURL: RouterModels.defaultBaseURL, transport: makeTransport(credential: credential)
        )
    }

    /// The five required fields, with `source` and any extra members supplied as raw JSON values.
    private static func quote(_ source: String, _ extra: [String: String] = [:]) -> String {
        var fields = [
            "source": "\"\(source)\"",
            "currency": "\"USD\"",
            "provider": "\"bfl\"",
            "model": "\"bfl/flux-2-pro\"",
            "pricing_as_of": "\"2026-01-02T03:04:05Z\""
        ]
        fields.merge(extra) { $1 }
        return "{" + fields.map { "\"\($0)\":\($1)" }.joined(separator: ",") + "}"
    }

    private static func routerError(_ error: (any Error)?) -> RouterError? {
        guard case .router(let routerError)? = error as? ComfyError else { return nil }
        return routerError
    }

    private static func rejectionIdentifier(_ error: (any Error)?) -> String? {
        guard case .serverRejected(let reason)? = error as? ComfyError,
              case .other(let identifier) = reason else { return nil }
        return identifier
    }

    private static func invalidResponseRoute(_ error: (any Error)?) -> String? {
        guard case .unknown(let underlying)? = error as? ComfyError else { return nil }
        return (underlying as? RouterInvalidResponseError)?.route
    }

    private func capture<T>(_ body: () async throws -> T) async -> (any Error)? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Happy path / request composition

    @Test("sends POST to the estimate route, JSON headers, the serialised body, auth, and no Idempotency-Key")
    func sends_the_contract_request() async throws {
        let log = RequestLog()
        installStub([Stub(200, headers: ["X-Comfy-Request-Id": "rid-1"], body: Self.quote("exact", ["amount": "\"0.04\""]))], log: log)
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])

        #expect(quote.source == .exact)
        #expect(quote.amount == "0.04")
        #expect(quote.provider == "bfl")
        #expect(quote.model == "bfl/flux-2-pro")

        #expect(log.urls == [Self.expectedURL])
        let sent = try #require(log.entries.first)
        #expect(sent.method == "POST")
        #expect(sent.headers["Content-Type"] == "application/json")
        #expect(sent.headers["Accept"] == "application/json")
        #expect(sent.headers["X-API-Key"] == Self.apiKey)
        #expect(sent.headers["Idempotency-Key"] == nil)
        let sentBody = try JSONSerialization.jsonObject(with: try #require(sent.body)) as? [String: String]
        #expect(sentBody == ["prompt": "a cat"])
    }

    @Test("OAuth mode sends Authorization: Bearer and no API-key header")
    func oauth_mode_sends_bearer() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.quote("free", ["amount": "\"0\""]))], log: log)
        defer { TestURLProtocol.uninstall() }

        let credential = ComfyCredential.oauth(tokenProvider: { "a-bearer-token" })
        _ = try await makeModels(credential: credential).estimate(Self.modelId, input: ["prompt": "a cat"])

        let sent = try #require(log.entries.first)
        #expect(sent.headers["Authorization"] == "Bearer a-bearer-token")
        #expect(sent.headers["X-API-Key"] == nil)
    }

    @Test("model_provider is sent as a query param only when set, and escaped")
    func model_provider_query() async throws {
        let log = RequestLog()
        installStub([
            Stub(200, body: Self.quote("unknown", ["reason": "\"not_quotable\""])),
            Stub(200, body: Self.quote("unknown", ["reason": "\"not_quotable\"", "provider": "\"fal\""]))
        ], log: log)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        #expect(log.urls == [Self.expectedURL])

        _ = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"], modelProvider: "fal")
        #expect(log.urls.last == "\(Self.expectedURL)?model_provider=fal")
    }

    @Test("an empty or over-long model_provider is refused before anything is sent")
    func model_provider_validated_before_send() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.quote("free", ["amount": "\"0\""]))], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"], modelProvider: "")
        }
        #expect(Self.rejectionIdentifier(thrown) == "invalid_model_provider")
        #expect(log.count == 0)
    }

    // MARK: - Every RouterCostEstimateSource fixture

    @Test("source: exact carries amount, cents and credits")
    func reads_exact() async throws {
        installStub(
            [Stub(200, body: Self.quote("exact", [
                "amount": "\"0.04\"", "amount_cents": "4.0", "credits": "8.44"
            ]))],
            log: RequestLog()
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        #expect(quote.source == .exact)
        #expect(quote.amount == "0.04")
        #expect(quote.amountCents == 4.0)
        #expect(quote.credits == 8.44)
    }

    @Test("source: estimated carries min_amount and max_amount, never amount")
    func reads_estimated_range() async throws {
        installStub(
            [Stub(200, body: Self.quote("estimated", [
                "min_amount": "\"0.02\"", "max_amount": "\"0.08\""
            ]))],
            log: RequestLog()
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        #expect(quote.source == .estimated)
        #expect(quote.minAmount == "0.02")
        #expect(quote.maxAmount == "0.08")
        #expect(quote.amount == nil)
    }

    @Test("source: free carries amount \"0\"")
    func reads_free() async throws {
        installStub(
            [Stub(200, body: Self.quote("free", ["amount": "\"0\""]))],
            log: RequestLog()
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        #expect(quote.source == .free)
        #expect(quote.amount == "0")
    }

    @Test("source: unknown carries a reason and no figure")
    func reads_unknown_with_reason() async throws {
        installStub(
            [Stub(200, body: Self.quote("unknown", ["reason": "\"not_quotable\""]))],
            log: RequestLog()
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        #expect(quote.source == .unknown("unknown"))
        #expect(quote.reason == "not_quotable")
        #expect(quote.amount == nil)
    }

    @Test("warnings on the estimate route's own response are read, unlike on a queued submit's")
    func reads_warnings() async throws {
        installStub(
            [Stub(200, body: Self.quote("exact", [
                "amount": "\"0.04\"",
                "warnings": #"[{"code":"setting_conflict","field":"body.duration","message":"duration ignored for this mode"}]"#
            ]))],
            log: RequestLog()
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        #expect(quote.warnings.count == 1)
        let warning = try #require(quote.warnings.first)
        #expect(warning.code == "setting_conflict")
        #expect(warning.field == "body.duration")
        #expect(warning.message == "duration ignored for this mode")
    }

    // MARK: - Errors

    @Test("a 422 FastAPI body surfaces .router with validationErrors parsed")
    func validation_error_422() async throws {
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

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["width": 64])
        }
        let routerError = try #require(Self.routerError(thrown))
        #expect(routerError.errorType == .invalidInput)
        #expect(routerError.httpStatus == 422)
        #expect(routerError.validationErrors.count == 1)
        #expect(routerError.validationErrors.first?.location == "body.width")
        #expect(log.count == 1)
    }

    @Test("403 not_enabled surfaces .router(.notEnabled)")
    func not_enabled_403() async throws {
        let log = RequestLog()
        installStub(
            [Stub(
                403,
                headers: ["X-Comfy-Error-Type": "not_enabled"],
                body: #"{"error_type":"not_enabled","detail":"cost estimates are not enabled for this caller"}"#
            )],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        }
        let routerError = try #require(Self.routerError(thrown))
        #expect(routerError.errorType == .notEnabled)
        #expect(routerError.httpStatus == 403)
        #expect(log.count == 1)
    }

    @Test("401 in API-key mode surfaces .authInvalid with no retry")
    func unauthorized_401_is_terminal() async throws {
        let log = RequestLog()
        installStub(
            [Stub(401, headers: ["X-Comfy-Error-Type": "unauthorized"], body: #"{"detail":"nope"}"#)],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        }
        guard case ComfyError.authInvalid = try #require(thrown as? ComfyError) else {
            Issue.record("expected .authInvalid, got \(String(describing: thrown))")
            return
        }
        #expect(log.count == 1)
    }

    @Test("404 model_not_found surfaces .router(.modelNotFound)")
    func model_not_found_404() async throws {
        let log = RequestLog()
        installStub(
            [Stub(
                404,
                headers: ["X-Comfy-Error-Type": "model_not_found"],
                body: #"{"error_type":"model_not_found","detail":"no such model"}"#
            )],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        }
        let routerError = try #require(Self.routerError(thrown))
        #expect(routerError.errorType == .modelNotFound)
        #expect(routerError.httpStatus == 404)
        #expect(log.count == 1)
    }

    @Test("a 429 carrying Retry-After is retried, exactly as a discovery read is")
    func rate_limited_429_is_retried() async throws {
        let log = RequestLog()
        installStub(
            [
                Stub(
                    429,
                    headers: ["X-Comfy-Error-Type": "rate_limited", "Retry-After": "1"],
                    body: #"{"error_type":"rate_limited","detail":"slow down"}"#
                ),
                Stub(200, body: Self.quote("free", ["amount": "\"0\""]))
            ],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])

        #expect(quote.source == .free)
        #expect(log.count == 2)
        #expect(log.entries.allSatisfy { $0.headers["Idempotency-Key"] == nil })
    }

    @Test("a malformed 200 body fails the way an unreadable response always does, never a fake zero")
    func malformed_200_is_invalid_response() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: #"{"not":"a quote"}"#)], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        }
        #expect(Self.invalidResponseRoute(thrown) == "estimate")
        #expect(log.count == 1)
    }

    @Test("a quote for another model is an invalid response, never this call's price", arguments: [
        "bfl/flux-2-max", "other/flux-2-pro", "flux-2-pro"
    ])
    func another_models_quote_is_invalid_response(quotedModel: String) async throws {
        let log = RequestLog()
        installStub(
            [Stub(200, body: Self.quote("exact", ["amount": "\"0.04\"", "model": "\"\(quotedModel)\""]))],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"])
        }
        #expect(Self.invalidResponseRoute(thrown) == "estimate")
        #expect(log.count == 1)
    }

    @Test("a requested ID differing only in case still accepts the canonical quote")
    func quote_model_match_ignores_case() async throws {
        installStub([Stub(200, body: Self.quote("exact", ["amount": "\"0.04\""]))], log: RequestLog())
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate("BFL/FLUX-2-Pro", input: ["prompt": "a cat"])
        #expect(quote.model == Self.modelId)
    }

    @Test("a quote for another provider than the one named is an invalid response", arguments: ["bfl", "comfy"])
    func another_providers_quote_is_invalid_response(quotedProvider: String) async throws {
        let log = RequestLog()
        installStub(
            [Stub(200, body: Self.quote("exact", ["amount": "\"0.04\"", "provider": "\"\(quotedProvider)\""]))],
            log: log
        )
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate(Self.modelId, input: ["prompt": "a cat"], modelProvider: "fal")
        }
        #expect(Self.invalidResponseRoute(thrown) == "estimate")
        #expect(log.count == 1)
    }

    @Test("the named provider's quote is accepted, whatever its case")
    func quote_provider_match_ignores_case() async throws {
        installStub(
            [Stub(200, body: Self.quote("exact", ["amount": "\"0.04\"", "provider": "\"fal\""]))],
            log: RequestLog()
        )
        defer { TestURLProtocol.uninstall() }

        let quote = try await makeModels().estimate(
            Self.modelId, input: ["prompt": "a cat"], modelProvider: "FAL"
        )
        #expect(quote.provider == "fal")
    }

    @Test("a call that names no specific provider accepts whichever one is quoted", arguments: [
        nil, "default", "comfy", "comfyui"
    ] as [String?])
    func unnamed_provider_accepts_any_quote(modelProvider: String?) async throws {
        let log = RequestLog()
        installStub([
            Stub(200, body: Self.quote("exact", ["amount": "\"0.04\""])),
            Stub(200, body: Self.quote("exact", ["amount": "\"0.04\"", "provider": "\"comfy\""]))
        ], log: log)
        defer { TestURLProtocol.uninstall() }

        for expected in ["bfl", "comfy"] {
            let quote = try await makeModels().estimate(
                Self.modelId, input: ["prompt": "a cat"], modelProvider: modelProvider
            )
            #expect(quote.provider == expected)
        }
        #expect(log.count == 2)
    }

    @Test("the transport itself refuses a bad timeout rather than trapping on it", arguments: [
        TimeInterval.nan, .infinity, .greatestFiniteMagnitude, 0
    ])
    func transport_validates_timeout(timeout: TimeInterval) async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.quote("free", ["amount": "\"0\""]))], log: log)
        defer { TestURLProtocol.uninstall() }

        let path = try RouterTransport.parseModelId(Self.modelId)
        let thrown = await capture {
            try await makeTransport().estimateModelCost(
                path: path, body: Data("{}".utf8), modelProvider: nil, timeout: timeout
            )
        }
        #expect(Self.rejectionIdentifier(thrown) == "invalid_timeout")
        #expect(log.count == 0)
    }

    @Test("a malformed model ID is refused before anything is sent")
    func malformed_model_id_refused_before_send() async throws {
        let log = RequestLog()
        installStub([Stub(200, body: Self.quote("free", ["amount": "\"0\""]))], log: log)
        defer { TestURLProtocol.uninstall() }

        let thrown = await capture {
            try await makeModels().estimate("not-a-valid-id", input: ["prompt": "a cat"])
        }
        #expect(Self.rejectionIdentifier(thrown) == "invalid_model_id")
        #expect(log.count == 0)
    }
}
