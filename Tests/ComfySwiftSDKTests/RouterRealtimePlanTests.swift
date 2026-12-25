//
//  RouterRealtimePlanTests.swift
//  ComfySwiftSDKTests
//
//  Everything before a realtime socket opens: the catalog block, the local refusals, and the
//  upgrade request.
//

import Testing
import Foundation
@testable import ComfySwiftSDK

private let apiKey = "secret-api-key"
private let oauthToken = "secret-oauth-token"
private let idToken = "eyJhbGci.eyJzdWIi.c2ln_-"
private let allAuth = ["x-api-key", "comfy-realtime.v1", "comfy-bearer"]

private func block(_ overrides: [String: Any?] = [:]) -> [String: Any] {
    var fields: [String: Any] = [
        "connect_url": "/v2/realtime/google/google/genie-4",
        "method": "GET",
        "transport": "websocket",
        "wire_format": "json",
        "auth": allAuth,
        "billing_unit": "per_second",
        "max_session_seconds": 120,
    ]
    for (name, value) in overrides { fields[name] = value }
    return fields
}

private func parse(_ realtime: Any) throws -> RouterRealtimeConnection? {
    try RouterRealtimePlan.connection(fromEntry: RouterJSON(any: ["realtime": realtime]))
}

private func connection(_ overrides: [String: Any?] = [:]) throws -> RouterRealtimeConnection {
    try #require(try parse(block(overrides)))
}

private func rejection(_ error: (any Error)?) -> String? {
    guard case .serverRejected(.other(let reason))? = error as? ComfyError else { return nil }
    return reason
}

private func isInvalidResponse(_ error: (any Error)?) -> Bool {
    guard case .unknown(let underlying)? = error as? ComfyError else { return false }
    return (underlying as? RouterInvalidResponseError)?.route == "model"
}

private func offered(_ request: URLRequest) -> String? {
    request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol")
}

@Suite("RouterRealtimePlan — block, refusals and upgrade request")
struct RouterRealtimePlanTests {

    private static let host = URL(string: "https://api.comfy.org")!

    private func plan(
        _ connection: RouterRealtimeConnection,
        _ credential: RouterRealtimePlan.Credential = .apiKey,
        base: URL = host,
        protocols: [String] = []
    ) throws -> URLRequest {
        try RouterRealtimePlan.upgradeRequest(
            baseURL: base, connection: connection, credential: credential, protocols: protocols
        )
    }

    // MARK: - Block

    @Test func block_is_read_in_full() throws {
        #expect(try connection() == RouterRealtimeConnection(
            connectURL: "/v2/realtime/google/google/genie-4",
            method: "GET",
            transport: "websocket",
            wireFormat: "json",
            auth: allAuth,
            billingUnit: "per_second",
            maxSessionSeconds: 120
        ))
    }

    @Test func unrecognised_values_are_kept_verbatim() throws {
        let read = try connection([
            "method": "get", "transport": "Quic", "wire_format": "cbor",
            "auth": ["new-way"], "billing_unit": "per_token",
        ])
        #expect(read.method == "get")
        #expect(read.transport == "Quic")
        #expect(read.wireFormat == "cbor")
        #expect(read.auth == ["new-way"])
        #expect(read.billingUnit == "per_token")
    }

    @Test func absent_or_null_block_reads_as_none() throws {
        #expect(try RouterRealtimePlan.connection(fromEntry: RouterJSON(any: ["id": "a/b"])) == nil)
        #expect(try parse(NSNull()) == nil)
    }

    @Test(arguments: [
        "connect_url", "method", "transport", "wire_format", "auth", "billing_unit", "max_session_seconds",
    ])
    func missing_or_mistyped_field_is_malformed(field: String) {
        for value in [nil, NSNull(), ["x": 1], ""] as [Any?] {
            var fields = block()
            fields[field] = value
            let error = #expect(throws: ComfyError.self) { try parse(fields) }
            #expect(isInvalidResponse(error))
        }
    }

    @Test func other_malformed_shapes() {
        let shapes: [Any] = [
            false, "x", [1],
            block(["auth": ["x-api-key", 1] as [Any]]),
            block(["max_session_seconds": 0]),
            block(["max_session_seconds": 1.5]),
        ]
        for shape in shapes {
            let error = #expect(throws: ComfyError.self) { try parse(shape) }
            #expect(isInvalidResponse(error))
        }
    }

    @Test(arguments: [
        "//evil.test/x", "///evil.test", "https://evil.test/x", "wss://evil.test", "evil.test/x",
        "@evil.test/x", ":443@evil.test/", "/https://evil.test/x", #"/\evil.test"#, #"\\evil.test"#,
        "/..", "/v2/../admin", "/v2/./x", "/v2/%2e%2E/admin", "/v2/%2e/x", "/v2/..%2fadmin", "/v2/%5c..",
        "/v2/x#frag", "/v2/a b", " /v2/x", "/v2/x\n", "/v2/x\r\nX-Evil: 1", "/v2/\u{0}", "/v2/%00",
        "/v2/%252e%252e/admin", "/v2/%252f", "/v2/..;/admin", "/v2/..;a=b/admin", "/v2/%2e%2e%3b/x", "/v2/.;/x",
        "/v2/%", "/v2/%zz", "/v2/x?a=%", "/v2/%ff", "/v2/é", "/v2/x?a#b", "/v2/<x>",
    ])
    func connect_url_attack_shapes(value: String) throws {
        let error = #expect(throws: ComfyError.self) { try parse(block(["connect_url": value])) }
        #expect(isInvalidResponse(error))
        // The value is the server's, so no part of it may reach an error message.
        #expect(!String(describing: error).contains("evil"))

        // The planner re-checks, for a connection that did not come through the reader.
        let unchecked = RouterRealtimeConnection(
            connectURL: value, method: "GET", transport: "websocket", wireFormat: "json",
            auth: allAuth, billingUnit: "per_second", maxSessionSeconds: 1
        )
        #expect(throws: ComfyError.self) { try plan(unchecked) }
    }

    // MARK: - Refusals

    @Test func transports_that_open() throws {
        for transport in ["websocket", "websocket_media_frames"] {
            for format in ["json", "msgpack"] {
                _ = try plan(try connection(["transport": transport, "wire_format": format]))
            }
        }
    }

    @Test func transports_that_do_not() throws {
        for change in [
            ["method": "POST"], ["method": "get"], ["transport": "webrtc"],
            ["transport": "session_post"], ["wire_format": "cbor"],
        ] {
            let read = try connection(change)
            let error = #expect(throws: ComfyError.self) { try plan(read) }
            #expect(rejection(error) == "realtime_unsupported_transport")
        }
    }

    @Test func auth_list_decides_per_credential() throws {
        func reason(_ auth: [String], _ credential: RouterRealtimePlan.Credential) throws -> String? {
            let read = try connection(["auth": auth])
            do {
                _ = try plan(read, credential)
                return nil
            } catch {
                // Anything but a refusal is rethrown, so it cannot read as a plan that succeeded.
                guard let reason = rejection(error) else { throw error }
                return reason
            }
        }
        let refused = "realtime_unsupported_auth"
        #expect(try reason(["x-api-key"], .apiKey) == nil)
        #expect(try reason(["comfy-realtime.v1", "comfy-bearer"], .apiKey) == refused)
        #expect(try reason([], .oauth) == nil)
        #expect(try reason(["comfy-realtime.v1", "comfy-bearer"], .idToken(idToken)) == nil)
        #expect(try reason(["x-api-key", "comfy-bearer"], .idToken(idToken)) == refused)
        #expect(try reason(["x-api-key", "comfy-realtime.v1"], .idToken(idToken)) == refused)
    }

    // MARK: - URL

    @Test(arguments: [
        ("https://api.comfy.org", "wss://api.comfy.org/v2/rt"),
        ("https://api.comfy.org/", "wss://api.comfy.org/v2/rt"),
        ("https://localhost:8080", "wss://localhost:8080/v2/rt"),
        ("HTTPS://api.comfy.org/a%20b/c//", "wss://api.comfy.org/a%20b/c/v2/rt"),
        ("https://[::1]:9/", "wss://[::1]:9/v2/rt"),
    ])
    func url_composition(base: String, expected: String) throws {
        let request = try plan(
            try connection(["connect_url": "/v2/rt"]), base: try #require(URL(string: base))
        )
        #expect(request.url?.absoluteString == expected)
        #expect(request.httpMethod == "GET")
    }

    @Test func connect_url_is_used_as_given() throws {
        let path = "/v2/a%20b/c:d/..e/f;v=1/x?y=%2F..&z=1"
        #expect(try plan(try connection(["connect_url": path])).url?.absoluteString
            == "wss://api.comfy.org" + path)
    }

    @Test(arguments: [
        "ftp://api.comfy.org", "http://localhost:8080", "https://api.comfy.org?x=1", "https://api.comfy.org#x",
        "/relative", "https://user:pass@api.comfy.org/p", "https://api.comfy.org@evil.test",
    ])
    func unusable_base(base: String) throws {
        let url = try #require(URL(string: base))
        let read = try connection()
        let error = #expect(throws: ComfyError.self) { try plan(read, base: url) }
        #expect(rejection(error) == "invalid_router_base_url")
    }

    // MARK: - Subprotocols

    @Test func subprotocols_offered() throws {
        let listed = try connection()
        #expect(offered(try plan(listed)) == "comfy-realtime.v1")
        #expect(offered(try plan(listed, .oauth, protocols: ["b", "a"])) == "comfy-realtime.v1, b, a")
        #expect(offered(try plan(listed, .idToken(idToken), protocols: ["a"]))
            == "comfy-realtime.v1, comfy-bearer.\(idToken), a")

        let unlisted = try connection(["auth": ["x-api-key"]])
        #expect(offered(try plan(unlisted)) == nil)
        #expect(offered(try plan(unlisted, protocols: ["a"])) == "a")
    }

    @Test(arguments: ["", " ", "a b", "a,b", "a\r\nX: 1", "a\"", "a/b", "a=", "é", "a\t"])
    func non_tokens_are_refused(value: String) throws {
        let read = try connection()
        let tokenError = #expect(throws: ComfyError.self) { try plan(read, .idToken(value)) }
        #expect(rejection(tokenError) == "invalid_id_token")
        let protocolError = #expect(throws: ComfyError.self) { try plan(read, protocols: [value]) }
        #expect(rejection(protocolError) == "invalid_realtime_protocols")
    }

    @Test(arguments: [["a", "a"], ["comfy-realtime.v1"], ["comfy-bearer."], ["ok", "comfy-bearer.x"]])
    func reserved_or_repeated_protocols_are_refused(protocols: [String]) throws {
        let read = try connection()
        let error = #expect(throws: ComfyError.self) { try plan(read, protocols: protocols) }
        #expect(rejection(error) == "invalid_realtime_protocols")
    }
}

@Suite("RouterTransport.realtimeUpgrade — catalog read to upgrade request", .serialized)
struct RouterRealtimeUpgradeTests {

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []
        func add(_ request: URLRequest) { lock.lock(); stored.append(request); lock.unlock() }
        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private func install(status: Int = 200, headers: [String: String] = [:], entry: Any) throws -> Log {
        try install(status: status, headers: headers, body: JSONSerialization.data(withJSONObject: entry))
    }

    private func install(status: Int, headers: [String: String], body: Data) -> Log {
        let log = Log()
        TestURLProtocol.install { request in
            log.add(request)
            return (HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
            )!, body)
        }
        return log
    }

    private func upgrade(
        _ credential: ComfyCredential = .apiKey(apiKey),
        idToken: String? = nil,
        protocols: [String] = []
    ) async throws -> (connection: RouterRealtimeConnection, request: URLRequest) {
        let session = TestURLProtocol.makeStubSession()
        let router = RouterTransport(
            session: session,
            baseURL: RouterModels.defaultBaseURL,
            transport: Transport(
                session: session, baseURL: URL(string: "https://cloud.comfy.org")!, credential: credential
            )
        )
        return try await router.realtimeUpgrade(
            path: try RouterTransport.parseModelId("google/genie-4"), idToken: idToken, protocols: protocols
        )
    }

    private func expectNoSecrets(in url: URL?) {
        let text = url?.absoluteString ?? ""
        for secret in [apiKey, oauthToken, idToken] { #expect(!text.contains(secret)) }
    }

    @Test func api_key_mode() async throws {
        let log = try install(entry: ["realtime": block()])
        defer { TestURLProtocol.uninstall() }

        let result = try await upgrade()

        #expect(log.requests.map { $0.url?.absoluteString } == ["https://api.comfy.org/v2/models/google/genie-4"])
        #expect(log.requests.first?.httpMethod == "GET")
        #expect(log.requests.first?.value(forHTTPHeaderField: "X-API-Key") == apiKey)
        #expect(result.connection.maxSessionSeconds == 120)
        #expect(result.request.url?.absoluteString == "wss://api.comfy.org/v2/realtime/google/google/genie-4")
        #expect(result.request.allHTTPHeaderFields == [
            "X-API-Key": apiKey, "Sec-WebSocket-Protocol": "comfy-realtime.v1",
        ])
        expectNoSecrets(in: result.request.url)
    }

    @Test func oauth_mode_ignores_the_auth_list() async throws {
        _ = try install(entry: ["realtime": block(["auth": ["comfy-realtime.v1"]])])
        defer { TestURLProtocol.uninstall() }

        let request = try await upgrade(.oauth(tokenProvider: { oauthToken })).request

        #expect(request.allHTTPHeaderFields == [
            "Authorization": "Bearer \(oauthToken)", "Sec-WebSocket-Protocol": "comfy-realtime.v1",
        ])
        expectNoSecrets(in: request.url)
    }

    @Test func cancellation_while_applying_the_credential_is_not_a_plan() async throws {
        let log = try install(entry: ["realtime": block()])
        defer { TestURLProtocol.uninstall() }

        // Cancels the calling task, then still returns a token.
        let credential = ComfyCredential.oauth(tokenProvider: {
            withUnsafeCurrentTask { $0?.cancel() }
            return oauthToken
        })
        let error = await Task {
            await #expect(throws: ComfyError.self) { _ = try await upgrade(credential) }
        }.value

        guard case .cancelled? = error else {
            Issue.record("expected .cancelled")
            return
        }
        #expect(log.requests.isEmpty)
    }

    /// Otherwise the session would open, and be billed, under the account signed in meanwhile.
    @Test func a_sign_in_during_the_read_does_not_change_the_upgrades_account() async throws {
        let log = try install(entry: ["realtime": block()])
        defer { TestURLProtocol.uninstall() }

        let credential = ComfyCredential.oauth(tokenProvider: {
            log.requests.isEmpty ? oauthToken : "other-account"
        })
        let request = try await upgrade(credential).request

        #expect(log.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer \(oauthToken)"])
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(oauthToken)")
    }

    @Test func id_token_mode_sends_no_credential_header() async throws {
        let log = try install(entry: ["realtime": block()])
        defer { TestURLProtocol.uninstall() }

        let request = try await upgrade(idToken: idToken, protocols: ["extra"]).request

        #expect(request.allHTTPHeaderFields == [
            "Sec-WebSocket-Protocol": "comfy-realtime.v1, comfy-bearer.\(idToken), extra",
        ])
        expectNoSecrets(in: request.url)
        // The catalog read is still the client's own, and never sees the ID token.
        let read = try #require(log.requests.first)
        #expect(read.value(forHTTPHeaderField: "X-API-Key") == apiKey)
        #expect(read.allHTTPHeaderFields?.values.contains { $0.contains(idToken) } == false)
    }

    @Test func model_without_a_block_is_refused() async throws {
        let log = try install(entry: ["id": "google/genie-4"])
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) { _ = try await upgrade() }
        #expect(rejection(error) == "realtime_unsupported_model")
        #expect(log.requests.count == 1)
    }

    @Test func unknown_model_is_the_servers_own_error() async throws {
        _ = try install(
            status: 404,
            headers: ["X-Comfy-Error-Type": "model_not_found", "X-Comfy-Request-Id": "rid-9"],
            entry: ["error_type": "model_not_found", "detail": "no such model"]
        )
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) { _ = try await upgrade() }
        guard case .router(let routerError)? = error else {
            Issue.record("expected a RouterError")
            return
        }
        #expect(routerError.errorType == .modelNotFound)
        #expect(routerError.requestId == "rid-9")
    }

    @Test(arguments: ["", "[]", "null", "<html>"])
    func unreadable_entry_is_an_invalid_response(body: String) async {
        _ = install(status: 200, headers: [:], body: Data(body.utf8))
        defer { TestURLProtocol.uninstall() }

        let error = await #expect(throws: ComfyError.self) { _ = try await upgrade() }
        #expect(isInvalidResponse(error))
    }

    @Test func bad_caller_input_is_refused_before_the_read() async throws {
        let log = try install(entry: ["realtime": block()])
        defer { TestURLProtocol.uninstall() }

        let secret = "secret id,token"
        let tokenError = await #expect(throws: ComfyError.self) { _ = try await upgrade(idToken: secret) }
        #expect(rejection(tokenError) == "invalid_id_token")
        let protocolError = await #expect(throws: ComfyError.self) { _ = try await upgrade(protocols: ["a b"]) }
        #expect(rejection(protocolError) == "invalid_realtime_protocols")
        #expect(log.requests.isEmpty)
        #expect(!String(describing: tokenError).contains(secret))
    }

    @Test func refusals_never_describe_a_credential() async throws {
        _ = try install(entry: ["realtime": block(["auth": [String]()])])
        defer { TestURLProtocol.uninstall() }

        for token in [nil, idToken] {
            let error = await #expect(throws: ComfyError.self) { _ = try await upgrade(idToken: token) }
            #expect(rejection(error) == "realtime_unsupported_auth")
            let text = String(describing: error) + String(reflecting: error) + (error?.localizedDescription ?? "")
            #expect(!text.contains(apiKey))
            #expect(!text.contains(idToken))
        }
    }
}
