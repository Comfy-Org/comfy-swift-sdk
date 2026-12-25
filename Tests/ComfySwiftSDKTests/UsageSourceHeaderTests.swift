import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("Comfy-Usage-Source — product surface attribution header", .serialized)
struct UsageSourceHeaderTests {

    private struct Sent: Equatable {
        let route: String
        let usageSource: String?
        let client: String?
    }

    private final class SentLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Sent] = []
        func record(_ request: URLRequest) {
            let entry = Sent(
                route: "\(request.httpMethod ?? "") \(request.url?.path ?? "")",
                usageSource: request.value(forHTTPHeaderField: "Comfy-Usage-Source"),
                client: request.value(forHTTPHeaderField: "X-Comfy-Client")
            )
            lock.lock(); entries.append(entry); lock.unlock()
        }
        var all: [Sent] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    private static func header(_ client: ComfyCloudClient) -> String? {
        client.session.configuration.httpAdditionalHeaders?["Comfy-Usage-Source"] as? String
    }

    /// A client on the SDK's real session configuration, routed to the stub protocol.
    private static func stubbedClient(usageSource: String?) -> ComfyCloudClient {
        let configuration = ComfySDKInfo.sessionConfiguration(usageSource: usageSource)
        configuration.protocolClasses = [TestURLProtocol.self]
        return ComfyCloudClient(
            credential: .apiKey("k"),
            projectId: nil,
            session: URLSession(configuration: configuration)
        )
    }

    private static func respond(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        let path = request.url?.path ?? ""
        let (status, body): (Int, String) = switch path {
        case _ where path.hasSuffix("/requests"): (201, #"{"request_id":"req-1","status":"IN_QUEUE"}"#)
        case _ where path.hasSuffix("/status"): (200, #"{"request_id":"req-1","status":"COMPLETED"}"#)
        case _ where path.hasSuffix("/cancel"): (202, #"{"status":"CANCELLATION_REQUESTED"}"#)
        case "/api/prompt": (200, #"{"prompt_id":"job-1"}"#)
        default: (200, "{}")
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(body.utf8))
    }

    @Test("every Router and workflow request carries the header when set, and none when unset",
          arguments: ["comfy-ios", nil, "not valid"])
    func everyRequest(usageSource: String?) async throws {
        let log = SentLog()
        TestURLProtocol.install { request in
            log.record(request)
            return Self.respond(request)
        }
        defer { TestURLProtocol.uninstall() }

        let client = Self.stubbedClient(usageSource: usageSource)
        _ = try await client.models.run("bfl/flux-2-pro", input: ["prompt": "a cat"])
        let handle = try await client.models.submit("bfl/flux-2-pro", input: ["prompt": "a cat"])
        _ = try await handle.status()
        _ = try await handle.result()
        _ = try await handle.cancel()
        _ = try await client.submit(WorkflowRequest(workflowJSON: ["1": ["class_type": "SaveImage"]]))

        let sent = log.all
        let base = "/v2/models/bfl/flux-2-pro"
        #expect(Set(sent.map(\.route)) == [
            "POST \(base)",
            "POST \(base)/requests",
            "GET \(base)/requests/req-1/status",
            "GET \(base)/requests/req-1",
            "PUT \(base)/requests/req-1/cancel",
            "POST /api/prompt",
        ])
        let expected = usageSource == "comfy-ios" ? "comfy-ios" : nil
        #expect(sent.allSatisfy { $0.usageSource == expected })
        #expect(sent.allSatisfy { $0.client == ComfySDKInfo.sdkToken })
    }

    @Test("both public initializers configure the header, and omit it by default")
    func publicInitializers() {
        #expect(Self.header(ComfyCloudClient(credential: .apiKey("k"), usageSource: "comfy-ios")) == "comfy-ios")
        #expect(Self.header(ComfyCloudClient(apiKey: "k", usageSource: "comfy-ios")) == "comfy-ios")
        #expect(Self.header(ComfyCloudClient(credential: .apiKey("k"))) == nil)
        #expect(Self.header(ComfyCloudClient(apiKey: "k")) == nil)
    }

    @Test("a sendable value passes through verbatim", arguments: [
        "comfy-ios", "comfy-cli/some_caller", "!~", String(repeating: "a", count: 64),
    ])
    func accepted(value: String) {
        #expect(ComfySDKInfo.usageSourceHeaderValue(value) == value)
    }

    @Test("an invalid value is ignored whole", arguments: [
        "", " ", "comfy ios", " comfy-ios", "comfy-ios\n", "comfy-ios\r\nX-Evil: 1", "comfy\tios",
        "comfy\u{0}ios", "comfy-ios\u{7F}", "comfy\u{A0}ios", "caf\u{E9}",
        String(repeating: "a", count: 65),
    ])
    func rejected(value: String) {
        #expect(ComfySDKInfo.usageSourceHeaderValue(value) == nil)
        #expect(Self.header(ComfyCloudClient(apiKey: "k", usageSource: value)) == nil)
    }

    @Test("an ignored value is logged once, without the value")
    func ignoredValueIsLogged() {
        #expect(Self.logged { _ = ComfyCloudClient(apiKey: "k", usageSource: "SENTINEL surface") } == [
            "configuration: usageSource ignored: must be 1 to 64 bytes of printable ASCII with no spaces",
        ])
    }

    @Test("an unset or valid value logs nothing", arguments: [nil, "comfy-ios"])
    func sendableValueIsNotLogged(usageSource: String?) {
        #expect(Self.logged { _ = ComfyCloudClient(apiKey: "k", usageSource: usageSource) }.isEmpty)
    }

    private final class LineLog: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func record(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    private static func logged(during body: () -> Void) -> [String] {
        let log = LineLog()
        SDKLog.overrideSink { category, message in log.record("\(category): \(message)") }
        defer { SDKLog.resetSink() }
        body()
        return log.all
    }
}
