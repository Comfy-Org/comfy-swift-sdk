import Foundation

internal actor Transport {

    private let session: URLSession
    private let baseURL: URL
    private let credential: ComfyCredential
    /// The config the refresh grant is sent under. Internal so tests can assert which one a client
    /// factory threaded through.
    let oauthConfig: OAuthClientConfig
    private let projectId: String?

    static let projectHeader = "X-Comfy-Project-ID"

    /// Whether requests carry the credential in `X-API-Key` rather than `Authorization`.
    internal nonisolated var usesAPIKey: Bool {
        if case .apiKey = credential { return true }
        return false
    }

    private var isRefreshing = false
    /// The sign-in the running refresh was started for; `nil` when unknown or none is running.
    private var refreshSignIn: String?
    /// How many refreshes have ended, and how the last one did, so a `401` retry can tell that one
    /// ended while it was reading the stored sign-in.
    private var endedRefreshes = 0
    private var lastRefresh: (signIn: String?, error: (any Error)?)?
    /// One entry per caller waiting on the running refresh. A caller that gives up removes its own.
    private(set) var refreshWaiters: [RouterRealtimeOneShot<OAuthTokenResponse>] = []

    private let proactiveRefreshMargin: TimeInterval = 60.0

    internal init(
        session: URLSession,
        baseURL: URL,
        credential: ComfyCredential,
        oauthConfig: OAuthClientConfig = .comfyIOS,
        projectId: String? = nil
    ) {
        self.session = session
        self.baseURL = baseURL
        self.credential = credential
        self.oauthConfig = oauthConfig
        self.projectId = projectId
    }

    /// The sign-in the stored access token belongs to, or `nil` when the token names none or there
    /// is no token. A failed or cancelled read throws instead: `nil` matches every sign-in, so
    /// returning it would switch the sign-in checks off.
    private func currentSignIn() async throws -> String? {
        guard case .oauthRefreshable(let tokenProvider, _, _, _) = credential else { return nil }
        do {
            return SignInID.of(try await normalizeToken { try await tokenProvider() })
        } catch ComfyError.authInvalid, ComfyError.authExpired {
            // No access token to compare. The refresh decides whether the user is signed out.
            return nil
        }
    }

    /// The error for a call on `signIn` that failed with `error`: ``ComfyError/cancelled`` when the
    /// store now holds a different sign-in, so an app that signs out on
    /// ``ComfyError/authExpired`` does not clear the new one. If the store cannot be read, that error
    /// is returned instead, because nothing then shows whose sign-in `error` is about. A caller
    /// cancelled by then gets ``ComfyError/cancelled``, even when its sign-in is unknown.
    private func failure(_ error: any Error, on signIn: String?) async -> any Error {
        guard !Task.isCancelled else { return ComfyError.cancelled }
        guard signIn != nil else { return error }
        let outcome: any Error
        do {
            outcome = SignInID.differ(signIn, try await currentSignIn()) ? ComfyError.cancelled : error
        } catch let readError {
            outcome = readError
        }
        // Again, because the caller may have been cancelled during that read.
        return Task.isCancelled ? ComfyError.cancelled : outcome
    }

    /// Waits for a running refresh that belongs to a different sign-in than `signIn`, ignoring how
    /// it ends, and returns `true` so the caller re-reads its state. Returns `false`, without
    /// suspending, when there is none: the caller may then go straight on to `performRefresh`.
    ///
    /// Throws ``ComfyError/cancelled`` as soon as the waiting task is cancelled.
    private func waitOutForeignRefresh(_ signIn: String?) async throws -> Bool {
        guard isRefreshing, SignInID.differ(refreshSignIn, signIn) else { return false }
        let waiter = RouterRealtimeOneShot<OAuthTokenResponse>()
        refreshWaiters.append(waiter)
        defer { refreshWaiters.removeAll { $0 === waiter } }
        _ = try? await waiter.value()
        guard !Task.isCancelled else { throw ComfyError.cancelled }
        return true
    }

    /// Refreshes the tokens once for every caller waiting at the same time on `signIn`.
    ///
    /// Call it right after `waitOutForeignRefresh` returns `false`, so it never joins a refresh for
    /// another sign-in. Throws ``ComfyError/cancelled`` if the new tokens belong to a different
    /// sign-in, which happens when one lands before the refresh reads the stored refresh token, or if
    /// the refresh fails and the store holds a different sign-in by then.
    ///
    /// Cancelling a caller ends only that caller's wait, with ``ComfyError/cancelled``. The refresh
    /// itself carries on: others may be waiting on it, and its rotated token must still be stored.
    /// The refresh is the only task, so callers that give up leave nothing suspended behind them.
    private func performRefresh(
        for signIn: String?,
        refreshProvider: @escaping OAuthRefreshProvider,
        tokenStore: @escaping OAuthTokenStore
    ) async throws -> OAuthTokenResponse {
        let waiter = RouterRealtimeOneShot<OAuthTokenResponse>()
        refreshWaiters.append(waiter)
        defer { refreshWaiters.removeAll { $0 === waiter } }
        if !isRefreshing {
            isRefreshing = true
            refreshSignIn = signIn
            Task {
                let result: Result<OAuthTokenResponse, any Error>
                do {
                    let executor = OAuthTokenRefreshExecutor(session: self.session)
                    let refreshToken = try await refreshProvider()
                    let newTokens = try await executor.refresh(using: refreshToken, config: self.oauthConfig)
                    try await tokenStore(newTokens)
                    result = .success(newTokens)
                } catch {
                    result = .failure(error)
                }
                self.finishRefresh(result)
            }
        }
        let tokens: OAuthTokenResponse
        do {
            tokens = try await waiter.value()
        } catch {
            throw await failure(error, on: signIn)
        }
        guard !SignInID.differ(signIn, SignInID.of(tokens.accessToken)) else {
            throw ComfyError.cancelled
        }
        return tokens
    }

    /// Called by the refresh and not by a caller, who may stop waiting first: a second refresh
    /// started meanwhile would spend the same refresh token twice.
    private func finishRefresh(_ result: Result<OAuthTokenResponse, any Error>) {
        endedRefreshes += 1
        if case .failure(let error) = result {
            lastRefresh = (refreshSignIn, error)
        } else {
            lastRefresh = (refreshSignIn, nil)
        }
        isRefreshing = false
        refreshSignIn = nil
        let waiters = refreshWaiters
        refreshWaiters = []
        for waiter in waiters { waiter.settle(result) }
    }

    /// Returns a refreshed access token when the stored one is about to expire, else `nil`. Throws
    /// ``ComfyError/cancelled``, without refreshing, when the store holds a different sign-in than
    /// the one the running call is bound to.
    private func refreshIfNearExpiry(
        refreshProvider: @escaping OAuthRefreshProvider,
        tokenStore: @escaping OAuthTokenStore,
        expiryProvider: OAuthExpiryProvider
    ) async throws -> String? {
        func needsRefresh() throws -> Bool {
            try expiryProvider().map { $0.timeIntervalSinceNow < proactiveRefreshMargin } ?? true
        }
        var signIn: String?
        repeat {
            // Spares the store a read on the usual path, where the token is not near expiry.
            guard try needsRefresh() else { return nil }
            signIn = try await currentSignIn()
            guard !SignInID.differ(SignInScope.current?.signIn, signIn) else {
                throw ComfyError.cancelled
            }
            // Again, because a refresh may have finished during that read. Nothing suspends between
            // here and joining or starting a refresh, so a token just rotated is not rotated twice.
            guard try needsRefresh() else { return nil }
        } while try await waitOutForeignRefresh(signIn)
        let newTokens = try await performRefresh(
            for: signIn,
            refreshProvider: refreshProvider,
            tokenStore: tokenStore
        )
        return newTokens.accessToken
    }

    /// Runs `perform`, and — in
    /// ``ComfyCredential/oauthRefreshable(tokenProvider:refreshProvider:tokenStore:expiryProvider:)``
    /// mode only — answers a thrown ``ComfyError/authInvalid`` with exactly one OAuth refresh
    /// and one re-send. A second `authInvalid` after that refresh surfaces
    /// ``ComfyError/authExpired`` rather than looping.
    ///
    /// The call stays with the sign-in its first authorized request used. If the user has signed in
    /// again by the time a `401` is retried, it throws ``ComfyError/cancelled`` instead of
    /// refreshing or re-sending as the new sign-in. Tokens whose sign-in cannot be read count as
    /// the same one. Several calls that make up one operation share a sign-in by passing the same
    /// `scope`.
    ///
    /// `internal` rather than `private` so `RouterTransport` reuses this one implementation
    /// instead of carrying a second copy of the refresh-once-then-give-up rule. Every caller
    /// must throw `.authInvalid` from *inside* `perform` for the retry to engage.
    internal func withAuthRetry<T>(
        scope: SignInScope = SignInScope(),
        perform: () async throws -> T
    ) async throws -> T {
        guard case .oauthRefreshable(_, let refreshProvider, let tokenStore, _) = credential else {
            return try await perform()
        }
        do {
            return try await SignInScope.$current.withValue(scope) { try await perform() }
        } catch ComfyError.authInvalid {
            let endedBefore = endedRefreshes
            // The scope is unbound when no token could be read for the first send. The stored
            // sign-in then stands in, so this call does not join another sign-in's refresh.
            var signIn: String?
            repeat {
                let stored = try await currentSignIn()
                guard !SignInID.differ(scope.signIn, stored) else { throw ComfyError.cancelled }
                signIn = scope.signIn ?? stored
            } while try await waitOutForeignRefresh(signIn)
            // A refresh for this sign-in that ended during that read counts as this call's one
            // refresh. Starting another would rotate a token that was only just issued.
            if endedRefreshes != endedBefore, let last = lastRefresh,
               !SignInID.differ(last.signIn, signIn) {
                if let error = last.error { throw await failure(error, on: signIn) }
            } else {
                _ = try await performRefresh(
                    for: signIn,
                    refreshProvider: refreshProvider,
                    tokenStore: tokenStore
                )
            }
            do {
                // Same scope, so `applyAuth` refuses a sign-in that landed after the refresh.
                return try await SignInScope.$current.withValue(scope) { try await perform() }
            } catch ComfyError.authInvalid {
                throw await failure(ComfyError.authExpired, on: scope.signIn ?? signIn)
            }
        }
    }

    /// Stamps the client's credential onto `request` — `X-API-Key` in API-key mode, an
    /// `Authorization: Bearer` header in either OAuth mode — and returns the bearer token when
    /// there is one (the submit path forwards it in `extra_data`), `nil` in API-key mode.
    ///
    /// In
    /// ``ComfyCredential/oauthRefreshable(tokenProvider:refreshProvider:tokenStore:expiryProvider:)``
    /// mode this is also where the *proactive* refresh fires, so a token inside the 60-second
    /// expiry margin is renewed before the request goes out rather than after it comes back 401.
    /// Inside `withAuthRetry` it throws ``ComfyError/cancelled``, leaving `request` unstamped, when
    /// the token belongs to a different sign-in than the call's earlier requests.
    ///
    /// `internal` rather than `private` so `RouterTransport` injects credentials through this
    /// one implementation; duplicating it there would fork the proactive-refresh rule.
    @discardableResult
    internal func applyAuth(to request: inout URLRequest) async throws -> String? {
        switch credential {
        case .apiKey(let key):
            request.setValue(key, forHTTPHeaderField: "X-API-Key")
            return nil
        case .oauth(let tokenProvider):
            let token = try await normalizeToken { try await tokenProvider() }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return token
        case .oauthRefreshable(let tokenProvider, let refreshProvider, let tokenStore, let expiryProvider):
            let token = try await normalizeToken {
                let freshToken = try await refreshIfNearExpiry(
                    refreshProvider: refreshProvider,
                    tokenStore: tokenStore,
                    expiryProvider: expiryProvider
                )
                if let freshToken { return freshToken }
                return try await tokenProvider()
            }
            try SignInScope.current?.check(token)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return token
        }
    }

    /// Shared HTTP plumbing for the `session.data(for:)`-based endpoints. Sends the
    /// request (auth is applied per-caller beforehand), translates transport errors,
    /// optionally runs the 400/422 error-body check, then the status check. Decoding
    /// stays per-caller. The `download(for:)`-based temp-file path and the deliberately
    /// swallowing `cancelJob` do not route through here.
    ///
    /// `parseErrorBody` gates the `checkBody` step so this shared helper preserves each
    /// endpoint's pre-existing behavior: the write endpoints (upload/submit) and the
    /// `api/view` downloads inspect a 400/422 body to surface `.serverRejected`, while
    /// the `api/queue` / `api/jobs` reads deliberately skip it — a 400/422 there stays a
    /// transient `.network` so `PollingFallback` keeps retrying rather than giving up.
    private func send(
        _ request: URLRequest,
        parseErrorBody: Bool = true
    ) async throws -> (Data, URLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Self.translate(error)
        }

        // Checked before `checkStatus`, which would turn a 403 into `.authInvalid` and so into a
        // pointless OAuth refresh and re-send.
        if let http = response as? HTTPURLResponse,
           request.value(forHTTPHeaderField: Self.projectHeader) != nil,
           let reason = Self.projectRefusal(data, status: http.statusCode) {
            throw ComfyError.serverRejected(reason: reason)
        }

        if parseErrorBody,
           let http = response as? HTTPURLResponse,
           http.statusCode == 400 || http.statusCode == 422 {
            try Self.checkBody(data, status: http.statusCode)
        }

        try checkCloudAccess(response)
        try Self.checkStatus(response)
        return (data, response)
    }

    /// Reports a 401/403 from the Comfy Cloud host as `.serverRejected` when the client's tokens
    /// were requested for another resource. Runs before `checkStatus`, whose `.authInvalid` would
    /// start a refresh that cannot change the token's resource and end in `.authExpired`, telling
    /// the app to sign out a user whose session is valid.
    ///
    /// The response's own host decides, because an `api/view` download can be redirected to storage
    /// on another host. A refusal from there says nothing about the token's resource, so it is left
    /// to `checkStatus`.
    ///
    /// Only the refreshable mode carries a meaningful `oauthConfig`; the others ignore it. The
    /// Router surface does its own status handling and never reaches this.
    private func checkCloudAccess(_ response: URLResponse) throws {
        guard case .oauthRefreshable = credential,
              oauthConfig.resource != OAuthClientConfig.comfyIOS.resource,
              let http = response as? HTTPURLResponse,
              http.statusCode == 401 || http.statusCode == 403,
              let host = http.url?.host, let cloudHost = baseURL.host,
              host.caseInsensitiveCompare(cloudHost) == .orderedSame else {
            return
        }
        throw ComfyError.serverRejected(reason: .other("oauth_resource_not_cloud"))
    }

    /// Builds the `api/view` URL shared by the two download endpoints, failing fast
    /// on a malformed URL rather than composing a request against a bad base.
    private func viewURL(filename: String, subfolder: String, type: String) throws -> URL {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("api/view"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "subfolder", value: subfolder),
            URLQueryItem(name: "type", value: type)
        ]
        guard let url = components?.url else {
            throw ComfyError.unknown(underlying: URLError(.badURL))
        }
        return url
    }

    internal func uploadImage(
        _ imageData: Data,
        mimeType: String,
        projectId: String?,
        scope: SignInScope
    ) async throws -> String {
        try await withAuthRetry(scope: scope) {
            try await performUploadImage(imageData, mimeType: mimeType, projectId: projectId)
        }
    }

    private func performUploadImage(
        _ imageData: Data,
        mimeType: String,
        projectId: String?
    ) async throws -> String {
        let url = baseURL.appendingPathComponent("api/upload/image")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        try await applyAuth(to: &urlRequest)
        if let projectId {
            urlRequest.setValue(projectId, forHTTPHeaderField: Self.projectHeader)
        }

        let boundary = "ComfySwiftSDK-\(UUID().uuidString)"
        urlRequest.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )

        let ext = mimeType == "image/png" ? "png" : "jpg"
        let filename = "input.\(ext)"

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"image\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(imageData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        urlRequest.httpBody = body

        let (data, _) = try await send(urlRequest)

        do {
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = json["name"] as? String {
                return name
            }
            if let name = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
            return filename
        } catch {
            return filename
        }
    }

    internal func submitJob(_ request: WorkflowRequest) async throws -> JobHandle {
        // Interim guard (issue #16): patchLoadImageNodes rewrites *every* LoadImage node, so a
        // second image input would silently overwrite the first ("last image wins"). Until keyed
        // input→node mapping lands, fail fast rather than bind the wrong image to a node.
        let imageInputCount = request.inputs.reduce(into: 0) { count, input in
            if case .image = input { count += 1 }
        }
        guard imageInputCount <= 1 else {
            throw ComfyError.serverRejected(reason: .other("multiple_image_inputs_unsupported"))
        }

        // Node-targeted inputs must map 1:1 to distinct nodes. Two `.namedImage` inputs on the
        // same node would silently clobber each other (last write wins) — the same failure class
        // the `.image` guard above prevents — so reject the request up front.
        var targetedNodeIds = Set<String>()
        for input in request.inputs {
            guard case .namedImage(_, _, let nodeId) = input else { continue }
            guard targetedNodeIds.insert(nodeId).inserted else {
                throw ComfyError.serverRejected(reason: .other("duplicate_named_image_node"))
            }
        }

        let projectId = try Self.resolveProjectId(override: request.projectId, fallback: self.projectId)

        // One sign-in for the uploads and the submit: the prompt names images only that sign-in may
        // be able to read, and it is what gets billed.
        let scope = SignInScope()
        var workflowJSON = request.workflowJSON
        // Apply blanket `.image` patches BEFORE node-targeted `.namedImage` patches. Both can touch
        // the same LoadImage node; the caller's explicit `nodeId` binding must win, so the targeted
        // pass has to run last (patch order, not input order, decides the final image).
        for input in request.inputs {
            guard case .image(let imageData, let mimeType) = input else { continue }
            let uploadedName = try await uploadImage(imageData, mimeType: mimeType, projectId: projectId, scope: scope)
            workflowJSON = Self.patchLoadImageNodes(workflowJSON, uploadedFilename: uploadedName)
        }
        for input in request.inputs {
            guard case .namedImage(let imageData, let mimeType, let nodeId) = input else { continue }
            let uploadedName = try await uploadImage(imageData, mimeType: mimeType, projectId: projectId, scope: scope)
            workflowJSON = try Self.patchLoadImageNode(
                workflowJSON,
                nodeId: nodeId,
                uploadedFilename: uploadedName
            )
        }
        let patchedJSON = workflowJSON
        return try await withAuthRetry(scope: scope) {
            try await performSubmitPrompt(
                workflowJSON: patchedJSON,
                extraData: request.extraData,
                projectId: projectId
            )
        }
    }

    /// The project a run acts in: the per-run value when set, else the client default. An empty
    /// string counts as unset. Anything outside printable ASCII, or over 128 bytes, is refused
    /// before it reaches a header line.
    static func resolveProjectId(override: String?, fallback: String?) throws -> String? {
        guard let id = [override, fallback].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            return nil
        }
        guard id.utf8.count <= 128,
              id.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else {
            throw ComfyError.serverRejected(reason: .other("project_id_invalid"))
        }
        return id
    }

    /// Maps Comfy Cloud's refusal of a named project (`{"code": ..., "message": ...}`) to a
    /// stable `.other` identifier. `nil` leaves the response to the ordinary status mapping.
    static func projectRefusal(_ data: Data, status: Int) -> ServerRejectionReason? {
        guard status == 400 || status == 403 || status == 404,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["code"] as? String else {
            return nil
        }
        switch (status, code) {
        case (400, "project_id_invalid"): return .other("project_id_invalid")
        case (404, "not_found"): return .other("project_not_found")
        case (403, "permission_denied"): return .other("project_access_denied")
        case (403, "projects_not_available"): return .other("projects_not_available")
        case (403, "project_frozen"): return .other("project_frozen")
        default: return nil
        }
    }

    private func performSubmitPrompt(
        workflowJSON: [String: Any],
        extraData: [String: Any]?,
        projectId: String?
    ) async throws -> JobHandle {
        let url = baseURL.appendingPathComponent("api/prompt")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let bearerToken = try await applyAuth(to: &urlRequest)
        if let projectId {
            urlRequest.setValue(projectId, forHTTPHeaderField: Self.projectHeader)
        }

        var body: [String: Any] = ["prompt": workflowJSON]
        var mergedExtraData = extraData ?? [:]
        if let bearerToken {
            mergedExtraData["auth_token_comfy_org"] = bearerToken
        }
        if !mergedExtraData.isEmpty {
            body["extra_data"] = mergedExtraData
        }

        do {
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw ComfyError.unknown(underlying: error)
        }

        let (data, _) = try await send(urlRequest)

        do {
            let dto = try JSONDecoder().decode(SubmitJobDTO.self, from: data)
            if let serverError = dto.error, !serverError.isEmpty {
                throw ComfyError.unknown(underlying: SubmitErrorBody(message: serverError))
            }
            return JobHandle(id: dto.promptId)
        } catch let comfyError as ComfyError {
            throw comfyError
        } catch {
            throw ComfyError.unknown(underlying: error)
        }
    }

    internal func validateAuth() async throws {
        try await withAuthRetry { try await performValidateAuth() }
    }

    private func performValidateAuth() async throws {
        let url = baseURL.appendingPathComponent("api/queue")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        try await applyAuth(to: &urlRequest)

        _ = try await send(urlRequest, parseErrorBody: false)
    }

    internal func fetchJobStatus(id: String) async throws -> JobDetailResponse {
        try await withAuthRetry { try await performFetchJobStatus(id: id) }
    }

    private func performFetchJobStatus(id: String) async throws -> JobDetailResponse {
        let url = baseURL.appendingPathComponent("api/jobs/\(id)")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        try await applyAuth(to: &urlRequest)

        let (data, _) = try await send(urlRequest, parseErrorBody: false)

        do {
            return try JSONDecoder().decode(JobDetailResponse.self, from: data)
        } catch {
            throw ComfyError.unknown(underlying: error)
        }
    }

    internal func cancelJob(id: String) async {
        let url = baseURL.appendingPathComponent("api/jobs/\(id)/cancel")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        _ = try? await applyAuth(to: &urlRequest)
        _ = try? await session.data(for: urlRequest)
    }

    internal func downloadView(
        filename: String,
        subfolder: String,
        type: String
    ) async throws -> (Data, String) {
        try await withAuthRetry {
            try await performDownloadView(filename: filename, subfolder: subfolder, type: type)
        }
    }

    private func performDownloadView(
        filename: String,
        subfolder: String,
        type: String
    ) async throws -> (Data, String) {
        let url = try viewURL(filename: filename, subfolder: subfolder, type: type)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        try await applyAuth(to: &urlRequest)

        let (data, response) = try await send(urlRequest)
        let mime = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        return (data, mime)
    }

    internal func downloadViewToTempFile(
        filename: String,
        subfolder: String,
        type: String,
        suggestedExtension: String
    ) async throws -> URL {
        try await withAuthRetry {
            try await performDownloadViewToTempFile(
                filename: filename,
                subfolder: subfolder,
                type: type,
                suggestedExtension: suggestedExtension
            )
        }
    }

    private func performDownloadViewToTempFile(
        filename: String,
        subfolder: String,
        type: String,
        suggestedExtension: String
    ) async throws -> URL {
        let url = try viewURL(filename: filename, subfolder: subfolder, type: type)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        try await applyAuth(to: &urlRequest)

        let downloadedURL: URL
        let response: URLResponse
        do {
            (downloadedURL, response) = try await session.download(for: urlRequest)
        } catch {
            throw Self.translate(error)
        }
        // Unlike the delegate-based path, `download(for:)` hands the caller ownership of
        // the temp file, so any early return below must delete it or it leaks on disk.
        // Cleared to `false` only once the file has been moved to its destination.
        var shouldCleanUpDownload = true
        defer {
            if shouldCleanUpDownload {
                try? FileManager.default.removeItem(at: downloadedURL)
            }
        }
        // `download(for:)` streams the body to a temp file rather than into memory, so
        // it can't share `send`. Mirror its 400/422 error-body check by reading a bounded
        // prefix of the error payload back off disk — never the whole file, so a hostile
        // or proxy-injected multi-megabyte error page can't force an unbounded allocation.
        // This keeps the endpoint consistent with `performDownloadView`: a rejected video
        // download surfaces `.serverRejected` rather than a generic `.network` error.
        if let http = response as? HTTPURLResponse,
           http.statusCode == 400 || http.statusCode == 422 {
            let body = Self.readErrorBodyPrefix(at: downloadedURL)
            try Self.checkBody(body, status: http.statusCode)
        }
        try checkCloudAccess(response)
        try Self.checkStatus(response)

        let cachesDir: URL
        do {
            cachesDir = try FileManager.default.url(
                for: .cachesDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        } catch {
            throw ComfyError.unknown(underlying: error)
        }
        let safeExtension = Self.sanitizedExtension(suggestedExtension)
        let destination = cachesDir
            .appendingPathComponent("ComfySwiftSDK", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString).\(safeExtension)")
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: downloadedURL, to: destination)
        } catch {
            throw ComfyError.unknown(underlying: error)
        }
        // The temp file now lives at `destination`; don't let the defer delete it.
        shouldCleanUpDownload = false
        return destination
    }

    /// Upper bound on how much of a downloaded error body we read back off disk before
    /// handing it to `checkBody`. Real 400/422 error payloads are a few hundred bytes of
    /// JSON; capping the read keeps a malicious or proxy-injected oversized body from
    /// forcing an unbounded, blocking allocation on the download path.
    private static let maxErrorBodyBytes = 64 * 1024

    /// Reads at most `maxErrorBodyBytes` from a downloaded temp file so a 400/422 body can
    /// be inspected without loading an arbitrarily large payload into memory. A read
    /// failure yields empty data, and the caller falls back to status-based error mapping.
    private static func readErrorBodyPrefix(at url: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maxErrorBodyBytes)) ?? Data()
    }

    /// Normalizes a server-supplied file extension before it is interpolated into an on-disk
    /// cache path. The value is derived from the server's response (content type / filename), so
    /// a `/`, `\`, or `..` in it could shape the path outside the intended `UUID().<ext>` filename.
    /// Anything not matching `[a-z0-9]{1,10}` (slashes, dots, traversal, empty, overlong) collapses
    /// to `bin`, so a hostile or garbled extension can never escape the filename shape.
    static func sanitizedExtension(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let isSafe = lowered.range(of: #"^[a-z0-9]{1,10}$"#, options: .regularExpression) != nil
        return isSafe ? lowered : "bin"
    }

    static func patchLoadImageNodes(
        _ workflow: [String: Any],
        uploadedFilename: String
    ) -> [String: Any] {
        var patched = workflow
        for (nodeId, nodeValue) in workflow {
            guard var node = nodeValue as? [String: Any],
                  let classType = node["class_type"] as? String,
                  classType == "LoadImage",
                  var inputs = node["inputs"] as? [String: Any] else {
                continue
            }
            inputs["image"] = uploadedFilename
            node["inputs"] = inputs
            patched[nodeId] = node
        }
        return patched
    }

    /// Rewrites ONLY the given node's `inputs["image"]` to the uploaded name. Unlike
    /// `patchLoadImageNodes` this targets a single node by id regardless of its `class_type`
    /// (so `LoadImage` and `LoadImageMask` are both supported — the caller specified the node).
    ///
    /// This is an explicit-target API: the caller has already uploaded the image, so a silent
    /// no-op would submit the job with the wrong/original image and no error. A typo'd or stale
    /// `nodeId` (absent node, or a node with no `image` input such as a `KSampler`) therefore
    /// throws rather than dropping the binding or injecting a bogus `image` key. Guarding on the
    /// presence of an existing `image` input keeps both `LoadImage` and `LoadImageMask` valid
    /// targets while rejecting non-image nodes.
    static func patchLoadImageNode(
        _ workflow: [String: Any],
        nodeId: String,
        uploadedFilename: String
    ) throws -> [String: Any] {
        guard var node = workflow[nodeId] as? [String: Any],
              var inputs = node["inputs"] as? [String: Any] else {
            throw ComfyError.serverRejected(reason: .other("named_image_node_not_found"))
        }
        guard inputs["image"] != nil else {
            throw ComfyError.serverRejected(reason: .other("named_image_node_not_an_image_loader"))
        }
        var patched = workflow
        inputs["image"] = uploadedFilename
        node["inputs"] = inputs
        patched[nodeId] = node
        return patched
    }

    /// Maps a transport-layer failure onto the ``ComfyError`` taxonomy: cancellation,
    /// connectivity loss, and timeout each get their own case, and anything else is carried
    /// through as `.network`/`.unknown` with the original error attached.
    ///
    /// Already `internal` (no modifier); called by `RouterTransport` as well, which is why the
    /// Router surface reports the same `.offline`/`.timeout`/`.network`/`.cancelled` values the
    /// rest of the SDK does.
    internal static func translate(_ error: Error) -> ComfyError {
        if let comfyError = error as? ComfyError {
            return comfyError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .dataNotAllowed:
                return .offline
            case .timedOut:
                return .timeout
            default:
                return .network(underlying: urlError)
            }
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain,
           [ENOTCONN, ECONNRESET, ECONNABORTED, ENETDOWN, ENETUNREACH, ETIMEDOUT, EPIPE, EHOSTUNREACH]
               .contains(Int32(ns.code)) {
            SDKLog.transportPOSIXTranslated(code: Int32(ns.code))
            return .network(underlying: error)
        }
        SDKLog.transportUnknownFallback(errorType: String(describing: type(of: error)))
        return .unknown(underlying: error)
    }

    static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ComfyError.unknown(underlying: URLError(.badServerResponse))
        }
        switch http.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw ComfyError.authInvalid
        case 429:
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                .flatMap { TimeInterval($0) }
                .flatMap { $0 > 0 ? $0 : nil }
            throw ComfyError.rateLimited(retryAfter: retryAfter)
        case 402:
            // Payment Required. Without this branch a billing failure fell to
            // `default` and surfaced as a NETWORK error, so the user was told to
            // check their connection when the real problem was an empty balance.
            throw ComfyError.serverRejected(reason: .insufficientCredits)
        case 451:
            throw ComfyError.contentFiltered
        default:
            throw ComfyError.network(underlying: URLError(.badServerResponse))
        }
    }

    static func checkBody(_ data: Data, status: Int) throws {
        // 402 is included so a payment body ("add credits to your account") is
        // classified from its message rather than by status alone.
        guard status == 400 || status == 402 || status == 422 else { return }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let message: String
        if let flat = json["error"] as? String {
            message = flat
        } else if let nested = json["error"] as? [String: Any],
                  let inner = nested["message"] as? String {
            message = inner
        } else {
            message = (json["reason"] as? String)
                ?? (json["message"] as? String)
                ?? ""
        }

        guard !message.isEmpty else { return }

        let lower = message.lowercased()

        if lower.contains("content filter") || lower.contains("nsfw") || lower.contains("safety") {
            throw ComfyError.contentFiltered
        }

        if lower.contains("model") && (lower.contains("unavailable") || lower.contains("not found") || lower.contains("not available")) {
            throw ComfyError.serverRejected(reason: .modelUnavailable)
        }

        // Checked BEFORE the quota match: "Payment Required: Please add credits to
        // your account to use this node" contains none of quota/limit exceeded/
        // billing, so it used to fall all the way through to `.other` and render
        // as generic copy. Credits and quota also need different advice — top up
        // vs wait for the period to reset.
        if lower.contains("payment required")
            || lower.contains("add credits")
            || lower.contains("insufficient credit")
            || lower.contains("out of credit")
            || lower.contains("no credits") {
            throw ComfyError.serverRejected(reason: .insufficientCredits)
        }

        if lower.contains("quota") || lower.contains("limit exceeded") || lower.contains("billing") {
            throw ComfyError.serverRejected(reason: .quotaExceeded)
        }

        if lower.contains("workflow") || (lower.contains("prompt") && lower.contains("invalid")) {
            throw ComfyError.serverRejected(reason: .malformedWorkflow)
        }

        throw ComfyError.serverRejected(reason: .other(message))
    }
}

struct SubmitErrorBody: Error, CustomStringConvertible {
    /// The `error` / `message` / `reason` string the submit endpoint sent, capped at construction.
    /// Server-controlled: free to contain newlines, which `description` replaces rather than
    /// passes through.
    let message: String

    /// Upper bound, in Unicode scalars, on the string this type RETAINS — as opposed to the one
    /// it renders.
    ///
    /// Bounding only the rendering leaves the whole value alive for as long as a caller holds the
    /// thrown `ComfyError`, and the value is decoded out of a fully buffered response body with no
    /// size limit of its own, so a hostile host's multi-megabyte `error` field would sit in memory
    /// behind a 512-byte log line. The Router path already caps its stored `detail` at
    /// construction for the same reason; this matches that bound.
    static let messageMaxLength = 4096

    init(message: String) {
        let scalars = message.unicodeScalars
        self.message = scalars.count > Self.messageMaxLength
            ? String(String.UnicodeScalarView(scalars.prefix(Self.messageMaxLength)))
            : message
    }

    /// Belt and braces. `ComfyError.description` already bounds whatever it boxes, but this value
    /// is thrown as `ComfyError.unknown(underlying:)` and an `Error` can be reflected anywhere —
    /// a consumer's own `"\(error)"` on the unwrapped `underlying`, a crash reporter, `os_log`.
    /// Sanitizing at the type makes that safe wherever it happens rather than only at the one
    /// renderer that wraps it.
    var description: String {
        "SubmitErrorBody(message: \(LogSafeText.bounded(message)))"
    }
}
