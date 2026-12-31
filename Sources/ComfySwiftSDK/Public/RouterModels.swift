import Foundation

/// One finished Comfy Router model run.
///
/// Router forwards the partner model's own native JSON output unchanged, so there is no
/// Comfy-shaped envelope to unwrap: ``data`` is those bytes exactly as they arrived, and
/// ``output`` is the same document as a navigable value. Read whichever suits — they never
/// disagree, because ``output`` is parsed from ``data``.
///
/// ```swift
/// let result = try await client.models.run("bfl/flux-2-pro", input: ["prompt": "a cat"])
/// let url = result.output["images"][0]["url"].stringValue
/// ```
public struct RouterRunResult: Sendable {

    /// The model's native JSON output, byte-for-byte as Router returned it.
    ///
    /// Carried verbatim rather than re-encoded, so a caller that needs an exact copy — to
    /// cache it, hash it, or hand it to a decoder of its own — gets the server's bytes and not
    /// this SDK's round-trip of them. Populated even when the body was not JSON at all, in
    /// which case ``output`` is ``RouterJSON/null``.
    public let data: Data

    /// A read-only view of ``data``, for reading a field without declaring a `Decodable` type.
    ///
    /// Both subscripts answer ``RouterJSON/null`` on a miss, so a deep read never traps:
    /// `result.output["images"][0]["url"].stringValue` is `nil` — not a crash — on a response
    /// with no images.
    ///
    /// ``RouterJSON/null`` when the body was empty, was not JSON, or was nested too deeply for
    /// ``RouterJSON``; ``data`` still carries it.
    public let output: RouterJSON

    /// The `X-Comfy-Request-Id` of the call — the id to quote in a support request, and the
    /// same value written into the call's usage and audit events. `nil` when the response
    /// carried no such header.
    public let requestId: String?

    /// The `Idempotency-Key` this call was sent under, whether minted by the SDK or supplied
    /// by the caller.
    ///
    /// Worth persisting *before* awaiting the run on iOS: it is the only handle that collects
    /// a generation whose connection did not survive — see the discussion on
    /// ``RouterModels/run(_:input:idempotencyKey:timeout:)``.
    ///
    /// Always present on a result from ``RouterModels/run(_:input:idempotencyKey:timeout:)`` or
    /// ``RouterModels/subscribe(_:input:onQueueUpdate:timeout:idempotencyKey:)``, both of which
    /// make the submit themselves. `nil` only on a result collected through a
    /// ``RouterRequestHandle`` that ``RouterModels/handle(_:requestId:)`` rebuilt from ids
    /// alone: that handle never made a submit, so there is no key it could report — and an
    /// invented one would be worse than none, because the documented recovery flow is to
    /// *re-send* this value.
    public let idempotencyKey: String?

    /// Whether the response was served from this key's 24-hour record rather than by running
    /// the model again.
    ///
    /// A replay is **not billed a second time**. `false` on a first call and on every response
    /// Router produced by actually dispatching the provider.
    public let replayed: Bool

    /// Whether Router handed this run to its queue and the SDK polled for the output, rather than
    /// the output arriving on the run request itself. See `respondAsync` on
    /// ``RouterModels/run(_:input:idempotencyKey:timeout:)``.
    ///
    /// When `true`, ``requestId`` and ``replayed`` still describe the run request, not the fetch
    /// that collected the output. Always `false` on a result from
    /// ``RouterModels/subscribe(_:input:onQueueUpdate:timeout:idempotencyKey:)`` or a
    /// ``RouterRequestHandle``, where using the queue was the caller's own choice.
    public let handedOff: Bool

    /// Decodes ``data`` into a `Decodable` type of your own.
    ///
    /// - Parameters:
    ///   - type: The type to decode the model's output into.
    ///   - decoder: The decoder to use. Pass your own to configure key or date strategies;
    ///     the default is a stock `JSONDecoder`.
    /// - Throws: Whatever `decoder` throws — a `DecodingError` when the model's output does
    ///   not match `type`. Not translated into ``ComfyError``: the output shape is the partner
    ///   model's, so a mismatch is between the caller's type and the provider's document, and
    ///   `DecodingError`'s own diagnosis names the offending key.
    public func decode<T: Decodable>(
        _ type: T.Type,
        using decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        try decoder.decode(type, from: data)
    }
}

extension RouterRunResult: CustomStringConvertible, CustomDebugStringConvertible {

    /// A description that is safe to log.
    ///
    /// The same reasoning as ``RouterError``'s, on the path a caller is *more* likely to log:
    /// default reflection would print ``idempotencyKey`` in full — a key is scoped to the
    /// workspace rather than to the user, so anyone who can read the log can spend it — and,
    /// alongside it, the entire ``data`` blob, which for an image model is megabytes of base64
    /// in a log line.
    ///
    /// Both remain readable as properties; persisting the key is the documented way to collect
    /// a run later. They are only out of the default rendering, which is where they escape by
    /// accident rather than on purpose.
    public var description: String {
        var parts = ["RouterRunResult(bytes: \(data.count)"]
        if let requestId { parts.append("requestId: \(requestId)") }
        if replayed { parts.append("replayed") }
        if handedOff { parts.append("handedOff") }
        return parts.joined(separator: ", ") + ")"
    }

    public var debugDescription: String { description }
}

/// The Comfy Router surface of a ``ComfyCloudClient`` — reach it as `client.models`.
///
/// Router runs a partner model by its canonical `{provider}/{model}` ID over a single
/// synchronous request: the body is the model's own native JSON input, the response is its own
/// native JSON output, and nothing in between is re-enveloped by Comfy.
///
/// ```swift
/// let client = ComfyCloudClient(apiKey: key)
/// let result = try await client.models.run(
///     "bfl/flux-2-pro",
///     input: ["prompt": "a cat", "width": 1024]
/// )
/// print(result.output["images"][0]["url"].stringValue ?? "")
/// ```
///
/// This is a different surface from ``ComfyCloudClient/submit(_:)``, which queues a ComfyUI
/// workflow graph on Comfy Cloud and streams its lifecycle. They share a credential and
/// nothing else — different host, different contract, different failure taxonomy
/// (``ComfyError/router(_:)`` rather than ``ComfyError/serverRejected(reason:)``).
public struct RouterModels: Sendable {

    /// The default wall-clock bound on one ``run(_:input:idempotencyKey:timeout:)`` call:
    /// **660 seconds**.
    ///
    /// Deliberately longer than Router's own 10-minute server-side deadline. The extra minute
    /// is headroom: with a shorter client bound the SDK would give up *first*, turning the
    /// `504 deadline_exceeded` the server was about to send — which the collect loop handles —
    /// into a client-side timeout whose outcome is unknown.
    public static let defaultTimeout: TimeInterval = 660

    /// The default wall-clock bound on ONE queued-delivery round trip — a submit, a status
    /// read or a cancel: **60 seconds**.
    ///
    /// Those three calls and no others: ``submit(_:input:idempotencyKey:timeout:)``,
    /// ``RouterRequestHandle/status(timeout:)`` and ``RouterRequestHandle/cancel(timeout:)``.
    ///
    /// Much shorter than ``defaultTimeout``, because none of them waits on a model. Each is a
    /// single fast round trip to Router's own queue, and the long wait that used to be inside
    /// the request is now the caller's own polling. The calls that *do* wait for a model —
    /// ``subscribe(_:input:onQueueUpdate:timeout:idempotencyKey:)``,
    /// ``RouterRequestHandle/result(timeout:)`` and ``RouterRequestHandle/events(timeout:)``,
    /// each of which polls to completion before it collects — default to ``defaultTimeout``
    /// instead.
    public static let defaultRequestTimeout: TimeInterval = 60

    /// The default wall-clock bound on one discovery request — a ``schema(_:etag:timeout:)``
    /// read, or ONE page of a ``list(cursor:limit:timeout:)`` walk: **30 seconds**, as in the
    /// Python and TypeScript SDKs.
    public static let defaultDiscoveryTimeout: TimeInterval = 30

    /// The Router host the SDK posts to by default, `https://api.comfy.org`.
    ///
    /// Re-exported from the internal constant that
    /// `Scripts/contract/check_router_contract.py` pins to the vendored spec's `servers[0]`,
    /// so this value cannot drift from the contract without failing CI.
    public static let defaultBaseURL: URL = RouterConstants.defaultBaseURL

    /// The Router host this client's model runs are addressed to.
    ///
    /// ``defaultBaseURL`` unless the client was built with a `routerBaseURL:` override.
    public let baseURL: URL

    private let transport: RouterTransport

    internal init(baseURL: URL, transport: RouterTransport) {
        self.baseURL = baseURL
        self.transport = transport
    }

    /// Runs a Comfy Router model and returns its output.
    ///
    /// One `POST` is held open until the model answers, unless you opt in to `respondAsync` (see
    /// *Letting Router queue a long run* below). The call is made under an `Idempotency-Key`, which is what makes
    /// re-running it safe: **a key is charged at most once**, and a re-run under the same key
    /// is answered from that key's record (``RouterRunResult/replayed`` is then `true`) or,
    /// while the original generation is still in flight, collects that generation rather than
    /// starting a second one.
    ///
    /// The SDK re-sends under that key by itself for the two answers the contract says a
    /// re-send collects — a `409 concurrency_limit_exceeded` and a `504 deadline_exceeded` —
    /// each only when the response carried a `Retry-After` *and* what is left of `timeout`
    /// covers both that wait and a short budget for the re-send itself to answer in. Those are
    /// the only two the contract declares that header on. When the wait would fit but leave too
    /// little behind it, the ``ComfyError/router(_:)`` already in hand is thrown instead — it
    /// names the request id, the `Retry-After` and the key, and so tells you the generation is
    /// still collectable, which the bare ``ComfyError/timeout`` of a doomed re-send would not.
    /// It never re-sends after a transport failure or a client-side timeout: that outcome is
    /// unknown, and re-sending blind is a decision only the caller can make.
    ///
    /// ### Collecting after the app was suspended
    ///
    /// The SDK's session is a foreground default session, which iOS does not keep alive across
    /// suspension. A run that was in flight when the app suspended is not resumed for you.
    /// Persist the key **before** you await — pass your own `idempotencyKey:` so you have it up
    /// front — and on relaunch call `run` again with that same key to collect the generation.
    /// Wrapping the call in `beginBackgroundTask(expirationHandler:)` buys the OS grace period
    /// for short runs; it is not a substitute for persisting the key.
    ///
    /// **Reproduce the whole call, not just the key.** A key identifies a request, and the
    /// contract refuses a reused one when "the method, the path and query, or the body differ".
    /// `modelProvider`, `strictMode` and `fallbackProvider` are sent as query parameters, so
    /// they are part of that identity exactly as `input` is: a collect that re-sends the key
    /// without reproducing all three is a *different* request under the same key and is refused
    /// `409` with ``RouterErrorType/invalidInput``, with the key consumed and the possibly
    /// charged generation left uncollectable. Persist them alongside the key.
    ///
    /// ### Letting Router queue a long run
    ///
    /// With `respondAsync: true` the SDK sends `Prefer: respond-async`. Router may then hand the
    /// run to its queue instead of holding the connection, and this call polls until the output
    /// is ready and returns it as usual, with ``RouterRunResult/handedOff`` set. It is a request,
    /// not a guarantee: where Router does not queue the run, the answer arrives on the connection
    /// as it always has. The run is submitted once either way.
    ///
    /// **`timeout` still bounds the whole call, polling included** — unlike the Python SDK, which
    /// polls an opted-in run without a limit. Raise it for a model that can outlast
    /// ``defaultTimeout``. The queue is always read at least once, and downloading a finished
    /// output gets at least 60 seconds, so that leg can overrun `timeout`. If time runs out after
    /// the handoff, nothing is cancelled, and the error carries the handle to collect with later:
    ///
    /// ```swift
    /// do {
    ///     result = try await client.models.run(model, input: input, respondAsync: true)
    /// } catch ComfyError.unknown(let underlying as RouterRequestDetached) {
    ///     save(underlying.handle.requestId)   // underlying.handle.result() collects it
    /// }
    /// ```
    ///
    /// Re-running under the key of a run that was handed off collects that same run, whether or
    /// not the re-run opts in, so a call that did not opt in can also be answered from the queue.
    ///
    /// **The key, or the handle, finds the run; it does not guarantee the output is still there.**
    /// Router keeps a queued result for a limited time, and for a workspace with zero data
    /// retention removes it shortly after the first download. If the app is interrupted after
    /// that download but before it saved the output, a re-run under the key or
    /// ``RouterRequestHandle/result(timeout:)`` can throw ``ComfyError/router(_:)`` with
    /// ``RouterErrorType/resultExpired``. That is permanent, so save the output as soon as this
    /// call returns.
    ///
    /// - Parameters:
    ///   - model: The canonical model ID, exactly two `/`-separated segments —
    ///     `"bfl/flux-2-pro"`. The `{provider}/{model}/{variant}` form is not addressable on
    ///     this route; pass the two-segment ID the catalog lists.
    ///   - input: The model's own native JSON input. Must be JSON-serialisable — see
    ///     `JSONSerialization.isValidJSONObject(_:)`.
    ///   - modelProvider: An alternate provider to serve this model, sent as the
    ///     `model_provider` query parameter — `"fal"`, say. `nil` (the default) omits the
    ///     parameter entirely and is byte-for-byte the request this route has always made, which
    ///     serves the model on its own default provider. A value naming a real provider that
    ///     does not serve this model is refused ``ComfyError/router(_:)`` with
    ///     ``RouterErrorType/modelNotFound``; a value that is not a registered provider at all is
    ///     refused with ``RouterErrorType/invalidInput``. An empty string, or one longer than the
    ///     contract's 64-character provider maximum, is refused here before anything is sent —
    ///     `""` would otherwise buy a guaranteed `invalid_input` rather than the
    ///     default-provider behaviour it reads as.
    ///   - strictMode: How the body and the response are shaped when ``modelProvider`` selects
    ///     an alternate provider, sent as the `strict_mode` query parameter. `nil` (the default)
    ///     omits it and lets the server apply its own default, which is `false`. `false` has
    ///     Router translate between this model's native contract and the alternate provider's
    ///     real schema in both directions; `true` sends and returns the alternate provider's own
    ///     raw shape unchanged, so `input` must already be that provider's schema. Meaningful
    ///     only together with ``modelProvider``, and **not sent at all without it**: with no
    ///     alternate provider selected there is no translation to switch off, and a parameter
    ///     that does nothing would still change the request's identity under its
    ///     `Idempotency-Key` (see below).
    ///   - fallbackProvider: Whether Router retries this call against the model's other
    ///     registered provider when the first attempt fails for a reason attributable to Router
    ///     or to the provider tried — never to the request itself. Sent as the
    ///     `fallback_provider` query parameter, with or without ``modelProvider``: the retry is
    ///     defined against the model's other registered provider, so opting out of it is
    ///     meaningful on a default-provider run too. `nil` (the default) omits it and leaves
    ///     fallback on, as does any value other than `"false"`; pass `"false"` to opt out, so a
    ///     failure is refused rather than retried. Note that the match is on the exact literal
    ///     `"false"` — `"False"`, `"0"` and `"no"` all leave fallback ON. Bounded and rejected
    ///     empty on the same terms as ``modelProvider``.
    ///   - respondAsync: Whether Router may hand this run to its queue, which the SDK then polls
    ///     for you. `false` (the default) sends no `Prefer` header. See *Letting Router queue a
    ///     long run* above.
    ///   - idempotencyKey: The key to run under. Defaults to a freshly minted lowercase UUID,
    ///     minted once per call and reused across every internal re-send. Keys are scoped to
    ///     the **workspace** your credential carries, not to you, so supply one that is unique
    ///     across that whole workspace. A supplied key must be 1–255 printable ASCII
    ///     characters with no spaces — the shape a UUID already has — and is rejected before
    ///     anything is sent otherwise.
    ///   - timeout: Bound on the whole call, including any collect waits, any re-send after a
    ///     credential refresh, and any polling of a run Router queued: an attempt is given what
    ///     is *left* of it, not a fresh copy. Once Router has queued the run, the call can overrun
    ///     it and reports it differently: see *Letting Router queue a long run* above.
    ///     Measured on a monotonic clock, so a system clock adjustment mid-run neither extends
    ///     nor truncates it. It is a hard stop rather than an idle timeout — when it elapses
    ///     the in-flight request is cancelled and ``ComfyError/timeout`` is thrown, even if the
    ///     server is still answering, so a run that trickles bytes forever cannot outlive it.
    ///     The one thing it cannot pre-empt is an OAuth `tokenProvider` of your own that ignores
    ///     cancellation and never returns. It does end the wait for a token refresh, which carries
    ///     on for other callers. Must be between 1 second and 24 hours — a sub-second budget is
    ///     refused rather than spent on one request too short to answer in. Defaults to
    ///     ``defaultTimeout``.
    /// - Returns: A ``RouterRunResult`` carrying the model's output, the request id, the key
    ///   the call ran under, and whether the answer was replayed.
    /// - Throws: ``ComfyError``.
    ///   - ``ComfyError/router(_:)`` for every Router-level refusal; branch on
    ///     ``RouterError/errorType``.
    ///   - ``ComfyError/serverRejected(reason:)`` with `.other("invalid_model_id")` (or
    ///     `.other("invalid_model_id_variant_unsupported")` for a three-segment ID) when
    ///     `model` is malformed, `.other("invalid_idempotency_key")` when a supplied
    ///     `idempotencyKey` is outside the shape above,
    ///     `.other("invalid_model_provider")` / `.other("invalid_fallback_provider")` when the
    ///     matching parameter is empty or over the contract's 64-character provider maximum,
    ///     `.other("invalid_timeout")` when
    ///     `timeout` is not finite or falls outside 1 second…24 hours, and
    ///     `.other("invalid_router_base_url")` when the client's `routerBaseURL` is not an
    ///     `https` URL with a host, no userinfo, and no query or fragment — all thrown before
    ///     any request is sent.
    ///   - ``ComfyError/unknown(underlying:)`` when `input` is not JSON-serialisable, or wrapping
    ///     a ``RouterRequestDetached`` when, after Router queued the run, `timeout` elapsed, the
    ///     finished output could not be downloaded (a dropped connection or a `5xx`), or a new
    ///     sign-in, a token store error or an unusable token refresh response stopped the wait.
    ///   - ``ComfyError/authInvalid`` / ``ComfyError/authExpired`` when the credential is
    ///     refused (an OAuth client refreshes once and retries under the same key first).
    ///   - ``ComfyError/offline``, ``ComfyError/timeout``, ``ComfyError/network(underlying:)``
    ///     on transport failure, and ``ComfyError/cancelled`` when the calling task is
    ///     cancelled. For all four the run's outcome is **unknown** — it may have completed and
    ///     been charged — so collect it by calling again with the same `idempotencyKey:` rather
    ///     than treating it as a failure. That is true of the `timeout` above in particular:
    ///     hanging up on the socket is not a server-side cancel, and the generation the key names may keep running and be charged. That
    ///     recovery needs a key you supplied and kept: a defaulted key is minted inside this
    ///     call and is not carried on the thrown error, so there is nothing to re-send it
    ///     under. See *Collecting after the app was suspended*
    ///     above — pass your own `idempotencyKey:` for any run you intend to be recoverable.
    public func run(
        _ model: String,
        input: [String: Any],
        modelProvider: String? = nil,
        strictMode: Bool? = nil,
        fallbackProvider: String? = nil,
        respondAsync: Bool = false,
        idempotencyKey: String? = nil,
        timeout: TimeInterval = RouterModels.defaultTimeout
    ) async throws -> RouterRunResult {
        // Every one of these throws before anything is sent. The ones that do not depend on
        // the key run first, so a call that never reaches the wire does not burn a key from
        // the workspace keyspace on its way to being refused.
        let path = try RouterTransport.parseModelId(model)
        try RouterTransport.validateTimeout(timeout)
        let body = try RouterTransport.serializeInput(input)

        // Built here from the typed parameters and sent only for the ones the caller set: an
        // omitted parameter contributes no query item, so a call that names none posts to the
        // exact URL this route has always used. Built BEFORE the key for the reason above —
        // a `modelProvider` this SDK refuses should not have cost a key on its way out.
        let query = try RouterTransport.runQuery(
            modelProvider: modelProvider,
            strictMode: strictMode,
            fallbackProvider: fallbackProvider
        )

        // Resolved once, here, outside the collect loop — re-minting per attempt would make
        // every re-send a NEW logical call, which is exactly what the key exists to prevent.
        // A supplied key is checked here rather than at the wire, where an uncarriable one
        // becomes a blank header the server reads as "no key at all".
        let key = try RouterTransport.validatedIdempotencyKey(idempotencyKey)

        return try await transport.run(
            path: path,
            model: model,
            body: body,
            query: query,
            respondAsync: respondAsync,
            idempotencyKey: key,
            timeout: timeout
        )
    }

    // MARK: - Discovery

    /// The catalog of models Comfy Router currently serves.
    ///
    /// Iterate the result to walk the whole catalog, or call ``RouterModelList/page()`` on it for
    /// one page and its paging facts. This call itself sends nothing.
    ///
    /// ```swift
    /// for try await model in client.models.list() { print(model.id) }
    ///
    /// let page = try await client.models.list(limit: 50).page()
    /// ```
    ///
    /// - Parameters:
    ///   - cursor: Start from a page's ``RouterModelPage/nextCursor`` rather than the beginning.
    ///     An empty or over-long one is refused as `.other("invalid_cursor")`, not read as the
    ///     beginning.
    ///   - limit: The page size to ask for, sent only when set. The server defaults to 20 and
    ///     clamps anything above 100; ``RouterModelPage/limit`` is the size it served. This
    ///     changes how many requests a walk takes, never which models it yields.
    ///   - timeout: Bound on **each page request**, not on the whole walk. As with `run`, it
    ///     cannot pre-empt an OAuth `tokenProvider` of your own that never returns. Defaults to
    ///     ``defaultDiscoveryTimeout``; must be between 1 second and 24 hours.
    /// - Returns: A ``RouterModelList``. Iterating it, or calling ``RouterModelList/page()``,
    ///   throws ``ComfyError``: ``ComfyError/router(_:)`` for a Router refusal, the same
    ///   credential and transport cases `run` throws, and ``ComfyError/unknown(underlying:)``
    ///   when a page is not what the contract declares.
    public func list(
        cursor: String? = nil,
        limit: Int? = nil,
        timeout: TimeInterval = RouterModels.defaultDiscoveryTimeout
    ) -> RouterModelList {
        RouterModelList(transport: transport, cursor: cursor, limit: limit, timeout: timeout)
    }

    /// Reads one model's input and output schemas, as a standalone OpenAPI document.
    ///
    /// Pass the `ETag` stored from an earlier read as `etag:` to make this conditional. While the
    /// document is unchanged the server sends no body, and the result has
    /// ``RouterSchemaResult/isUnchanged`` set rather than being an error. The SDK keeps no cache;
    /// storing the document and its tag is up to you.
    ///
    /// - Parameters:
    ///   - model: The canonical `{provider}/{model}` model ID — same rules as `run`.
    ///   - etag: A ``RouterSchemaResult/etag`` or ``RouterCatalogModel/schemaEtag``, quotes
    ///     included. Pass it only if you still hold the document it names.
    ///   - timeout: Bound on the whole read. As with `run`, it cannot pre-empt an OAuth
    ///     `tokenProvider` of your own that never returns. Defaults to
    ///     ``defaultDiscoveryTimeout``; must be between 1 second and 24 hours.
    /// - Throws: ``ComfyError``. ``ComfyError/router(_:)`` for a Router refusal, with
    ///   ``RouterErrorType/modelNotFound`` for a model Router does not serve;
    ///   ``ComfyError/serverRejected(reason:)`` before anything is sent for a malformed model ID,
    ///   an out-of-range `timeout`, or — as `.other("invalid_etag")` — an `etag` that is not
    ///   exactly one quoted entity tag; and the same credential and transport cases `run` throws.
    public func schema(
        _ model: String,
        etag: String? = nil,
        timeout: TimeInterval = RouterModels.defaultDiscoveryTimeout
    ) async throws -> RouterSchemaResult {
        let path = try RouterTransport.parseModelId(model)
        return try await transport.modelSchema(path: path, etag: etag, timeout: timeout)
    }

    /// Prices a Comfy Router model call before running it, without running it.
    ///
    /// One `POST` of the same body ``run(_:input:idempotencyKey:timeout:)`` would send, to the
    /// model's `/estimate` route instead of its own: the body is validated against the model's
    /// input schema exactly as a default run validates it, and nothing is dispatched to a
    /// provider and nothing is charged either way.
    ///
    /// **This is a list-price estimate, not the final charge, and not a price lock.** It is
    /// priced at Comfy's standard list price — or, for a model billed the cost its vendor
    /// reports, from the vendor's own published price list — and ignores any contract or
    /// customer-specific rate: a workspace with negotiated pricing is quoted the list price and
    /// still charged its contract rate. It is priced at the rates in force at
    /// ``RouterCostEstimate/pricingAsOf``, and a run is charged at the rates in force when it is
    /// rated, which can differ. The settled charge in your workspace's usage and billing records
    /// is what you pay.
    ///
    /// Branch on ``RouterCostEstimate/source`` before reading a figure: only ``RouterCostEstimateSource/exact``
    /// and ``RouterCostEstimateSource/free`` carry ``RouterCostEstimate/amount``. **An absent
    /// `amount` never means "free"** — only ``RouterCostEstimateSource/free`` does, and it reads
    /// `amount` as `"0"` to say so explicitly.
    ///
    /// Reuses ``RouterCostEstimate``, the same type ``RouterRequestHandle/estimate`` carries, so
    /// a cost quote reads the same whether it came from a pre-run estimate or from a queued
    /// submit's acceptance. Unlike that one, this call's quote carries
    /// ``RouterCostEstimate/warnings`` when Router has non-blocking notes about how the body's
    /// inputs combine — the contract sets that array only on this route's own response.
    ///
    /// - Parameters:
    ///   - model: The canonical model ID, exactly two `/`-separated segments — same rules as
    ///     `run`.
    ///   - input: The model's own native JSON input, identical to the body `run` would send.
    ///     Must be JSON-serialisable.
    ///   - modelProvider: An alternate provider to price this call on instead of the model's
    ///     default, sent as the `model_provider` query parameter — same rules as `run`'s. `nil`
    ///     (the default) prices the model's own default provider.
    ///   - timeout: Bound on the whole call. Reserves no `Idempotency-Key`, dispatches nothing
    ///     and charges nothing, so a `429` or a `503` naming `Retry-After` is retried exactly as
    ///     a discovery read's is, within this budget. Defaults to ``defaultRequestTimeout``; must
    ///     be between 1 second and 24 hours.
    /// - Returns: The ``RouterCostEstimate`` quote.
    /// - Throws: ``ComfyError``.
    ///   - ``ComfyError/router(_:)`` for every Router refusal; branch on
    ///     ``RouterError/errorType``. ``RouterErrorType/notEnabled`` means either estimates are
    ///     switched off for this deployment or the model cannot run yet — read `detail` to tell
    ///     the two apart. A body the model's schema rejects is
    ///     ``RouterError/validationErrors`` on a `422`, the same shape `run` reports there.
    ///   - ``ComfyError/serverRejected(reason:)`` before anything is sent for a malformed model
    ///     ID, an out-of-range `timeout`, or an empty or over-long `modelProvider`.
    ///   - ``ComfyError/unknown(underlying:)`` when `input` is not JSON-serialisable, or when the
    ///     `200` body is not a quote this SDK can read, or quotes a different model.
    ///   - The same credential (``ComfyError/authInvalid`` / ``ComfyError/authExpired``) and
    ///     transport (``ComfyError/offline``, ``ComfyError/timeout``,
    ///     ``ComfyError/network(underlying:)``, ``ComfyError/cancelled``) cases `run` throws.
    public func estimate(
        _ model: String,
        input: [String: Any],
        modelProvider: String? = nil,
        timeout: TimeInterval = RouterModels.defaultRequestTimeout
    ) async throws -> RouterCostEstimate {
        let path = try RouterTransport.parseModelId(model)
        try RouterTransport.validateTimeout(timeout)
        let body = try RouterTransport.serializeInput(input)
        let query = try RouterTransport.estimateQuery(modelProvider: modelProvider)

        return try await transport.estimateModelCost(
            path: path, body: body, query: query, timeout: timeout
        )
    }

    // MARK: - Queued delivery

    /// Submits a Comfy Router model run to the queue and returns immediately with a handle.
    ///
    /// The queued counterpart to ``run(_:input:idempotencyKey:timeout:)``. One `POST` enqueues
    /// the run and answers with its id; nothing here waits for the model. Watch the returned
    /// ``RouterRequestHandle`` — ``RouterRequestHandle/events(timeout:)`` for progress,
    /// ``RouterRequestHandle/result(timeout:)`` for the output — or persist
    /// ``RouterRequestHandle/requestId`` and rebuild the handle later with
    /// ``handle(_:requestId:)``. For submit-poll-collect in one call, use
    /// ``subscribe(_:input:onQueueUpdate:timeout:idempotencyKey:)``.
    ///
    /// Queued delivery is gated **server-side**: outside the preview, Router answers `403
    /// not_enabled` and this throws ``ComfyError/router(_:)`` with
    /// ``RouterErrorType/notEnabled``. There is no client-side flag to set.
    ///
    /// ### The id is the recoverable thing here, not the key
    ///
    /// On the run route the `Idempotency-Key` is what collects a generation whose connection did
    /// not survive. On the queue route the *request id* is: it is server-assigned, it outlives
    /// the connection by construction, and ``handle(_:requestId:)`` rebuilds a working handle
    /// from it with no request made. Persist it as soon as `submit` returns — on iOS,
    /// before doing anything that could suspend the app.
    ///
    /// - Parameters:
    ///   - model: The canonical `{provider}/{model}` model ID — same rules as `run`.
    ///   - input: The model's own native JSON input. Must be JSON-serialisable.
    ///   - idempotencyKey: The key this submit is sent under. Defaults to a **freshly minted**
    ///     lowercase UUID — one per `submit` call, reused by every re-send inside that call, so
    ///     a `409 concurrency_limit_exceeded` collects the enqueue already in flight rather than
    ///     queueing a second run. Supply your own to make the submit itself replayable.
    ///   - timeout: Bound on this one enqueue call. Defaults to ``defaultRequestTimeout``, which
    ///     is deliberately short: this call does not wait for the model.
    /// - Returns: A ``RouterRequestHandle`` for the queued request, carrying Router's cost quote
    ///   as ``RouterRequestHandle/estimate`` when the server sent one.
    /// - Throws: ``ComfyError``, with the same pre-flight rejections `run` makes — a malformed
    ///   model ID, an uncarriable `idempotencyKey`, an out-of-range `timeout`, a bad
    ///   `routerBaseURL` — all thrown before anything is sent.
    public func submit(
        _ model: String,
        input: [String: Any],
        idempotencyKey: String? = nil,
        timeout: TimeInterval = RouterModels.defaultRequestTimeout
    ) async throws -> RouterRequestHandle {
        let path = try RouterTransport.parseModelId(model)
        try RouterTransport.validateTimeout(timeout)
        let body = try RouterTransport.serializeInput(input)
        let key = try RouterTransport.validatedIdempotencyKey(idempotencyKey)

        let acknowledgement = try await transport.submitRequest(
            path: path,
            body: body,
            idempotencyKey: key,
            deadline: ContinuousClock.now.advanced(by: .seconds(timeout))
        )

        return RouterRequestHandle(
            requestId: acknowledgement.requestId,
            model: model,
            queuePosition: acknowledgement.queuePosition,
            idempotencyKey: key,
            estimate: acknowledgement.estimate,
            path: path,
            encodedRequestId: acknowledgement.encodedRequestId,
            transport: transport
        )
    }

    /// Submits a queued request and returns its output. A timeout throws
    /// ``ComfyError/timeout``. Use `subscribeDetaching` to keep the request handle.
    /// If a poll or the result fetch gets a `401` after a new sign-in, or the stored token cannot be
    /// read, or a token refresh gets an unusable response, the request is left running and a
    /// ``RouterRequestDetached`` with its handle is thrown, wrapped in `ComfyError.unknown`.
    public func subscribe(
        _ model: String,
        input: [String: Any],
        onQueueUpdate: (@Sendable (RouterRequestStatus) -> Void)? = nil,
        timeout: TimeInterval = RouterModels.defaultTimeout,
        idempotencyKey: String? = nil
    ) async throws -> RouterRunResult {
        let outcome = try await subscribeRequest(
            model, input: input, onQueueUpdate: onQueueUpdate, timeout: timeout,
            idempotencyKey: idempotencyKey, detachesOnTimeout: false
        )
        guard case .completed(let result) = outcome else { throw ComfyError.timeout }
        return result
    }

    /// Submits and waits for a queued generation. Save the detached handle if Router
    /// refuses cancellation after dispatch. Use ``submit(_:input:idempotencyKey:timeout:)``
    /// when you need to persist the handle before waiting.
    ///
    /// Polling is **poll-authoritative** and adaptively backed off: the status route decides
    /// when the request is done, the pause between polls starts short and lengthens, and a
    /// server `Retry-After` beats that schedule outright — capped at
    /// ``RouterRequestHandle/maximumRetryAfter`` before it is slept on.
    ///
    /// ### A lost poll is retried, not fatal
    ///
    /// A status poll the SDK could not get an answer to — a dropped connection, a radio that was
    /// off, a `5xx` — is swallowed and retried on the next tick rather than ending the call: the
    /// status route is an unkeyed `GET` that dispatches nothing and charges nothing, so asking
    /// again is free. The retries draw on the same `timeout`; none of them lengthens it. A
    /// `401`/`403` and a `4xx` — a `404 request_not_found` above all — end the call at once,
    /// because asking again would only repeat them.
    ///
    /// When the wait expires, the SDK sends one cancellation request. A verified
    /// terminal reply allows a result fetch within the remaining cleanup budget.
    /// If collection fails, or the request is still running or cancellation was
    /// accepted, the SDK returns the original handle. A cancellation failure wraps
    /// ``RouterRequestDetached`` with the original handle in `ComfyError.unknown`.
    /// Cancelling the calling task still attempts cancellation and throws
    /// ``ComfyError/cancelled``. If a poll or the result fetch gets a `401` after a new sign-in,
    /// or the stored token cannot be read, or a token refresh gets an unusable response, the
    /// request is left running and the SDK returns the original handle. A poll sent after a
    /// new sign-in just uses it, so don't rely on this to detect one. If polls were failing when
    /// time ran out, the SDK throws the last poll failure.
    ///
    /// - Parameters:
    ///   - model: The canonical `{provider}/{model}` model ID.
    ///   - input: The model's own native JSON input.
    ///   - onQueueUpdate: Called with the submit acknowledgement and then with each change in
    ///     the request's observed state or queue position — the Swift spelling of the Python
    ///     SDK's `on_queue_update` and the TypeScript SDK's `onQueueUpdate`. Consecutive
    ///     identical observations are collapsed, so this does not fire once per poll. Called
    ///     from the SDK's own task while it holds the poll loop; keep it cheap and do not block
    ///     in it.
    ///   - timeout: Wall-clock bound on the **whole** wait — the submit, the poll requests, their
    ///     re-sends and the pauses between them. Not an idle timeout, and measured on a monotonic
    ///     clock. Defaults to ``defaultTimeout``. **The result fetch is floored at 60 seconds and
    ///     can overrun this**, deliberately: that leg downloads the provider's payload rather
    ///     than waiting on it, and a one-second budget would report a timeout — and fire a cancel
    ///     at an already-finished request — for a generation that completed and was billed.
    ///   - idempotencyKey: The key the submit is sent under. Defaults to a freshly minted
    ///     lowercase UUID.
    /// - Returns: The model's output or a detached request handle.
    /// - Throws: ``ComfyError``. ``ComfyError/router(_:)`` carries the reported bucket when the
    ///   request completed with a failure — including a cancellation that took effect, which the
    ///   contract reports as a completion like any other — and also when the budget ran out
    ///   while the status polls themselves were being refused, in which case the last refusal is
    ///   what is thrown rather than ``ComfyError/timeout``.
    public func subscribeDetaching(
        _ model: String,
        input: [String: Any],
        onQueueUpdate: (@Sendable (RouterRequestStatus) -> Void)? = nil,
        timeout: TimeInterval = RouterModels.defaultTimeout,
        idempotencyKey: String? = nil
    ) async throws -> RouterSubscriptionOutcome {
        try await subscribeRequest(
            model, input: input, onQueueUpdate: onQueueUpdate, timeout: timeout,
            idempotencyKey: idempotencyKey, detachesOnTimeout: true
        )
    }

    private func subscribeRequest(
        _ model: String,
        input: [String: Any],
        onQueueUpdate: (@Sendable (RouterRequestStatus) -> Void)?,
        timeout: TimeInterval,
        idempotencyKey: String?,
        detachesOnTimeout: Bool
    ) async throws -> RouterSubscriptionOutcome {
        let path = try RouterTransport.parseModelId(model)
        try RouterTransport.validateTimeout(timeout)
        let body = try RouterTransport.serializeInput(input)
        let key = try RouterTransport.validatedIdempotencyKey(idempotencyKey)

        return try await transport.subscribe(
            path: path,
            model: model,
            body: body,
            idempotencyKey: key,
            timeout: timeout,
            onQueueUpdate: onQueueUpdate,
            detachesOnTimeout: detachesOnTimeout
        )
    }

    /// Rebuilds a handle for a request that is already queued. **No request is made.**
    ///
    /// The relaunch path: persist ``RouterRequestHandle/requestId`` alongside the model ID when
    /// you submit, and this reconstructs a working handle from the two — on a new client, in a
    /// new process, hours later — without a round trip.
    ///
    /// Both ids are validated locally, so a handle either addresses a well-formed route or
    /// throws here rather than composing a request from whatever was in your database.
    ///
    /// - Parameters:
    ///   - model: The canonical `{provider}/{model}` model ID the request was submitted against.
    ///   - requestId: The server's request id. Must be one printable path segment of at most 256
    ///     characters.
    /// - Returns: A ``RouterRequestHandle``. Its ``RouterRequestHandle/idempotencyKey``,
    ///   ``RouterRequestHandle/queuePosition`` and ``RouterRequestHandle/estimate`` are `nil` —
    ///   none is knowable without the submit that produced them;
    ///   ``RouterRequestHandle/status()`` reads the current position.
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` — `"invalid_model_id"` for a malformed model ID,
    ///   `"invalid_request_id"` for a request id that is not one printable path segment.
    public func handle(_ model: String, requestId: String) throws -> RouterRequestHandle {
        let path = try RouterTransport.parseModelId(model)
        let encodedRequestId = try RouterTransport.validatedRequestId(requestId)

        return RouterRequestHandle(
            requestId: requestId,
            model: model,
            queuePosition: nil,
            idempotencyKey: nil,
            estimate: nil,
            path: path,
            encodedRequestId: encodedRequestId,
            transport: transport
        )
    }
}
