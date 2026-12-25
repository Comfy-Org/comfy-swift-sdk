//
//  RouterCatalogTests.swift
//  ComfySwiftSDKTests
//
//  `client.models.list` / `schema` — Comfy Router's discovery reads — against the
//  `TestURLProtocol` stub.
//

import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("RouterCatalog — list / schema over the Comfy Router discovery routes", .serialized)
struct RouterCatalogTests {

    // MARK: - Stub

    private struct Stub {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
    }

    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []

        /// Records `request` and returns its position.
        func record(_ request: URLRequest) -> Int {
            lock.lock(); defer { lock.unlock() }
            _requests.append(request)
            return _requests.count - 1
        }

        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
        var urls: [String] { requests.compactMap { $0.url?.absoluteString } }
    }

    /// Answers the nth request with the nth stub, repeating the last so an over-sending test
    /// fails on its request count.
    private func install(_ stubs: Stub...) -> RequestLog { install(stubs) }

    private func install(_ stubs: [Stub]) -> RequestLog {
        let log = RequestLog()
        TestURLProtocol.install { request in
            let stub = stubs[min(log.record(request), stubs.count - 1)]
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            return (response, Data(stub.body.utf8))
        }
        return log
    }

    // MARK: - Fixtures

    private static let catalogURL = "https://api.comfy.org/v2/models"
    private static let schemaURL = "https://api.comfy.org/v2/models/bfl/flux-2-pro/openapi.json"

    private func makeModels() -> RouterModels {
        RouterModels(baseURL: RouterModels.defaultBaseURL, transport: makeTransport())
    }

    private func makeTransport() -> RouterTransport {
        let session = TestURLProtocol.makeStubSession()
        let transport = Transport(
            session: session,
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .apiKey("catalog-key")
        )
        return RouterTransport(
            session: session, baseURL: RouterModels.defaultBaseURL, transport: transport
        )
    }

    private static func entry(_ id: String, extra: String = "") -> String {
        let parts = id.split(separator: "/")
        return #"{"id":"\#(id)","provider":"\#(parts[0])","model":"\#(parts[1])","#
            + #""billing":{"charges_on_policy_rejection":"unknown"}\#(extra)}"#
    }

    private static func page(_ entries: [String], next: String? = nil, limit: Int = 20) -> String {
        let cursor = next.map { #","next_cursor":"\#($0)""# } ?? ""
        return #"{"data":[\#(entries.joined(separator: ","))],"has_more":\#(next != nil),"#
            + #""limit":\#(limit)\#(cursor)}"#
    }

    private static func collect(_ list: RouterModelList) async throws -> [String] {
        var ids: [String] = []
        for try await model in list { ids.append(model.id) }
        return ids
    }

    private static func rejection(_ error: (any Error)?) -> String? {
        guard case .serverRejected(.other(let identifier))? = error as? ComfyError else { return nil }
        return identifier
    }

    private static func invalidRoute(_ error: (any Error)?) -> String? {
        guard case .unknown(let underlying)? = error as? ComfyError else { return nil }
        return (underlying as? RouterInvalidResponseError)?.route
    }

    private static func routerError(_ error: (any Error)?) -> RouterError? {
        guard case .router(let routerError)? = error as? ComfyError else { return nil }
        return routerError
    }

    // MARK: - list

    @Test("a bare page read sends no query, no key and no body, and bypasses the URL cache")
    func page_sends_the_bare_route() async throws {
        let log = install(Stub(
            headers: ["X-Comfy-Request-Id": "rid-1"],
            body: Self.page([Self.entry("bfl/flux-2-pro")], next: "c2", limit: 20)
        ))
        defer { TestURLProtocol.uninstall() }

        let page = try await makeModels().list().page()

        #expect(page.data.map(\.id) == ["bfl/flux-2-pro"])
        #expect(page.hasMore)
        #expect(page.nextCursor == "c2")
        #expect(page.limit == 20)
        #expect(page.requestId == "rid-1")

        #expect(log.urls == [Self.catalogURL])
        let sent = try #require(log.requests.first)
        #expect(sent.httpMethod == "GET")
        #expect(sent.value(forHTTPHeaderField: "X-API-Key") == "catalog-key")
        #expect(sent.value(forHTTPHeaderField: "Idempotency-Key") == nil)
        #expect(sent.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(sent.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("cursor and limit are sent when set, the cursor escaped, and the served limit reported")
    func page_sends_cursor_and_limit() async throws {
        let log = install(Stub(body: Self.page([], limit: 100)))
        defer { TestURLProtocol.uninstall() }

        let page = try await makeModels().list(cursor: "a+b/c=", limit: 500).page()

        #expect(log.urls == ["\(Self.catalogURL)?cursor=a%2Bb/c%3D&limit=500"])
        #expect(page.limit == 100)
        #expect(!page.hasMore)
        #expect(page.nextCursor == nil)
    }

    @Test("iterating follows next_cursor through an empty page and stops on has_more, not a short page")
    func iteration_walks_every_page() async throws {
        let log = install(
            Stub(body: Self.page([Self.entry("a/one")], next: "c2")),
            Stub(body: Self.page([], next: "c3")),
            Stub(body: Self.page([Self.entry("b/two"), Self.entry("c/three")]))
        )
        defer { TestURLProtocol.uninstall() }

        let ids = try await Self.collect(makeModels().list(limit: 2))

        #expect(ids == ["a/one", "b/two", "c/three"])
        #expect(log.urls == [
            "\(Self.catalogURL)?limit=2",
            "\(Self.catalogURL)?cursor=c2&limit=2",
            "\(Self.catalogURL)?cursor=c3&limit=2",
        ])
    }

    @Test("pages are fetched only as they are consumed, and each loop starts over")
    func iteration_is_lazy_and_restartable() async throws {
        let log = install(Stub(body: Self.page([Self.entry("a/one")], next: "c2")))
        defer { TestURLProtocol.uninstall() }

        let list = makeModels().list()
        #expect(log.urls.isEmpty)
        for try await _ in list { break }
        for try await _ in list { break }
        #expect(log.urls == [Self.catalogURL, Self.catalogURL])
    }

    @Test("a repeated cursor fails the walk instead of looping, and the iterator stays ended")
    func repeated_cursor_throws() async throws {
        let log = install(Stub(body: Self.page([], next: "c2")))
        defer { TestURLProtocol.uninstall() }

        var iterator = makeModels().list().makeAsyncIterator()
        do {
            _ = try await iterator.next()
            Issue.record("expected the repeated cursor to throw")
        } catch {
            #expect(Self.invalidRoute(error) == "catalog")
        }
        #expect(try await iterator.next() == nil)
        #expect(log.requests.count == 2)
    }

    @Test("a run of empty pages with ever-new cursors ends the walk, which could not `break` itself")
    func endless_empty_pages_throw() async throws {
        // The served `limit` of 1 must not stretch the run: only the size asked for counts.
        let stubs = (1...40).map { Stub(body: Self.page([], next: "c\($0)", limit: 1)) }
        let log = install(stubs)
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await Self.collect(makeModels().list(limit: 100))
        }
        #expect(Self.invalidRoute(error) == "catalog")
        #expect(log.requests.count == 32)
    }

    @Test("a walk with no limit, or one below 1, counts empty pages at the server's default of 20", arguments: [
        nil, 0, -5,
    ] as [Int?])
    func endless_empty_pages_throw_at_the_default_limit(limit: Int?) async throws {
        let log = install((1...170).map { Stub(body: Self.page([], next: "c\($0)")) })
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await Self.collect(makeModels().list(limit: limit))
        }
        #expect(Self.invalidRoute(error) == "catalog")
        #expect(log.requests.count == 160)
    }

    @Test("a small page size does not end a walk that crosses many empty pages", arguments: [
        #""limit":1,"#, "",
    ])
    func small_empty_pages_are_followed(servedLimit: String) async throws {
        let empty = (1...40).map {
            Stub(body: #"{"data":[],"has_more":true,\#(servedLimit)"next_cursor":"c\#($0)"}"#)
        }
        let log = install(empty + [Stub(body: Self.page([Self.entry("a/one")], limit: 1))])
        defer { TestURLProtocol.uninstall() }

        #expect(try await Self.collect(makeModels().list(limit: 1)) == ["a/one"])
        #expect(log.requests.count == 41)
    }

    @Test("a catalog that never ends throws at the page cap, after yielding every page it read")
    func endless_catalog_throws() async throws {
        let log = install((1...5).map { Stub(body: Self.page([Self.entry("a/m\($0)")], next: "c\($0)")) })
        defer { TestURLProtocol.uninstall() }

        let list = RouterModelList(
            transport: makeTransport(), cursor: nil, limit: nil, timeout: 30, maximumPages: 3
        )
        var ids: [String] = []
        let error = await #expect(throws: ComfyError.self) {
            for try await model in list { ids.append(model.id) }
        }
        #expect(Self.invalidRoute(error) == "catalog")
        #expect(ids == ["a/m1", "a/m2", "a/m3"])
        #expect(log.requests.count == 3)
    }

    @Test("an empty or over-long cursor is refused before sending, not read as the first page")
    func unusable_cursor_is_refused() async {
        let log = install(Stub(body: Self.page([])))
        defer { TestURLProtocol.uninstall() }

        for cursor in ["", String(repeating: "c", count: 513)] {
            let list = makeModels().list(cursor: cursor)
            let paged = await #expect(throws: ComfyError.self) { _ = try await list.page() }
            #expect(Self.rejection(paged) == "invalid_cursor")
            let walked = await #expect(throws: ComfyError.self) { _ = try await Self.collect(list) }
            #expect(Self.rejection(walked) == "invalid_cursor")
        }
        #expect(log.requests.isEmpty)
    }

    @Test("an unreported page size is nil, never the entry count", arguments: [
        #"{"data":[],"has_more":false}"#,
        #"{"data":[],"has_more":false,"limit":"20"}"#,
        #"{"data":[],"has_more":false,"limit":0}"#,
    ])
    func missing_limit_is_nil(body: String) async throws {
        _ = install(Stub(body: body))
        defer { TestURLProtocol.uninstall() }

        #expect(try await makeModels().list().page().limit == nil)
    }

    @Test("only a realtime object marks a model realtime, and an unusable schema_etag reads as nil")
    func entry_with_off_contract_fields() async throws {
        _ = install(Stub(body: Self.page([
            Self.entry("a/one", extra: #","realtime":false,"schema_etag":"""#),
            Self.entry("a/two", extra: #","realtime":null,"schema_etag":"unquoted""#),
        ])))
        defer { TestURLProtocol.uninstall() }

        let models = try await makeModels().list().page().data

        #expect(models.map(\.isRealtime) == [false, false])
        #expect(models.map(\.schemaEtag) == [nil, nil])
    }

    @Test("discovery reads use a session with no URL cache and the client's other settings")
    func discovery_session_has_no_cache() async {
        let session = URLSession(configuration: ComfySDKInfo.sessionConfiguration())
        let baseURL = RouterModels.defaultBaseURL
        let router = RouterTransport(
            session: session,
            baseURL: baseURL,
            transport: Transport(session: session, baseURL: baseURL, credential: .apiKey("k"))
        )

        let uncached = await router.uncachedSession.configuration
        #expect(uncached.urlCache == nil)
        #expect(uncached.httpAdditionalHeaders?["X-Comfy-Client"] as? String == ComfySDKInfo.sdkToken)
        #expect(session.configuration.urlCache != nil)
    }

    @Test("an entry exposes billing, schema_etag and realtime, and keeps fields it does not name")
    func entry_fields() async throws {
        let extra = #","schema_etag":"\"abc\"","realtime":{"connect_url":"/v2/realtime/x"},"added_later":7"#
        _ = install(Stub(body: Self.page([
            Self.entry("google/genie-4", extra: extra),
            Self.entry("bfl/flux-2-pro"),
        ])))
        defer { TestURLProtocol.uninstall() }

        let models = try await makeModels().list().page().data

        let realtime = try #require(models.first)
        #expect(realtime.provider == "google")
        #expect(realtime.model == "genie-4")
        #expect(realtime.billing["charges_on_policy_rejection"].stringValue == "unknown")
        #expect(realtime.schemaEtag == #""abc""#)
        #expect(realtime.isRealtime)
        #expect(realtime.fields["realtime"]["connect_url"].stringValue == "/v2/realtime/x")
        #expect(realtime.fields["added_later"].intValue == 7)

        let plain = try #require(models.last)
        #expect(plain.schemaEtag == nil)
        #expect(!plain.isRealtime)
    }

    @Test("a page the contract does not allow is refused rather than read as a short catalog", arguments: [
        "[]",
        "not json",
        #"{"has_more":false,"limit":20}"#,
        #"{"data":[],"limit":20}"#,
        #"{"data":[],"has_more":true,"limit":20}"#,
        #"{"data":[],"has_more":true,"limit":20,"next_cursor":""}"#,
        #"{"data":[{"id":"a/b/c","provider":"a","model":"b/c"}],"has_more":false,"limit":20}"#,
        #"{"data":[null],"has_more":false,"limit":20}"#,
        #"{"data":[{"id":"a/b","provider":"x","model":"b"}],"has_more":false,"limit":20}"#,
    ])
    func malformed_page_throws(body: String) async {
        _ = install(Stub(body: body))
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await makeModels().list().page()
        }
        #expect(Self.invalidRoute(error) == "catalog")
    }

    @Test("a refused page surfaces as the typed Router error, and a bad timeout sends nothing")
    func list_failures() async {
        let log = install(Stub(status: 403, headers: ["X-Comfy-Error-Type": "not_enabled"], body: "{}"))
        defer { TestURLProtocol.uninstall() }

        let refused = await #expect(throws: ComfyError.self) {
            _ = try await Self.collect(makeModels().list())
        }
        #expect(Self.routerError(refused)?.errorType == .notEnabled)
        #expect(log.requests.count == 1)

        let rejected = await #expect(throws: ComfyError.self) {
            _ = try await makeModels().list(timeout: 0).page()
        }
        #expect(Self.rejection(rejected) == "invalid_timeout")
        #expect(log.requests.count == 1)
    }

    @Test("a 503 that names a Retry-After is read again")
    func busy_catalog_is_retried() async throws {
        let log = install(
            Stub(
                status: 503,
                headers: ["X-Comfy-Error-Type": "service_unavailable", "Retry-After": "1"],
                body: "{}"
            ),
            Stub(body: Self.page([Self.entry("a/one")]))
        )
        defer { TestURLProtocol.uninstall() }

        #expect(try await Self.collect(makeModels().list()) == ["a/one"])
        #expect(log.requests.count == 2)
    }

    // MARK: - schema

    @Test("schema returns the document, its exact bytes, its ETag and the request id")
    func schema_success() async throws {
        let body = #"{"openapi":"3.0.2","paths":{"/x":{"post":{}}}}"#
        let log = install(Stub(headers: ["Etag": #""v1""#, "X-Comfy-Request-Id": "rid-2"], body: body))
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().schema("bfl/flux-2-pro")

        #expect(!result.isUnchanged)
        #expect(result.document?["openapi"].stringValue == "3.0.2")
        #expect(result.data == Data(body.utf8))
        #expect(result.etag == #""v1""#)
        #expect(result.requestId == "rid-2")

        #expect(log.urls == [Self.schemaURL])
        let sent = try #require(log.requests.first)
        #expect(sent.httpMethod == "GET")
        #expect(sent.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(sent.value(forHTTPHeaderField: "Idempotency-Key") == nil)
        #expect(sent.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("a 304 to a conditional read is `unchanged`, keeping the sent tag when none is echoed")
    func schema_unchanged() async throws {
        let log = install(Stub(status: 304, headers: ["X-Comfy-Request-Id": "rid-3"]))
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().schema("bfl/flux-2-pro", etag: #""v1""#)

        #expect(result.isUnchanged)
        #expect(result.document == nil)
        #expect(result.data == nil)
        #expect(result.etag == #""v1""#)
        #expect(result.requestId == "rid-3")
        #expect(log.requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [#""v1""#])
    }

    @Test("a conditional read whose tag is stale returns the new document and tag")
    func schema_changed() async throws {
        _ = install(Stub(headers: ["ETag": #""v2""#], body: #"{"openapi":"3.0.2"}"#))
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().schema("bfl/flux-2-pro", etag: #""v1""#)

        #expect(!result.isUnchanged)
        #expect(result.etag == #""v2""#)
    }

    @Test("a 304 to a read that sent no tag is an error, not `unchanged`")
    func unconditional_304_throws() async {
        _ = install(Stub(status: 304))
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await makeModels().schema("bfl/flux-2-pro")
        }
        #expect(Self.routerError(error)?.httpStatus == 304)
    }

    @Test("an unknown model is `modelNotFound`")
    func schema_unknown_model() async {
        let log = install(Stub(
            status: 404,
            headers: ["X-Comfy-Error-Type": "model_not_found", "X-Comfy-Request-Id": "rid-4"],
            body: #"{"error_type":"model_not_found","detail":"no such model"}"#
        ))
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await makeModels().schema("bfl/nope")
        }
        #expect(Self.routerError(error)?.errorType == .modelNotFound)
        #expect(Self.routerError(error)?.requestId == "rid-4")
        #expect(log.requests.count == 1)
    }

    @Test("a schema body that is not a JSON object is refused", arguments: ["null", "[]", "", "<html>"])
    func schema_non_object(body: String) async {
        _ = install(Stub(body: body))
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await makeModels().schema("bfl/flux-2-pro")
        }
        #expect(Self.invalidRoute(error) == "schema")
    }

    @Test("a document nested past the parsed view's limit still returns its bytes")
    func schema_deeply_nested() async throws {
        let body = String(repeating: #"{"a":"#, count: 80) + "1" + String(repeating: "}", count: 80)
        _ = install(Stub(headers: ["ETag": #""v1""#], body: body))
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().schema("bfl/flux-2-pro")

        #expect(result.data == Data(body.utf8))
        #expect(result.document == .null)
        #expect(!result.isUnchanged)
        #expect(result.etag == #""v1""#)
    }

    @Test("a weak tag is sent as given, and a served tag that could not be sent back is nil")
    func schema_etag_forms() async throws {
        let log = install(Stub(headers: ["ETag": "unquoted"], body: "{}"))
        defer { TestURLProtocol.uninstall() }

        let result = try await makeModels().schema("bfl/flux-2-pro", etag: #"W/"v1""#)

        #expect(result.etag == nil)
        #expect(log.requests.first?.value(forHTTPHeaderField: "If-None-Match") == #"W/"v1""#)
    }

    @Test("a bad model id, etag or timeout is refused before anything is sent")
    func schema_preflight() async {
        let log = install(Stub(body: "{}"))
        defer { TestURLProtocol.uninstall() }
        let models = makeModels()

        for (model, etag, timeout, expected) in [
            ("flux", nil, 30, "invalid_model_id"),
            ("bfl/..", nil, 30, "invalid_model_id"),
            ("a/b/c", nil, 30, "invalid_model_id_variant_unsupported"),
            ("a/b", "", 30, "invalid_etag"),
            ("a/b", "  ", 30, "invalid_etag"),
            ("a/b", "*", 30, "invalid_etag"),
            ("a/b", "v1", 30, "invalid_etag"),
            ("a/b", "\"", 30, "invalid_etag"),
            ("a/b", "\"v1\", \"v2\"", 30, "invalid_etag"),
            ("a/b", "\"\(String(repeating: "v", count: 511))\"", 30, "invalid_etag"),
            ("a/b", "\"x\"\r\nX-Evil: 1", 30, "invalid_etag"),
            ("a/b", nil, 0, "invalid_timeout"),
        ] as [(String, String?, TimeInterval, String)] {
            let error = await #expect(throws: ComfyError.self) {
                _ = try await models.schema(model, etag: etag, timeout: timeout)
            }
            #expect(Self.rejection(error) == expected)
        }
        #expect(log.requests.isEmpty)
    }

    @Test("a refused credential is `authInvalid`, as on every other Router route")
    func schema_unauthorized() async {
        _ = install(Stub(status: 401, headers: ["X-Comfy-Error-Type": "unauthorized"], body: "{}"))
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) {
            _ = try await makeModels().schema("bfl/flux-2-pro")
        }
        guard case .authInvalid? = error else {
            Issue.record("expected authInvalid, got \(String(describing: error))")
            return
        }
    }
}
