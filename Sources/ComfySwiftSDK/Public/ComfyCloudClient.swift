import Foundation
import CryptoKit

/// A client for submitting workflows to [Comfy Cloud](https://cloud.comfy.org) and streaming their results.
///
/// Construct a client with a credential, submit a ``WorkflowRequest``, then iterate the
/// ``JobEvent`` stream from ``events(for:)`` until it reaches a terminal event.
///
/// ```swift
/// let client = ComfyCloudClient(apiKey: "your-api-key")
/// let job = try await client.submit(WorkflowRequest(workflowJSON: graph))
/// for try await event in client.events(for: job) {
///     if case .complete(let output) = event { /* use output.files */ }
/// }
/// ```
///
/// The client is `Sendable` and safe to share across tasks. Cancellation is cooperative:
/// cancel the task consuming an event stream and the SDK fires a best-effort server-side
/// cancel before finishing the stream.
public final class ComfyCloudClient: Sendable {

    private static let baseURL: URL = URL(string: "https://cloud.comfy.org")!

    /// Internal so tests can assert the OAuth config a factory threaded into the refresh path.
    let transport: Transport
    private let webSocketSession: WebSocketSession
    private let reattachCoordinator: ReattachCoordinator

    /// The Comfy Router surface — `client.models.run("bfl/flux-2-pro", input: [...])`.
    ///
    /// A different service from the workflow surface above it: Router runs a partner model by
    /// its canonical ID over one synchronous request against `https://api.comfy.org`, while
    /// ``submit(_:)`` queues a ComfyUI graph on `https://cloud.comfy.org`. The same credential
    /// authenticates both.
    public let models: RouterModels

    /// Live sessions with Comfy Router's realtime models —
    /// `client.realtime.connect("google/genie-4")`.
    ///
    /// Uses the same host, credential and session as ``models``.
    public let realtime: RouterRealtime

    /// The credential this client authenticates with. Internal so tests can assert the *mode* a
    /// factory produced (e.g. that ``ComfyAuth/signIn(presenter:store:config:clientIdentity:usageSource:)`` returns an
    /// ``ComfyCredential/oauthRefreshable(tokenProvider:refreshProvider:tokenStore:expiryProvider:)``
    /// client) without a way to leak the credential across the public surface.
    let credential: ComfyCredential

    /// The session every surface of this client sends on. Internal so tests can assert the headers
    /// the public initializers configure.
    let session: URLSession

    /// Creates a client authenticated with the given credential.
    ///
    /// - Parameters:
    ///   - credential: How the client authenticates each request — an API key or an OAuth token
    ///     provider. See ``ComfyCredential``.
    ///   - config: The OAuth client config the tokens were minted under. In
    ///     ``ComfyCredential/oauthRefreshable(tokenProvider:refreshProvider:tokenStore:expiryProvider:)``
    ///     mode the SDK-owned refresh grant sends this config's ``OAuthClientConfig/clientId`` and
    ///     ``OAuthClientConfig/resource``, which must match the client and resource the token was
    ///     issued for. Pass the same config used
    ///     with ``buildAuthorizationRequest(config:)`` / ``exchangeAuthorizationCode(_:codeVerifier:config:clientIdentity:)``
    ///     (available as ``OAuthAuthorizationRequest/config``). Defaults to ``OAuthClientConfig/comfyIOS``;
    ///     ignored for non-refreshable credentials.
    ///   - routerBaseURL: The host ``models`` and ``realtime`` send to. Defaults to
    ///     ``RouterModels/defaultBaseURL`` (`https://api.comfy.org`); override it to point the
    ///     Router surface at a staging host or a test stub. It does **not** move the workflow
    ///     surface, which stays on `https://cloud.comfy.org`. Every run stamps this client's
    ///     credential onto a request sent here, so the override must be an `https` URL with a
    ///     host and no query or fragment; anything else is refused when the first run composes
    ///     its route, rather than silently posting the credential elsewhere.
    ///   - projectId: The Comfy Cloud project runs act in by default, sent as `X-Comfy-Project-ID`
    ///     on a run's submit and image uploads. ``WorkflowRequest/projectId`` overrides it per run.
    ///     `nil` (the default) acts in the workspace's default project. Never sent to the Router
    ///     surface.
    ///   - clientIdentity: The app embedding the SDK, sent ahead of the SDK's own token in the
    ///     `X-Comfy-Client` header on every request, including the Router surface. `nil` (the
    ///     default) sends the SDK token alone. See ``ComfyClientIdentity``.
    ///   - usageSource: The product surface the client's calls come from, e.g. `comfy-ios`, sent
    ///     verbatim in the `Comfy-Usage-Source` header on every request, including the Router
    ///     surface. `nil` (the default) sends no such header. The value must be 1 to 64 bytes of
    ///     printable ASCII with no spaces; anything else is ignored and logged without its value,
    ///     and the header is not sent.
    ///     Name the surface, never the user.
    public convenience init(
        credential: ComfyCredential,
        config: OAuthClientConfig = .comfyIOS,
        routerBaseURL: URL = RouterModels.defaultBaseURL,
        projectId: String? = nil,
        clientIdentity: ComfyClientIdentity? = nil,
        usageSource: String? = nil
    ) {
        self.init(
            credential: credential,
            config: config,
            routerBaseURL: routerBaseURL,
            projectId: projectId,
            session: URLSession(configuration: ComfySDKInfo.sessionConfiguration(
                identity: clientIdentity,
                usageSource: usageSource
            ))
        )
    }

    /// Test seam: the public initializer with an injected session.
    init(
        credential: ComfyCredential,
        config: OAuthClientConfig = .comfyIOS,
        routerBaseURL: URL = RouterModels.defaultBaseURL,
        projectId: String?,
        session: URLSession
    ) {
        self.credential = credential
        self.session = session
        let transport = Transport(
            session: session,
            baseURL: Self.baseURL,
            credential: credential,
            oauthConfig: config,
            projectId: projectId
        )
        self.transport = transport
        self.webSocketSession = WebSocketSession(
            session: session,
            baseURL: Self.baseURL,
            credential: credential,
            transport: transport
        )
        self.reattachCoordinator = ReattachCoordinator(transport: transport)
        // Shares the session — and so the `X-Comfy-Client` and `Comfy-Usage-Source` headers — and the
        // transport, which is where credential injection and the OAuth refresh live. Only the base URL differs.
        let router = RouterTransport(
            session: session,
            baseURL: routerBaseURL,
            transport: transport
        )
        self.models = RouterModels(baseURL: routerBaseURL, transport: router)
        self.realtime = RouterRealtime(transport: router)
    }

    /// Creates a client authenticated with an API key.
    ///
    /// Equivalent to ``init(credential:)`` with ``ComfyCredential/apiKey(_:)``.
    ///
    /// - Parameters:
    ///   - apiKey: The Comfy Cloud API key. Held privately; never logged or exposed.
    ///   - projectId: The default project for runs. See
    ///     ``init(credential:config:routerBaseURL:projectId:clientIdentity:usageSource:)``.
    ///   - clientIdentity: The app embedding the SDK. See ``ComfyClientIdentity``.
    ///   - usageSource: The product surface the client's calls come from. See
    ///     ``init(credential:config:routerBaseURL:projectId:clientIdentity:usageSource:)``.
    public convenience init(
        apiKey: String,
        projectId: String? = nil,
        clientIdentity: ComfyClientIdentity? = nil,
        usageSource: String? = nil
    ) {
        self.init(
            credential: .apiKey(apiKey),
            projectId: projectId,
            clientIdentity: clientIdentity,
            usageSource: usageSource
        )
    }

    /// Submits a workflow to Comfy Cloud and returns a handle for streaming its lifecycle.
    ///
    /// The returned ``JobHandle`` is consumed by ``events(for:)`` to observe the job as it runs.
    /// Persist ``JobHandle/id`` if you need to ``reattach(promptId:hasEmittedFinalizing:)`` after
    /// the app is relaunched.
    ///
    /// - Parameter request: The workflow graph and inputs to run. The SDK posts
    ///   ``WorkflowRequest/workflowJSON`` verbatim and does not validate the graph.
    /// - Returns: A ``JobHandle`` identifying the queued job.
    /// - Throws: ``ComfyError`` — `.authInvalid` if the credential is rejected,
    ///   `.offline` / `.timeout` / `.network` on transport failure, or `.serverRejected`
    ///   if Comfy Cloud refuses the workflow. A refused project is `.serverRejected` with
    ///   `.other("project_not_found")`, `"project_access_denied"`, `"projects_not_available"`,
    ///   `"project_frozen"` or `"project_id_invalid"`. A `401`/`403` on a refreshable OAuth client
    ///   whose config names another resource is `.other("oauth_resource_not_cloud")`; see
    ///   ``OAuthClientConfig/comfyIOSRouter``.
    public func submit(_ request: WorkflowRequest) async throws -> JobHandle {
        try await transport.submitJob(request)
    }

    /// Returns a cold stream of lifecycle events for a submitted job.
    ///
    /// The WebSocket connection opens when you first iterate the returned stream, which yields
    /// ``JobEvent`` values in order until terminating with `.complete`, `.failed`, or `.cancelled`.
    /// Cancelling the consuming task fires a best-effort server-side cancel and yields a final
    /// `.cancelled` event.
    ///
    /// - Parameter handle: A handle returned by ``submit(_:)``.
    /// - Returns: An `AsyncThrowingStream` of ``JobEvent``. Every error thrown during iteration is
    ///   a ``ComfyError`` (the stream is typed as `Error` only because typed `AsyncThrowingStream`
    ///   throws require a newer OS than this package targets).
    public func events(for handle: JobHandle) -> AsyncThrowingStream<JobEvent, Error> {
        webSocketSession.eventStream(for: handle)
    }

    /// Resumes a job's event stream after a network drop.
    ///
    /// Issues a single catch-up request to recover the job's current state, synthesizes the
    /// events needed to bring your state machine up to date, then continues yielding ``JobEvent``
    /// values until the job terminates. If the job has already finished, the stream emits exactly
    /// one terminal event and closes.
    ///
    /// - Parameters:
    ///   - handle: A handle for the in-flight job, from ``submit(_:)``.
    ///   - hasEmittedFinalizing: Pass `true` if your UI already showed a finalizing state for this
    ///     job, to suppress a duplicate `.finalizing` event on resume. Defaults to `false`.
    /// - Returns: An `AsyncThrowingStream` of ``JobEvent``; errors thrown during iteration are
    ///   ``ComfyError``.
    public func reattach(
        to handle: JobHandle,
        hasEmittedFinalizing: Bool = false
    ) -> AsyncThrowingStream<JobEvent, Error> {
        reattachCoordinator.reattach(to: handle, hasEmittedFinalizing: hasEmittedFinalizing)
    }

    /// Resumes a job's event stream by its opaque prompt id, for resuming after an app relaunch.
    ///
    /// Behaves like ``reattach(to:hasEmittedFinalizing:)`` but takes the id string from a persisted
    /// ``JobHandle/id``, so callers that stored the id across a process restart can resume without
    /// reconstructing a handle.
    ///
    /// - Parameters:
    ///   - promptId: The opaque id from a prior ``submit(_:)``, as exposed by ``JobHandle/id``.
    ///   - hasEmittedFinalizing: Pass `true` if your UI already showed a finalizing state for this
    ///     job, to suppress a duplicate `.finalizing` event on resume. Defaults to `false`.
    /// - Returns: An `AsyncThrowingStream` of ``JobEvent``; errors thrown during iteration are
    ///   ``ComfyError``.
    public func reattach(
        promptId: String,
        hasEmittedFinalizing: Bool = false
    ) -> AsyncThrowingStream<JobEvent, Error> {
        let handle = JobHandle(id: promptId)
        return reattachCoordinator.reattach(
            to: handle,
            hasEmittedFinalizing: hasEmittedFinalizing
        )
    }

    /// Validates the credential with a lightweight authenticated round-trip.
    ///
    /// Performs a single authenticated request and returns on success. In OAuth mode the token
    /// provider is invoked first. Useful for confirming a freshly entered API key before storing it.
    ///
    /// - Throws: ``ComfyError`` — `.authInvalid` on a `401`/`403` (or a failing OAuth token
    ///   provider), or `.network` / `.offline` / `.timeout` / `.unknown` on other failures. This
    ///   checks Comfy Cloud access, so a refreshable OAuth client whose config names another
    ///   resource gets `.serverRejected` with `.other("oauth_resource_not_cloud")` on a `401`/`403`.
    ///   That does not mean the session is invalid; do not sign the user out on it.
    public func validate() async throws {
        try await transport.validateAuth()
    }

    /// Detaches the live event stream for a job without cancelling the job.
    ///
    /// Stops consuming the WebSocket stream for `jobId` while leaving the cloud-side job running —
    /// unlike cancelling the consuming task, which fires a server-side cancel. The detached stream's
    /// consumer sees its loop end normally, with no thrown error. No-op if no stream is registered
    /// for `jobId`.
    ///
    /// - Parameter jobId: The id of the job whose live stream should be detached.
    public func detachEvents(jobId: String) {
        webSocketSession.detachStream(jobId: jobId)
    }

    /// The custom URL scheme the first-party Comfy iOS app uses for the OAuth callback.
    ///
    /// This is the ``OAuthClientConfig/comfyIOS`` default. Apps that supply their own
    /// ``OAuthClientConfig`` should use their config's ``OAuthClientConfig/redirectScheme``
    /// as the `ASWebAuthenticationSession` callback scheme instead.
    public static let oauthCallbackScheme: String = OAuthClientConfig.comfyIOS.redirectScheme

    /// Builds the material for one "Sign in with Comfy" authorization attempt.
    ///
    /// Mints a fresh PKCE code verifier and S256 challenge, a `state` nonce, and the fully-formed
    /// authorize URL. Open ``OAuthAuthorizationRequest/authorizationURL`` in an
    /// `ASWebAuthenticationSession`, then redeem the returned code with
    /// ``exchangeAuthorizationCode(_:codeVerifier:config:clientIdentity:)``.
    ///
    /// - Parameter config: The OAuth client parameters (client id, redirect URI, scopes,
    ///   resource) to build the request for. Defaults to ``OAuthClientConfig/comfyIOS``.
    /// - Returns: An ``OAuthAuthorizationRequest`` carrying the authorize URL, `state`, and the
    ///   `codeVerifier` to retain for the token exchange. The verifier and state are secrets — do
    ///   not log them.
    public static func buildAuthorizationRequest(
        config: OAuthClientConfig = .comfyIOS
    ) -> OAuthAuthorizationRequest {
        var rng = SystemRandomNumberGenerator()

        let rawBytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        let codeVerifier = base64URLEncode(Data(rawBytes))

        let digest = SHA256.hash(data: Data(codeVerifier.utf8))
        let codeChallenge = base64URLEncode(Data(digest))

        let stateBytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        let state = base64URLEncode(Data(stateBytes))

        guard var components = URLComponents(
            url: OAuthConfiguration.authorizationEndpoint,
            resolvingAgainstBaseURL: false
        ) else {
            fatalError("OAuthConfiguration.authorizationEndpoint is not a parseable URL")
        }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: OAuthConfiguration.pkceCodeChallengeMethod),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "resource", value: config.resource),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
        ]
        // The query is form-encoded (RFC 6749 §4.1.1), where a literal `+` means a space, but
        // `queryItems` leaves `+` as is. Escape it so the server reads the same values here as on
        // the token exchange.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else {
            fatalError("OAuthConfiguration produced an invalid authorize URL")
        }

        return OAuthAuthorizationRequest(
            authorizationURL: url,
            state: state,
            codeVerifier: codeVerifier,
            config: config
        )
    }

    /// Redeems an authorization code for an OAuth token pair.
    ///
    /// Call after the web-session callback returns a code, passing the `codeVerifier` from the
    /// matching ``buildAuthorizationRequest(config:)``. Persist the returned tokens (for example,
    /// in the Keychain) and construct an OAuth-mode client with ``ComfyCredential`` — passing the
    /// same config to ``init(credential:config:)`` so the SDK-owned refresh grant matches.
    ///
    /// - Parameters:
    ///   - code: The authorization code from the callback URL.
    ///   - codeVerifier: The PKCE verifier from the originating
    ///     ``buildAuthorizationRequest(config:)``.
    ///   - config: The OAuth client parameters (client id, redirect URI, resource) to redeem
    ///     against. Must match the config the authorization request was built with — pass the request's
    ///     ``OAuthAuthorizationRequest/config`` to keep them in lockstep. Defaults to
    ///     ``OAuthClientConfig/comfyIOS``.
    ///   - clientIdentity: The app embedding the SDK, sent in the `X-Comfy-Client` header. Pass the
    ///     same value the client is built with. See ``ComfyClientIdentity``. The exchange never sends
    ///     `Comfy-Usage-Source`: that header attributes a client's calls, and no client exists yet.
    /// - Returns: An ``OAuthTokenResponse`` with the access and refresh tokens.
    /// - Throws: ``ComfyError`` on network failure, or
    ///   ``ComfyError/authCodeRejected(code:detail:)`` when the token endpoint refuses the
    ///   exchange (HTTP 400). Retrying the same code cannot succeed. Read that case's
    ///   `code` to tell the two recoveries apart: `"invalid_grant"` means the code was
    ///   expired, already redeemed, or unknown, and a fresh sign-in clears it, while the
    ///   other RFC 6749 §5.2 codes report a malformed request or a client not configured
    ///   for this grant — a bad `code` or `codeVerifier` argument, or a `config` whose
    ///   `client_id` / `redirect_uri` does not match the one the code was issued against
    ///   — none of which re-signing-in will fix.
    public static func exchangeAuthorizationCode(
        _ code: String,
        codeVerifier: String,
        config: OAuthClientConfig = .comfyIOS,
        clientIdentity: ComfyClientIdentity? = nil
    ) async throws -> OAuthTokenResponse {
        try await makeExchanger(clientIdentity: clientIdentity)
            .exchange(code: code, codeVerifier: codeVerifier, config: config)
    }

    /// Internal so tests can assert the headers the exchange's own session carries.
    static func makeExchanger(clientIdentity: ComfyClientIdentity?) -> OAuthExchanger {
        OAuthExchanger(
            session: URLSession(configuration: ComfySDKInfo.sessionConfiguration(identity: clientIdentity))
        )
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
