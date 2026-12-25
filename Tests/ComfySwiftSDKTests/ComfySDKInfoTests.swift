import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("ComfySDKInfo — client traceability header", .serialized)
struct ComfySDKInfoTests {

    private static let identity = ComfyClientIdentity(product: "comfy-ios", version: "1.4.0")
    private static let sdkOnly = "comfyswiftsdk/\(ComfySDKInfo.version)"
    private static let composed = "comfy-ios/1.4.0 \(sdkOnly)"

    private static func header(_ configuration: URLSessionConfiguration) -> String? {
        configuration.httpAdditionalHeaders?["X-Comfy-Client"] as? String
    }

    /// The SDK's real configuration, routed to the stub protocol.
    private static func stubbedSession(_ identity: ComfyClientIdentity?) -> URLSession {
        let configuration = ComfySDKInfo.sessionConfiguration(identity: identity)
        configuration.protocolClasses = [TestURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private final class HeaderBox: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ request: URLRequest) {
            let value = request.value(forHTTPHeaderField: "X-Comfy-Client") ?? "<none>"
            lock.lock(); entries.append("\(request.url?.path ?? "") \(value)"); lock.unlock()
        }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    @Test("without an identity the header is the SDK token alone")
    func sdkTokenOnly() {
        #expect(Self.header(ComfySDKInfo.sessionConfiguration()) == Self.sdkOnly)
    }

    @Test("with an identity the app token precedes the SDK token")
    func composedValue() {
        #expect(Self.header(ComfySDKInfo.sessionConfiguration(identity: Self.identity)) == Self.composed)
    }

    @Test("hostile identities cannot split the header or forge a token", arguments: [
        ("comfy-ios\r\nX-Evil: 1", "1.4.0", "comfy-ios-X-Evil-1/1.4.0 "),
        ("evil/9 comfyswiftsdk/9", "1.0", "evil-9-comfyswiftsdk-9/1.0 "),
        (" my\tapp\u{0}\u{7F} ", " 1.4.0 (77)\n", "my-app/1.4.0-77 "),
        ("comfy-ios", "1.4.0/77", "comfy-ios/1.4.0-77 "),
        ("caf\u{E9}-e\u{301}\u{1F600}\u{A0}\u{2028}app", "1.0", "caf--e-app/1.0 "),
        ("\r\n \t", "1.4.0", ""),
        ("\u{30A2}\u{30D7}\u{30EA}", "1.4.0", ""),
        ("comfy-ios", "", ""),
        ("", "", ""),
    ])
    func sanitization(product: String, version: String, expectedPrefix: String) {
        let identity = ComfyClientIdentity(product: product, version: version)
        #expect(ComfySDKInfo.clientHeaderValue(identity: identity) == expectedPrefix + Self.sdkOnly)
    }

    @Test("each identity component is capped, up to and including the limit")
    func lengthCap() {
        let limit = ComfySDKInfo.maxTokenLength
        let atLimit = String(repeating: "a", count: limit)
        for length in [limit, limit + 1, 100_000] {
            let long = String(repeating: "a", count: length)
            let identity = ComfyClientIdentity(product: long, version: long)
            #expect(ComfySDKInfo.clientHeaderValue(identity: identity) == "\(atLimit)/\(atLimit) \(Self.sdkOnly)")
        }
    }

    @Test("both public initializers configure the client's session")
    func publicInitializers() {
        let byCredential = ComfyCloudClient(credential: .apiKey("k"), clientIdentity: Self.identity)
        let byKey = ComfyCloudClient(apiKey: "k", clientIdentity: Self.identity)
        #expect(Self.header(byCredential.session.configuration) == Self.composed)
        #expect(Self.header(byKey.session.configuration) == Self.composed)
        #expect(Self.header(ComfyCloudClient(apiKey: "k").session.configuration) == Self.sdkOnly)
    }

    @Test("the authorization-code exchange configures its own session")
    func exchangeSession() {
        let identified = ComfyCloudClient.makeExchanger(clientIdentity: Self.identity)
        let anonymous = ComfyCloudClient.makeExchanger(clientIdentity: nil)
        #expect(Self.header(identified.session.configuration) == Self.composed)
        #expect(Self.header(anonymous.session.configuration) == Self.sdkOnly)
    }

    @Test("submit and image upload requests carry the composed header")
    func apiAndUploadRequests() async throws {
        let box = HeaderBox()
        TestURLProtocol.install { request in
            box.record(request)
            let isUpload = request.url?.path == "/api/upload/image"
            let body = isUpload ? #"{"name": "uploaded.png"}"# : #"{"prompt_id": "job-1"}"#
            return (Self.ok(request), Data(body.utf8))
        }
        defer { TestURLProtocol.uninstall() }

        let client = ComfyCloudClient(
            credential: .apiKey("k"),
            projectId: nil,
            session: Self.stubbedSession(Self.identity)
        )
        _ = try await client.submit(WorkflowRequest(
            workflowJSON: ["1": ["class_type": "LoadImage", "inputs": ["image": ""]]],
            inputs: [.image(Data([0x01]), mimeType: "image/png")]
        ))

        #expect(box.all == ["/api/upload/image \(Self.composed)", "/api/prompt \(Self.composed)"])
    }

    @Test("the OAuth token request carries the composed header")
    func oauthRequest() async throws {
        let box = HeaderBox()
        TestURLProtocol.install { request in
            box.record(request)
            let body = #"{"access_token":"a","refresh_token":"r","token_type":"Bearer","expires_in":3600}"#
            return (Self.ok(request), Data(body.utf8))
        }
        defer { TestURLProtocol.uninstall() }

        _ = try await OAuthExchanger(session: Self.stubbedSession(Self.identity))
            .exchange(code: "c", codeVerifier: "v", config: .comfyIOS)

        #expect(box.all.count == 1)
        #expect(box.all.allSatisfy { $0.hasSuffix(" \(Self.composed)") })
    }

    private static func ok(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }
}
