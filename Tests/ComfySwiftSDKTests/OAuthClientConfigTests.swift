import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("OAuthClientConfig — parameterized client config + callback state verification")
struct OAuthClientConfigTests {

    private func queryItems(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }) { _, last in last }
    }

    // MARK: - Back-compat: comfyIOS carries the prior hardcoded values byte-identically

    @Test("comfyIOS default matches the prior hardcoded client id / redirect / scheme")
    func comfyIOSDefaultMatchesPriorConstants() {
        let config = OAuthClientConfig.comfyIOS
        #expect(config.clientId == "comfy-ios")
        #expect(config.redirectScheme == "org.comfy.ios")
        #expect(config.redirectURI == "org.comfy.ios://oauth-callback")
    }

    @Test("comfyIOS scopes match the prior hardcoded scope list, in order")
    func comfyIOSScopesMatchPriorList() {
        #expect(OAuthClientConfig.comfyIOS.scopes == [
            "comfy-cloud:workflows:read", "comfy-cloud:workflows:write",
            "comfy-cloud:jobs:read", "comfy-cloud:jobs:write",
            "comfy-cloud:files:read", "comfy-cloud:files:write",
        ])
    }

    @Test("comfyIOS scopes join to the exact prior space-separated scope string")
    func comfyIOSScopesJoinToPriorScopeString() {
        #expect(
            OAuthClientConfig.comfyIOS.scopes.joined(separator: " ")
                == "comfy-cloud:workflows:read comfy-cloud:workflows:write"
                + " comfy-cloud:jobs:read comfy-cloud:jobs:write"
                + " comfy-cloud:files:read comfy-cloud:files:write"
        )
    }

    @Test("comfyIOS redirect URI is scheme + :// (bare comfy:// denylisted, scheme has a dot)")
    func comfyIOSRedirectURIWellFormed() throws {
        let config = OAuthClientConfig.comfyIOS
        #expect(config.redirectURI.hasPrefix(config.redirectScheme + "://"))
        let scheme = try #require(config.redirectURI.split(separator: ":").first.map(String.init))
        #expect(scheme.contains("."))
    }

    @Test("oauthCallbackScheme static stays the comfyIOS redirect scheme")
    func oauthCallbackSchemeIsComfyIOSDefault() {
        #expect(ComfyCloudClient.oauthCallbackScheme == OAuthClientConfig.comfyIOS.redirectScheme)
        #expect(ComfyCloudClient.oauthCallbackScheme == "org.comfy.ios")
    }

    @Test("resource defaults to the prior hardcoded Comfy Cloud value")
    func resourceDefaultsToComfyCloud() {
        #expect(OAuthClientConfig.comfyIOS.resource == "https://cloud.comfy.org/api")
        let unspecified = OAuthClientConfig(
            clientId: "acme-app",
            redirectScheme: "com.acme.app",
            redirectURI: "com.acme.app://oauth-callback",
            scopes: ["acme:read"]
        )
        #expect(unspecified.resource == "https://cloud.comfy.org/api")
    }

    @Test("comfyIOSRouter is the comfy-ios client asking for the Router resource and scopes")
    func comfyIOSRouterPreset() {
        let config = OAuthClientConfig.comfyIOSRouter
        #expect(config.clientId == "comfy-ios")
        #expect(config.redirectScheme == "org.comfy.ios")
        #expect(config.redirectURI == "org.comfy.ios://oauth-callback")
        #expect(config.resource == "https://cloud.comfy.org/router")
        #expect(config.scopes == ["comfy-router:models:read", "comfy-router:models:invoke"])
    }

    // MARK: - Injected config flows into the authorize URL

    @Test("the authorize URL carries the Router config's resource and scopes")
    func routerConfigFlowsIntoAuthorizeURL() {
        let request = ComfyCloudClient.buildAuthorizationRequest(config: .comfyIOSRouter)
        let params = queryItems(of: request.authorizationURL)
        #expect(params["client_id"] == "comfy-ios")
        #expect(params["resource"] == "https://cloud.comfy.org/router")
        #expect(params["scope"] == "comfy-router:models:read comfy-router:models:invoke")
        #expect(request.config.resource == "https://cloud.comfy.org/router")
    }

    @Test("buildAuthorizationRequest(config:) injects client_id, redirect_uri, and scopes")
    func injectedConfigFlowsIntoAuthorizeURL() {
        let custom = OAuthClientConfig(
            clientId: "acme-app",
            redirectScheme: "com.acme.app",
            redirectURI: "com.acme.app://oauth-callback",
            scopes: ["acme:read", "acme:write"]
        )
        let params = queryItems(of: ComfyCloudClient.buildAuthorizationRequest(config: custom).authorizationURL)
        #expect(params["client_id"] == "acme-app")
        #expect(params["redirect_uri"] == "com.acme.app://oauth-callback")
        #expect(params["scope"] == "acme:read acme:write")
        // Shared protocol params are unchanged by the client config, and a config that names no
        // resource gets the Comfy Cloud one.
        #expect(params["response_type"] == "code")
        #expect(params["code_challenge_method"] == "S256")
        #expect(params["resource"] == "https://cloud.comfy.org/api")
    }

    @Test("the authorize URL escapes a literal + and does not double-encode existing escapes")
    func authorizeURLEscapesPlus() throws {
        let custom = OAuthClientConfig(
            clientId: "acme-app",
            redirectScheme: "com.acme.app",
            redirectURI: "com.acme.app://oauth-callback",
            scopes: ["acme:read+write", "acme:list"],
            resource: "https://acme.example/api+a%20b"
        )
        let url = ComfyCloudClient.buildAuthorizationRequest(config: custom).authorizationURL
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(!query.contains("+"))
        #expect(query.contains("api%2Ba%2520b"))
        let params = queryItems(of: url)
        #expect(params["resource"] == "https://acme.example/api+a%20b")
        #expect(params["scope"] == "acme:read+write acme:list")
    }

    @Test("default buildAuthorizationRequest() still uses the comfyIOS config")
    func defaultConfigStillComfyIOS() {
        let params = queryItems(of: ComfyCloudClient.buildAuthorizationRequest().authorizationURL)
        #expect(params["client_id"] == "comfy-ios")
        #expect(params["redirect_uri"] == "org.comfy.ios://oauth-callback")
        #expect(params["scope"] == OAuthClientConfig.comfyIOS.scopes.joined(separator: " "))
    }

    @Test("the returned request carries the config it was built with, for the exchange/refresh step")
    func requestCarriesItsConfig() {
        let custom = OAuthClientConfig(
            clientId: "acme-app",
            redirectScheme: "com.acme.app",
            redirectURI: "com.acme.app://oauth-callback",
            scopes: ["acme:read"]
        )
        let req = ComfyCloudClient.buildAuthorizationRequest(config: custom)
        #expect(req.config.clientId == "acme-app")
        #expect(req.config.redirectURI == "com.acme.app://oauth-callback")
        #expect(ComfyCloudClient.buildAuthorizationRequest().config.clientId == "comfy-ios")
    }

    // MARK: - extractCode(fromCallback:) matrix

    private func request(state: String) -> OAuthAuthorizationRequest {
        OAuthAuthorizationRequest(
            authorizationURL: URL(string: "https://cloud.comfy.org/oauth/authorize")!,
            state: state,
            codeVerifier: "verifier",
            config: .comfyIOS
        )
    }

    @Test("extractCode returns the code when state matches")
    func extractCodeValid() throws {
        let req = request(state: "test-state-123")
        let url = URL(string: "org.comfy.ios://oauth-callback?code=auth-code-xyz&state=test-state-123")!
        #expect(try req.extractCode(fromCallback: url) == "auth-code-xyz")
    }

    @Test("extractCode tolerates query-item ordering (state before code)")
    func extractCodeOrderIndependent() throws {
        let req = request(state: "test-state-123")
        let url = URL(string: "org.comfy.ios://oauth-callback?state=test-state-123&code=auth-code-xyz")!
        #expect(try req.extractCode(fromCallback: url) == "auth-code-xyz")
    }

    @Test("extractCode throws .authCancelled on an empty code")
    func extractCodeEmptyCode() {
        let req = request(state: "test-state-123")
        let url = URL(string: "org.comfy.ios://oauth-callback?code=&state=test-state-123")!
        do {
            _ = try req.extractCode(fromCallback: url)
            Issue.record("Expected .authCancelled, got success")
        } catch ComfyError.authCancelled {
        } catch {
            Issue.record("Expected .authCancelled, got \(error)")
        }
    }

    @Test("extractCode throws .authCancelled when code is missing")
    func extractCodeMissingCode() {
        let req = request(state: "test-state-123")
        let url = URL(string: "org.comfy.ios://oauth-callback?state=test-state-123")!
        do {
            _ = try req.extractCode(fromCallback: url)
            Issue.record("Expected .authCancelled, got success")
        } catch ComfyError.authCancelled {
        } catch {
            Issue.record("Expected .authCancelled, got \(error)")
        }
    }

    @Test("extractCode throws .authStateMismatch when a code arrives with no state")
    func extractCodeMissingState() {
        // A present code we can't state-verify is a CSRF/misconfiguration signal, not a user
        // cancellation, so an absent `state` fails closed the same way a mismatched one does.
        let req = request(state: "test-state-123")
        let url = URL(string: "org.comfy.ios://oauth-callback?code=auth-code-xyz")!
        do {
            _ = try req.extractCode(fromCallback: url)
            Issue.record("Expected .authStateMismatch, got success")
        } catch ComfyError.authStateMismatch {
        } catch {
            Issue.record("Expected .authStateMismatch, got \(error)")
        }
    }

    @Test("extractCode throws .authStateMismatch when state differs")
    func extractCodeStateMismatch() {
        let req = request(state: "test-state-123")
        let url = URL(string: "org.comfy.ios://oauth-callback?code=auth-code-xyz&state=WRONG-STATE")!
        do {
            _ = try req.extractCode(fromCallback: url)
            Issue.record("Expected .authStateMismatch, got success")
        } catch ComfyError.authStateMismatch {
        } catch {
            Issue.record("Expected .authStateMismatch, got \(error)")
        }
    }

    private func rejection(ofCallback query: String) -> ComfyError? {
        let url = URL(string: "org.comfy.ios://oauth-callback?\(query)")!
        do {
            _ = try request(state: "test-state-123").extractCode(fromCallback: url)
            return nil
        } catch {
            return error as? ComfyError
        }
    }

    @Test("a server refusal on the callback surfaces .authCodeRejected with its code", arguments: [
        "invalid_target", "invalid_scope", "unauthorized_client", "server_error",
    ])
    func extractCodeServerRefusal(code: String) throws {
        let error = rejection(
            ofCallback: "error=\(code)&error_description=not%20granted&state=test-state-123"
        )
        guard case let .authCodeRejected(reported, detail) = try #require(error) else {
            Issue.record("Expected .authCodeRejected, got \(String(describing: error))")
            return
        }
        #expect(reported == code)
        #expect(detail == "not granted")
    }

    @Test("a callback error description is form-decoded: + is a space, %2B is a plus", arguments: [
        ("not+granted", "not granted"),
        ("not%20granted", "not granted"),
        ("a%2Bb+c", "a+b c"),
    ])
    func extractCodeRefusalDecodesDescription(encoded: String, expected: String) throws {
        let error = rejection(
            ofCallback: "error=invalid_target&error_description=\(encoded)&state=test-state-123"
        )
        guard case let .authCodeRejected(_, detail) = try #require(error) else {
            Issue.record("Expected .authCodeRejected, got \(String(describing: error))")
            return
        }
        #expect(detail == expected)
    }

    @Test("a callback error stays .authCancelled when the user declined or state is unverified", arguments: [
        "error=access_denied&state=test-state-123",
        "error=&state=test-state-123",
        "error=invalid_target",
        "error=invalid_target&state=WRONG-STATE",
    ])
    func extractCodeErrorStaysCancelled(query: String) throws {
        let error = rejection(ofCallback: query)
        guard case .authCancelled = try #require(error) else {
            Issue.record("Expected .authCancelled, got \(String(describing: error))")
            return
        }
    }

    @Test("a callback error description never carries the request's own secrets")
    func extractCodeRefusalRedactsSecrets() throws {
        let error = rejection(
            ofCallback: "error=invalid_request&error_description=bad%20test-state-123&state=test-state-123"
        )
        guard case let .authCodeRejected(_, detail) = try #require(error) else {
            Issue.record("Expected .authCodeRejected, got \(String(describing: error))")
            return
        }
        #expect(try #require(detail).contains("test-state-123") == false)
    }

    // MARK: - resource validation

    @Test("resource must be an absolute URI with no fragment")
    func resourceValidation() {
        #expect(OAuthClientConfig.isValidResource("https://cloud.comfy.org/api"))
        #expect(OAuthClientConfig.isValidResource("https://cloud.comfy.org/router"))
        #expect(OAuthClientConfig.isValidResource("urn:acme:api"))
        #expect(!OAuthClientConfig.isValidResource(""))
        #expect(!OAuthClientConfig.isValidResource("/router"))
        #expect(!OAuthClientConfig.isValidResource("cloud.comfy.org/router"))
        #expect(!OAuthClientConfig.isValidResource("https://cloud.comfy.org/router#x"))
        #expect(!OAuthClientConfig.isValidResource("https://cloud.comfy.org/router#"))
    }
}
