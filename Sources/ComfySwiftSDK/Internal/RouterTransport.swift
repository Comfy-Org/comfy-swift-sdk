import Foundation

/// The transport behind ``RouterModels/run(_:input:idempotencyKey:timeout:)``.
///
/// Comfy Router's model-run route is *synchronous*: one `POST` holds open until the partner
/// model answers, and the only thing that makes that safe to retry is the `Idempotency-Key`.
/// So this type is a one-request-plus-collect-loop, not a poller — the loop re-sends the
/// **same bytes under the same key** for the two status/bucket pairings the contract says a
/// re-send collects (`409 concurrency_limit_exceeded` and `504 deadline_exceeded`, the only
/// two it declares `Retry-After` on), plus a `429` that some intermediary chose to give the
/// header, and throws for everything else.
///
/// The one answer that does end in polling is a `202` handing the run to Router's queue. The
/// loop returns it, and `RouterRunHandoff.swift` follows it with the queue's own reads.
///
/// Credential injection, the proactive OAuth refresh, the refresh-on-401 retry, and the
/// transport-error taxonomy are all borrowed from ``Transport`` rather than reimplemented —
/// see `applyAuth(to:)`, `withAuthRetry(scope:perform:)` and `translate(_:)` there. A second copy
/// of any of them is how the Router surface would start authenticating differently from the
/// rest of the SDK.
internal actor RouterTransport {

    /// The characters that may appear unescaped in ONE path segment: `urlPathAllowed` less
    /// the separator itself.
    ///
    /// `urlPathAllowed` permits `/`, because it describes a whole path rather than a segment.
    /// Leaving it in would let a model ID that survived validation still re-shape the route —
    /// the reason each segment is encoded individually and then joined, rather than the ID
    /// being encoded whole.
    internal static let pathSegmentAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return allowed
    }()

    // `internal` rather than `private` so the queued-delivery routes in
    // `RouterQueueTransport.swift` reach the SAME session, host and credential handling this
    // file's run route uses. The alternative — a second transport type — is what would let the
    // two Router surfaces drift apart on auth, base URL or redirects.
    internal let session: URLSession

    /// ``session`` without its `URLCache`, for the discovery reads. A request's cache policy
    /// only stops the cache being read; the response would still be written to it.
    internal private(set) lazy var uncachedSession: URLSession = {
        let configuration = session.configuration
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    internal let baseURL: URL
    internal let transport: Transport

    /// ``defaultMaximumAttempts`` in production. An injection point purely so the cap is
    /// testable: the contract's `Retry-After` minimum is 1 second, so exercising the real 32
    /// would cost 32 seconds of sleeping in the suite.
    internal let maximumAttempts: Int

    /// Awaited between recording a handoff and returning it, so a test can let the deadline win
    /// there. `nil` in production.
    private let handoffRecognized: (@Sendable () async -> Void)?

    /// Refuses every redirect on the run route. Stateless, so one shared instance serves every
    /// attempt.
    internal static let redirectRefusal = RouterRedirectRefusal()

    /// The budget an attempt must have for it to be worth making at all.
    ///
    /// Enforced at exactly two points, and it is worth being precise about which:
    ///
    /// - ``validateTimeout(_:)`` holds the caller's whole-call budget to it, so a `run` never
    ///   *begins* with less than this.
    /// - The collect fit check requires the `Retry-After` wait **plus** this to fit in what is
    ///   left, so a re-send is never *scheduled* into less than this. Falling that check throws
    ///   the ``RouterError`` in hand — a `.deadlineExceeded` naming the key and the request id
    ///   is strictly more useful than the `.timeout` a doomed re-send produces.
    ///
    /// The two mid-loop guards deliberately test `> 0` rather than this floor. They cannot test
    /// the floor: the first sample of `remaining` is always *fractionally below* `timeout`, so
    /// a `>= minimumAttemptBudget` guard would reject `timeout: 1` — the documented minimum —
    /// on every call. What is left uncovered is narrow: an `applyAuth` refresh slow enough to
    /// consume most of a budget that started at or near the floor. Bounding an attempt already
    /// in flight is a different mechanism than a floor: that is
    /// ``withWallClockDeadline(_:operation:)``'s job rather than this one's.
    ///
    /// **One second, deliberately, and not larger.** The value trades against the headroom
    /// ``RouterModels/defaultTimeout`` exists to provide: 660 s is a minute above Router's own
    /// ~600 s hold *precisely* so a `504 deadline_exceeded` arriving at the server's deadline
    /// can still be collected inside the remaining ~60 s. Every second of floor is a second
    /// off the largest `Retry-After` that headroom can absorb, so a 5 s floor would make a
    /// `Retry-After` above ~55 terminal — the exact case the extra minute was chosen for. One
    /// second keeps ~59 s of that usable while still refusing the sub-second re-sends this
    /// floor exists to stop, and it is the contract's own granularity: the vendored spec
    /// declares a `Retry-After` minimum of 1, so a shorter unit has no meaning here.
    internal static let minimumAttemptBudget: TimeInterval = 1

    /// Upper bound on the caller's `timeout`.
    ///
    /// Generous — a day is orders of magnitude past any model run this route serves — and
    /// present for a mechanical reason rather than a policy one: the deadline is a
    /// `ContinuousClock.Instant`, and `Duration.seconds(_:)` **traps** on a `Double` large
    /// enough to overflow its internal representation, where `Date.addingTimeInterval` merely
    /// saturated. Bounding the input is what makes the clock swap safe.
    private static let maximumTimeout: TimeInterval = 86_400

    /// Upper bound on how many times one `run` may send.
    ///
    /// The deadline bounds the call in *time*; nothing bounded it in *requests*. The contract's
    /// `Retry-After` minimum is 1 second, so a host that answers `409 concurrency_limit_exceeded`
    /// with `Retry-After: 1` could drive hundreds of full POSTs inside one default 660 s budget,
    /// each re-uploading the caller's entire `input` — megabytes per attempt for an
    /// image-to-image model, on a connection that may be metered.
    ///
    /// 32 is far above any legitimate collect sequence: a conforming server that wants a longer
    /// wait says so in `Retry-After` rather than asking repeatedly, so only a server
    /// under-reporting its own delay reaches this. Hitting the cap is not data loss — the
    /// ``RouterError`` in hand is thrown, and it names the key, so the generation stays
    /// collectable by re-running under it.
    internal static let defaultMaximumAttempts = 32

    /// - Parameters:
    ///   - session: The client's own `URLSession` — already carrying `X-Comfy-Client`, and
    ///     `Comfy-Usage-Source` when set, from ``ComfySDKInfo/sessionConfiguration(identity:usageSource:)``.
    ///   - baseURL: The Router host. ``RouterConstants/defaultBaseURL`` in production; a
    ///     redirect for tests and staging.
    ///   - transport: The client's ``Transport``, used purely for its credential handling.
    internal init(
        session: URLSession,
        baseURL: URL,
        transport: Transport,
        maximumAttempts: Int = RouterTransport.defaultMaximumAttempts,
        handoffRecognized: (@Sendable () async -> Void)? = nil
    ) {
        self.session = session
        self.baseURL = baseURL
        self.transport = transport
        self.maximumAttempts = maximumAttempts
        self.handoffRecognized = handoffRecognized
    }

    // MARK: - Model ID

    /// The two path segments of a canonical `{provider}/{model}` Router model ID, each
    /// percent-encoded and ready to interpolate into the run route.
    internal struct ModelPath: Sendable {
        let provider: String
        let model: String
    }

    /// Stable machine identifier reported for every malformed model ID.
    internal static let invalidModelIdReason = "invalid_model_id"

    /// Stable machine identifier for the one malformed shape that has a specific remedy: a
    /// three-segment ID.
    ///
    /// It is prefixed with ``invalidModelIdReason`` so a caller branching on the general
    /// identifier with `hasPrefix` still matches, while a caller that wants to tell the user
    /// *which* form failed can distinguish it.
    internal static let invalidModelIdVariantReason = "invalid_model_id_variant_unsupported"

    /// Stable machine identifier for a caller-supplied `Idempotency-Key` the contract cannot
    /// carry — empty, longer than the declared 255, or holding a character an HTTP header
    /// field value may not.
    internal static let invalidIdempotencyKeyReason = "invalid_idempotency_key"

    /// Stable machine identifier for a `timeout` this SDK will not run under: not finite, below
    /// ``minimumAttemptBudget``, or above ``maximumTimeout``.
    internal static let invalidTimeoutReason = "invalid_timeout"

    /// Stable machine identifier for a Router base URL this SDK will not post a credential to.
    internal static let invalidBaseURLReason = "invalid_router_base_url"

    /// Stable machine identifier for a `modelProvider` this SDK will not send — empty, or longer
    /// than the contract's provider maximum.
    internal static let invalidModelProviderReason = "invalid_model_provider"

    /// Stable machine identifier for a `fallbackProvider` this SDK will not send — empty, or
    /// longer than the contract's provider maximum.
    internal static let invalidFallbackProviderReason = "invalid_fallback_provider"

    /// The contract's maximum for a provider name (`RouterProviderSegment.maxLength`), applied to
    /// the two provider-valued query parameters for the same reason ``parseModelId(_:)`` applies
    /// it to the path segment.
    internal static let maximumProviderLength = 64

    /// Splits and encodes a canonical Router model ID, or throws before any request is built.
    ///
    /// The rules mirror the TypeScript SDK's `parseModelId`, and they are validated here —
    /// client-side, ahead of the network — because every one of these shapes would otherwise
    /// reach the wire as a *different route* rather than as a rejected model: a missing
    /// segment posts to the catalog route, a `..` segment walks up out of `/v2/models/`, and
    /// a raw `/` inside a segment invents a path the contract does not declare. A `404` is
    /// the best case; a silent success against the wrong route is the worst.
    ///
    /// ### Structure is enforced here; charset is left to the server
    ///
    /// The contract declares the two segments as `^[a-z0-9]+([._-][a-z0-9]+)*$` with maxima of
    /// 64 and 128. The **lengths** are enforced below. The **charset** deliberately is not, and
    /// the asymmetry is the point:
    ///
    /// - A structural violation (wrong segment count, a `/`, a `..`, an unbounded segment)
    ///   changes *which route is addressed*, or sends a request nobody meant to send. That is
    ///   the SDK's problem and is caught here.
    /// - A charset violation addresses the right route with a model the catalog does not list.
    ///   The server answers `404 model_not_found` with a `suggestions` list — a better error
    ///   than this function can produce, because it knows the catalog and this does not.
    ///
    /// Enforcing the pattern here would also make the per-segment percent-encoding below
    /// unreachable — nothing in that charset needs escaping — retiring a defence that exists
    /// precisely for the case where these rules are wrong. And it would put this SDK out of
    /// step with the TypeScript SDK's `parseModelId`, which these rules mirror; the two should
    /// accept the same IDs, and changing that is a cross-SDK decision rather than a local one.
    ///
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` — ``invalidModelIdVariantReason`` for the
    ///   three-segment `{provider}/{model}/{variant}` form, ``invalidModelIdReason``
    ///   otherwise.
    internal static func parseModelId(_ modelId: String) throws -> ModelPath {
        switch checkedModelId(modelId) {
        case .success(let path):
            return path
        case .failure(let rejection):
            SDKLog.routerRejectedBeforeSend(reason: rejection.reason)
            throw ComfyError.serverRejected(reason: .other(rejection.reason))
        }
    }

    internal struct ModelIdRejection: Error {
        let reason: String
        static let malformed = ModelIdRejection(reason: invalidModelIdReason)
        static let variant = ModelIdRejection(reason: invalidModelIdVariantReason)
    }

    /// ``parseModelId(_:)`` without its log line, which reports a call refused before sending
    /// and so would be wrong for an ID the server sent.
    internal static func checkedModelId(_ modelId: String) -> Result<ModelPath, ModelIdRejection> {
        let segments = modelId.components(separatedBy: "/")

        // The `{provider}/{model}[/{variant}]` form appears in the vendored spec's prose, but
        // the run route declares exactly two path parameters and `RouterModelId`'s pattern is
        // two segments joined by a single `/` — so a variant is not addressable here at all,
        // and the catalog can never hand one out. Named separately because "use
        // {provider}/{model}" is a remedy the caller can act on, which a bare
        // `invalid_model_id` is not. Matched on exactly three segments, because that remedy is
        // what the identifier promises: `a/b/c/d` is not a variant of anything, and the general
        // `invalid_model_id` is the accurate answer for it. Guarded on every segment being
        // non-empty so that `a//b` reports as the malformed ID it is rather than as a variant.
        if segments.count == 3, !segments.contains(where: \.isEmpty) {
            return .failure(.variant)
        }

        guard segments.count == 2 else { return .failure(.malformed) }

        // The contract's declared maxima for the two path parameters. Enforced client-side
        // because an unbounded segment is the one malformed shape with a cost beyond a wasted
        // round trip: it reaches the wire with the credential attached, and a megabyte of
        // "model ID" is a request nobody meant to send.
        //
        // The contract ALSO declares a charset (`^[a-z0-9]+([._-][a-z0-9]+)*$`), which is
        // deliberately not enforced here — see the note on this function.
        let maxLengths = [64, 128]

        var encoded: [String] = []
        encoded.reserveCapacity(2)
        for (segment, maxLength) in zip(segments, maxLengths) {
            // `.` and `..` are refused rather than encoded: `%2E%2E` is not a traversal, but
            // it is also not a model, and passing it through would turn a caller's typo into
            // a `404` from a route it never meant to address.
            guard !segment.isEmpty, segment != ".", segment != ".." else { return .failure(.malformed) }
            guard segment.unicodeScalars.count <= maxLength else { return .failure(.malformed) }
            guard let escaped = segment.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed),
                  !escaped.isEmpty else { return .failure(.malformed) }
            encoded.append(escaped)
        }

        return .success(ModelPath(provider: encoded[0], model: encoded[1]))
    }

    /// Whether `value` holds a `NaN` or an infinity anywhere inside it.
    ///
    /// **Redundant today, and deliberately kept.** A review round raised that Darwin's
    /// `isValidJSONObject` is "widely reported" to admit non-finite `Double`s despite its
    /// documented "numbers are not NaN or infinity" rule, which would matter enormously: the
    /// `data(withJSONObject:)` below answers one with `NSInvalidArgumentException`, an
    /// Objective-C exception that is not a Swift `Error` and so terminates the caller's process
    /// instead of throwing. Measured rather than assumed, that report does **not** hold on the
    /// platforms this package targets — `isValidJSONObject(["cfg": Double.nan])` returns
    /// `false`, nested cases included — so the guard above already covers it and nothing
    /// crashes.
    ///
    /// It stays because the consequence is process termination rather than a failed call, the
    /// check is a linear walk over an input that is about to be serialised anyway, and the
    /// property then holds by this SDK's own construction rather than by a Foundation
    /// behaviour that is undocumented in this direction and differs between corelibs and
    /// Darwin. The hazard is a shape callers reach by accident — `run(input: ["strength": a / b])`
    /// with `b == 0`.
    ///
    /// `Bool` is not reachable through the `Double`/`Float` cases (Swift does not bridge it to
    /// them), and an `NSNumber` wrapping a bool or an integer answers `doubleValue` finitely,
    /// so neither is misreported.
    private static func containsNonFiniteNumber(_ value: Any) -> Bool {
        switch value {
        case let double as Double: return !double.isFinite
        case let float as Float: return !float.isFinite
        case let number as NSNumber: return !number.doubleValue.isFinite
        case let array as [Any]: return array.contains(where: containsNonFiniteNumber)
        case let object as [String: Any]: return object.values.contains(where: containsNonFiniteNumber)
        default: return false
        }
    }

    // MARK: - Idempotency key

    /// The upper bound the vendored spec declares on `Idempotency-Key`.
    private static let idempotencyKeyMaxLength = 255

    /// The key this call runs under: the caller's, once it is known to be carriable, or a
    /// freshly minted lowercase UUID.
    ///
    /// A supplied key is validated here — client-side, ahead of the network — for the same
    /// reason the model ID is: every rejected shape would otherwise reach the wire as
    /// something other than what the caller meant. An empty or whitespace-only key sends a
    /// BLANK header, which a server reads as no key at all, so the at-most-once billing
    /// guarantee the caller asked for quietly does not apply while
    /// ``RouterRunResult/idempotencyKey`` still reports the value they passed. A key holding
    /// CR or LF is a header-injection shape, and one past the declared 255 is outside the
    /// contract. None of these is worth a round trip to discover.
    ///
    /// The character rule is printable ASCII (`0x21...0x7E`), the header-token shape the
    /// contract's own UUID example sits inside. It subsumes the blank case — space is `0x20`
    /// — and rejects control characters and non-ASCII along with it.
    ///
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` with ``invalidIdempotencyKeyReason``.
    internal static func validatedIdempotencyKey(_ supplied: String?) throws -> String {
        guard let supplied else { return UUID().uuidString.lowercased() }

        let scalars = supplied.unicodeScalars
        guard !scalars.isEmpty,
              scalars.count <= idempotencyKeyMaxLength,
              scalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else {
            SDKLog.routerRejectedBeforeSend(reason: invalidIdempotencyKeyReason)
            throw ComfyError.serverRejected(reason: .other(invalidIdempotencyKeyReason))
        }
        return supplied
    }

    // MARK: - Timeout

    /// Refuses a `timeout` that cannot bound the call, or that bounds it too tightly to use.
    ///
    /// Three rejections, for three different reasons:
    ///
    /// - **Not finite.** NaN and infinity are not budgets, and `Duration.seconds(_:)` traps on
    ///   them outright.
    /// - **Below ``minimumAttemptBudget``.** A sub-second budget is not a bound the SDK can do
    ///   anything useful with: it would fire one billable POST with a bound too short to answer
    ///   in and hand back a bare ``ComfyError/timeout``, documented as an outcome that is
    ///   *unknown* — it may have run and been charged — and unrecoverable when the key was
    ///   defaulted. Refusing here, before anything is sent, converts that into an honest
    ///   client-side rejection with nothing billed and nothing in doubt. This is why the floor
    ///   lives at the boundary rather than only inside the collect loop: the loop's guard
    ///   cannot un-send a first attempt the caller never had the budget for.
    /// - **Above ``maximumTimeout``.** Guards the `Duration.seconds(_:)` trap on very large
    ///   values.
    ///
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` with ``invalidTimeoutReason``.
    internal static func validateTimeout(_ timeout: TimeInterval) throws {
        guard timeout.isFinite,
              timeout >= minimumAttemptBudget,
              timeout <= maximumTimeout else {
            SDKLog.routerRejectedBeforeSend(reason: invalidTimeoutReason)
            throw ComfyError.serverRejected(reason: .other(invalidTimeoutReason))
        }
    }

    // MARK: - Input

    /// Serialises the caller's `input` dictionary into the exact bytes every attempt under one
    /// key will send.
    ///
    /// Done ONCE, before the first attempt, and never again: the contract refuses a re-used key
    /// whose request *differs* with a `409 invalid_input` rather than replaying it, so every
    /// attempt under one key has to send the identical bytes.
    ///
    /// `.sortedKeys` is what extends that guarantee **across process launches**, and it is
    /// load-bearing rather than tidiness. Swift seeds `Dictionary`'s hashing per process, so the
    /// same `[String: Any]` serialises to a different key order in every run — measured, not
    /// theoretical. Without it the documented iOS recovery flow (persist the key, relaunch, call
    /// `run(..., idempotencyKey:)` again to collect) would hand Router the same key with
    /// reordered bytes and be refused instead of served, which is the one case that flow exists
    /// for. JSON object key order carries no meaning, so no provider can observe the difference.
    ///
    /// `isValidJSONObject` is checked first because `data(withJSONObject:)` answers an
    /// unrepresentable value with an Objective-C `NSInvalidArgumentException` — which is not a
    /// Swift `Error` and cannot be caught, so it would crash the caller's process instead of
    /// throwing.
    ///
    /// - Throws: ``ComfyError/unknown(underlying:)`` carrying the serialisation failure.
    internal static func serializeInput(_ input: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(input),
              !containsNonFiniteNumber(input) else {
            throw ComfyError.unknown(underlying: RouterInputSerializationError())
        }
        do {
            return try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        } catch {
            throw ComfyError.unknown(underlying: error)
        }
    }

    // MARK: - Run

    /// Posts one model run and collects it, re-sending under the same key while the contract
    /// says a re-send collects rather than re-charges.
    ///
    /// - Parameters:
    ///   - path: The already-validated, already-encoded model ID segments.
    ///   - model: The model ID as the caller wrote it, for the handle a handed-off run may
    ///     leave behind.
    ///   - body: The serialised input. The same bytes are sent on every attempt.
    ///   - query: The run route's optional query items — `model_provider`, `strict_mode`,
    ///     `fallback_provider` — already reduced to only the ones the caller set. Fixed once
    ///     here and reused on every attempt, exactly like `body`: a re-send under one key must
    ///     be the same logical request, and the query is part of that request. Defaulted empty
    ///     so an internal caller that names none posts to the bare route.
    ///   - respondAsync: Whether every attempt sends `Prefer: respond-async`.
    ///   - idempotencyKey: Minted once per `run` call by the caller, never per attempt.
    ///   - timeout: The caller's whole-call budget. Spent from once, as a deadline — never
    ///     handed to an individual attempt as a fresh copy of itself.
    internal func run(
        path: ModelPath,
        model: String,
        body: Data,
        query: [URLQueryItem] = [],
        respondAsync: Bool = false,
        idempotencyKey: String,
        timeout: TimeInterval
    ) async throws -> RouterRunResult {
        // The SECOND of two locks on the same door, and it has to be here rather than in the
        // loop below. The `Date` version of this code could let a NaN budget through to the
        // collect loop and still be safe, because the loop's `remaining > 0` guard failed
        // closed against NaN. `Duration.seconds(_:)` does not fail closed — it TRAPS — so on a
        // monotonic clock the check must happen before the deadline is constructed, not after.
        // `RouterModels.run` already calls this; repeating it costs nothing and keeps this
        // entry point safe for any other internal caller.
        try Self.validateTimeout(timeout)

        let url = try Self.runURL(baseURL: baseURL, path: path, query: query)
        // Fixed BEFORE `withAuthRetry`, so a 401 refresh spends the caller's budget rather
        // than renewing it — otherwise a credential that 401s on every attempt would reset
        // the deadline each time round and the bound would not be a bound.
        //
        // `ContinuousClock`, not `Date`. The budget is an ELAPSED-TIME question, and `Date` is
        // a wall clock: a system clock adjustment inside the (default 660-second) window moves
        // it. A backwards jump extends the loop past the caller's bound; a forwards jump aborts
        // a healthy run with `.timeout`, an outcome the docs define as unknown and one that is
        // unrecoverable on a defaulted key. An NTP correction landing just after connectivity
        // returns is exactly when this SDK is likely to be mid-run. `ContinuousClock` keeps
        // counting across those adjustments, and across device sleep.
        //
        // This also retires the NaN reasoning the `Date` version carried: a non-finite budget
        // can no longer reach here at all, because `validateTimeout` refuses it at the public
        // boundary — which it must, since `Duration.seconds(_:)` traps on NaN rather than
        // quietly producing a poisoned deadline the way `Date.addingTimeInterval` did.
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))

        // Lives HERE, not inside `collect`, because `withAuthRetry` re-runs the whole closure
        // after a 401 refresh. A counter local to `collect` would restart at zero on that
        // re-entry, so one `run` could send `maximumAttempts` requests, take a 401, and send
        // `maximumAttempts` more — 64 in production, twice the cap this exists to enforce, each
        // one re-uploading the caller's entire `input`. One run, one budget of sends.
        let attempts = AttemptCounter()

        // Wrapped HERE rather than inside `collect`, and rather than inside
        // ``Transport/withAuthRetry(scope:perform:)``, for two different reasons.
        //
        // Outside `collect`, because `collect`'s own top-of-loop guard only runs BETWEEN
        // attempts: while one attempt is parked inside `URLSession.data(for:)` nothing in that
        // loop observes the clock, and `URLRequest.timeoutInterval` cannot stand in for it
        // (see the note where it is set). A server, proxy or stalled connection that returns
        // *something* every few seconds keeps a single attempt alive indefinitely.
        //
        // Outside `withAuthRetry`, because the 401 re-send it performs is a second trip
        // through the loop and has to spend the same budget. The shared helper is left with
        // no deadline of its own, so the ComfyUI workflow surface can keep using it.
        let answer: RunAnswer
        do {
            answer = try await Self.withWallClockDeadline(deadline) {
                try await self.transport.withAuthRetry {
                    try await self.collect(
                        url: url,
                        body: body,
                        respondAsync: respondAsync,
                        idempotencyKey: idempotencyKey,
                        deadline: deadline,
                        attempts: attempts
                    )
                }
            }
        } catch ComfyError.timeout {
            // The race keeps only its first outcome, so a deadline that lands just after the
            // `202` was read discards the answer. The queue has the run by then, and its id may
            // be all the caller can collect it with, so the handoff is taken from `attempts`.
            guard let handoff = attempts.handoff else { throw ComfyError.timeout }
            answer = .handedOff(handoff)
        }

        switch answer {
        case .finished(let result):
            return result
        case .handedOff(let handoff):
            // Out here, past both wrappers. Inside `withAuthRetry` a `401` on a poll would
            // re-send the billable `POST`; inside the race, an elapsed deadline would discard
            // the queue's request id along with the work.
            return try await followHandoff(
                handoff,
                path: path,
                model: model,
                idempotencyKey: idempotencyKey,
                deadline: deadline
            )
        }
    }

    /// What ``withWallClockDeadline(_:operation:)`` observed first.
    ///
    /// The work child returns its value and throws its errors as itself, so a genuine failure
    /// propagates untouched. Only the *timer* child is encoded, and it is encoded rather than
    /// thrown so that a cancelled sleep can be told apart from an elapsed one.
    internal enum DeadlineRace<T: Sendable>: Sendable {
        /// The operation finished inside the budget.
        case completed(T)
        /// The clock reached the deadline while the operation was still running.
        case expired
        /// The timer was cancelled before the deadline — the caller cancelled, or the
        /// operation already won. Either way the operation's own outcome is the answer.
        case timerCancelled
    }

    /// Runs `operation` and gives up at `deadline`, cancelling whichever of the two loses.
    ///
    /// This is the wall-clock stop the public `timeout` documents. `collect`'s guards bound
    /// the call *across* attempts; this bounds it *within* one, which is the half
    /// `URLRequest.timeoutInterval` cannot do because it is an idle timeout.
    ///
    /// The timer sleeps *until the instant*, on the same ``ContinuousClock`` the deadline was
    /// taken from, rather than for a converted count of nanoseconds. That is what keeps the
    /// two halves of the bound on one monotonic clock — the timer cannot drift away from the
    /// guards in `collect` — and it removes the conversion entirely: `Task.sleep(nanoseconds:)`
    /// takes a `UInt64`, and `UInt64(_:)` **traps** rather than throwing on a large `Double`.
    /// A deadline already in the past needs no special case: `sleep(until:)` returns at once,
    /// so the race resolves to `.expired` — and `collect`'s own guard throws before any request
    /// is built, so nothing billable is sent either way.
    ///
    /// The trap this is written around: `collect` translates every cancellation point to
    /// ``ComfyError/cancelled``, so cancelling the work child on expiry makes it throw
    /// `.cancelled` — and a race that let that error win would report the SDK's own deadline
    /// as *the caller cancelled me*, which is a worse answer than the overrun it replaces. So
    /// the decision is made on the FIRST outcome out of the group, before anything is
    /// cancelled: once `.expired` is in hand the work child's error is never awaited, and
    /// `ComfyError.timeout` is the only thing that can propagate. Caller-initiated
    /// cancellation is unaffected — it cancels both children, the timer reports
    /// `.timerCancelled` and yields, and `collect`'s `.cancelled` is what comes out.
    ///
    /// The bound is only as prompt as `operation` is cancellable, and that is deliberate: the
    /// group awaits both children before the `throw` leaves its scope, which is what makes
    /// "the in-flight request is cancelled" true rather than "a detached request is still
    /// running somewhere". Every await inside `collect` is cancellable, so the request-shaped
    /// cases stop at the deadline. So does the wait on ``Transport``'s OAuth refresh: concurrent
    /// refreshes share ONE unstructured `Task`, and a cancelled caller stops waiting for it while
    /// the refresh itself carries on for the others.
    ///
    /// - Throws: ``ComfyError/timeout`` at the deadline, or whatever `operation` threw.
    internal static func withWallClockDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: DeadlineRace<T>.self) { group in
            group.addTask { .completed(try await operation()) }
            group.addTask {
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                } catch {
                    // `Task.sleep` throws only on cancellation. Rethrowing it here would race
                    // the work child's real outcome and surface a bare `CancellationError` —
                    // which is not a `ComfyError` and would reach the caller as `.unknown`.
                    return .timerCancelled
                }
                return .expired
            }

            while let outcome = try await group.next() {
                switch outcome {
                case .completed(let value):
                    group.cancelAll()
                    return value
                case .expired:
                    // Cancelling the group tears the in-flight `URLSession` task down, and the
                    // group awaits both children before this `throw` leaves the scope — so the
                    // request is genuinely stopped rather than left running detached. The work
                    // child's resulting `.cancelled` is discarded with it, unobserved.
                    group.cancelAll()
                    throw ComfyError.timeout
                case .timerCancelled:
                    continue
                }
            }

            // Unreachable in practice: the work child always yields `.completed` or throws, so
            // draining the group without a decision means every child was cancelled out from
            // under us. `.cancelled` is the honest answer to that, and it is never `.timeout`.
            throw ComfyError.cancelled
        }
    }

    private func collect(
        url: URL,
        body: Data,
        respondAsync: Bool,
        idempotencyKey: String,
        deadline: ContinuousClock.Instant,
        attempts: AttemptCounter
    ) async throws -> RunAnswer {
        while true {
            // `Task.checkCancellation` throws `CancellationError`, which is not a `ComfyError`
            // and would surface as `.unknown` — so every cancellation point in this loop is
            // translated explicitly to `.cancelled`. Router has no server-side cancel
            // endpoint; a cancelled run keeps its key, and re-running with that key is how a
            // caller collects it later.
            guard !Task.isCancelled else { throw ComfyError.cancelled }

            // ONE clock, checked at the top of EVERY pass rather than only before a collect
            // sleep. `withAuthRetry` re-enters this loop from the beginning after a 401
            // refresh, so without this guard a refresh that landed past the deadline would
            // still fire a billable POST with a whole fresh budget behind it.
            let remaining = Self.seconds(ContinuousClock.now.duration(to: deadline))
            guard remaining > 0 else { throw ComfyError.timeout }

            // The cap is enforced HERE, before a request is built, as well as in the collect
            // guard below. The collect guard alone is not enough: a credential `401` throws
            // `.authInvalid` above it, so when the cap-th send is answered that way,
            // `withAuthRetry` refreshes and re-enters this loop having skipped the check
            // entirely — and the deadline guard above would happily fire send number
            // `maximumAttempts + 1`.
            //
            // The `RouterError` from the last answered send is preferred over `.timeout`: it
            // names the key, so the generation stays collectable. `.timeout` is the fallback
            // for the case where no send has been answered with one yet.
            guard attempts.count < maximumAttempts else {
                throw attempts.lastRouterError.map(ComfyError.router) ?? ComfyError.timeout
            }
            attempts.count += 1

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
            if respondAsync {
                request.setValue(Self.respondAsyncPreference, forHTTPHeaderField: "Prefer")
            }
            request.httpBody = body
            // The session default is 60s of idle time, which would cut a silent hold long
            // before the server's own deadline. Set per request rather than on the session:
            // the session is shared with the ComfyUI surface, whose requests want the default.
            //
            // Re-applied per attempt, never hoisted: after `withAuthRetry` refreshes, the
            // resend has to carry the NEW token.
            try await transport.applyAuth(to: &request)

            // Sampled AFTER `applyAuth`, not before it. `applyAuth` is not free: in
            // `oauthRefreshable` mode it may fire the proactive refresh, and in `.oauth` mode
            // it awaits a caller-supplied `tokenProvider` closure — round trips that
            // spend this budget. Reading `remaining` before that await and stamping it on the
            // request would hand the POST a bound generated before that wait, so a slow
            // refresh would still fire a billable request after the caller's wall-clock budget
            // had passed, carrying an over-generous idle timeout. Re-guarded here for the same
            // reason the top of the loop is guarded.
            //
            // What is LEFT of the caller's budget, never a fresh copy of it — `timeout` bounds
            // the whole call, so a re-send inherits the remainder rather than restarting the
            // clock. This narrows the per-attempt bound without being a wall-clock stop on its
            // own — `URLRequest.timeoutInterval` is an IDLE timeout that resets as data
            // arrives, so a trickle of bytes holds one attempt open indefinitely. It is one of
            // three locks on the same door, not the door: the guards above bound the call
            // ACROSS attempts, and `withWallClockDeadline` bounds it WITHIN one. This line
            // stays because it is the only one of the three that stops the *socket* at the
            // deadline instead of after it, and it keeps a silent hold off the session's 60s
            // default.
            let sendBudget = Self.seconds(ContinuousClock.now.duration(to: deadline))
            guard sendBudget > 0 else { throw ComfyError.timeout }
            request.timeoutInterval = sendBudget

            let data: Data
            let response: URLResponse
            do {
                // `delegate:` rather than a session-level delegate because the session is
                // SHARED with the ComfyUI surface, which follows redirects normally. Scoping
                // the refusal to this task leaves that surface untouched.
                (data, response) = try await session.data(
                    for: request,
                    delegate: Self.redirectRefusal
                )
            } catch {
                // `.offline` / `.timeout` / `.network` / `.cancelled`, thrown as-is. The
                // outcome of a request that failed in transit is UNKNOWN — it may have run and
                // been charged — so this is never retried here. The caller collects it by
                // re-running with the same `idempotencyKey:`.
                throw Transport.translate(error)
            }

            guard let http = response as? HTTPURLResponse else {
                throw ComfyError.unknown(underlying: URLError(.badServerResponse))
            }
            let headers = Self.headerFields(of: http)

            // `200` exactly, not the whole `2xx` class. The contract declares ONE finished
            // answer: a `200` whose body is the model's output. A `204`/`206` from a changed or
            // misconfigured Router, or a `202` that is not a handoff, means something other
            // than "this run is done", and accepting it here would hand the caller a
            // `RouterRunResult` with `.null` output and no way to tell that from a model that
            // genuinely returned nothing. Anything else falls through to the mapping below and
            // surfaces as an error the caller can see.
            if http.statusCode == 200 {
                let metadata = RouterErrorMapping.successMetadata(headers: headers)
                return .finished(RouterRunResult(
                    data: data,
                    output: Self.output(from: data),
                    requestId: metadata.requestId,
                    idempotencyKey: idempotencyKey,
                    replayed: metadata.replayed,
                    handedOff: false
                ))
            }

            // A `202` that is not a handoff, or names no usable queue id, falls through to the
            // mapping: its `RouterError` carries the key the caller recovers under.
            if http.statusCode == 202, let handoff = Self.runHandoff(headers: headers, body: data) {
                attempts.handoff = handoff
                await handoffRecognized?()
                return .handedOff(handoff)
            }

            // A 401 that names no bucket, or names `unauthorized`, is the credential being
            // refused BEFORE the handler — nothing ran and nothing was recorded against the
            // key. Thrown as `.authInvalid` from inside `withAuthRetry` so an OAuth client
            // refreshes and re-sends under the same key. A 401 carrying any other bucket is a
            // Router-level refusal and falls through to the mapping below.
            if http.statusCode == 401, Self.isUnauthorizedCredential(http) {
                throw ComfyError.authInvalid
            }

            let routerError = RouterErrorMapping.routerError(
                status: http.statusCode,
                headers: headers,
                body: data,
                idempotencyKey: idempotencyKey
            )

            // The wait has to fit, AND the attempt after it has to be worth making. Without
            // `minimumAttemptBudget` a `Retry-After: 30` accepted with 30.2s left would sleep
            // 30s and then re-send with a 0.2s bound — a near-certain client-side failure that
            // throws away the `.router(deadlineExceeded)` already in hand (which carries the
            // request id, the `Retry-After` and the key, and tells the caller the generation is
            // still collectable) and replaces it with a bare `.timeout` the docs define as an
            // UNKNOWN outcome — with nothing to collect under at all when the key was defaulted.
            //
            // Recorded before the cap can throw, so the top-of-loop guard has a key-bearing
            // error to report on a re-entry rather than a bare `.timeout`.
            attempts.lastRouterError = routerError

            // The cap is also checked here, not only at the top of the loop, so a re-send that
            // has run out of budget reports the `RouterError` in hand — naming the key, so the
            // run stays collectable — rather than falling through to a sleep it cannot afford.
            guard attempts.count < maximumAttempts,
                  let delay = Self.collectDelay(status: http.statusCode, error: routerError),
                  delay + Self.minimumAttemptBudget
                      <= Self.seconds(ContinuousClock.now.duration(to: deadline)) else {
                SDKLog.routerRunFailed(status: http.statusCode, errorType: routerError.errorType)
                throw ComfyError.router(routerError)
            }

            SDKLog.routerCollectRetry(
                status: http.statusCode,
                errorType: routerError.errorType,
                retryAfter: delay
            )
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                // `Task.sleep` throws only on cancellation.
                throw ComfyError.cancelled
            }
        }
    }

    /// A `Duration` as seconds.
    ///
    /// `Duration` is exact (seconds plus attoseconds) where the rest of this file speaks
    /// `TimeInterval`, so the conversion happens once, here, rather than at each comparison.
    /// Negative durations — a deadline already passed — convert to negative seconds, which is
    /// what the `> 0` guards above rely on.
    internal static func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) * 1e-18
    }

    // MARK: - Response reading

    /// How long to wait before re-sending this response's request under the same key, or `nil`
    /// when the contract does not say a re-send collects.
    ///
    /// Every pairing requires `Retry-After` — the header is the server telling us the call is
    /// still collectable, so its *absence* is a refusal to say so and is never second-guessed
    /// with a delay of our own.
    ///
    /// The contract declares that header on exactly two answers, and those are the two the
    /// collect loop exists for:
    ///
    /// - `409 concurrency_limit_exceeded` — another call is already in flight under this key;
    ///   re-sending the same key joins it.
    /// - `504 deadline_exceeded` — Comfy stopped holding the connection at its own bound while
    ///   the generation kept running; the same key collects it.
    /// The result GET and the discovery GETs separately opt into `503 service_unavailable` with
    /// `Retry-After`: they are reads, so asking again dispatches and bills nothing.
    ///
    /// The `429` case below is not a third contract pairing but tolerance for an intermediary
    /// that adds `Retry-After` to a rate-limit answer of its own — see the comment on it.
    ///
    /// Everything else throws, and the exclusions matter as much as the inclusions:
    /// `409 invalid_input` means the key is consumed and unreplayable (a new key is the only
    /// remedy, and re-sending would loop on the same refusal), and a `5xx` outside the pairing
    /// above has no contract saying anything is still running to collect.
    internal static func collectDelay(
        status: Int,
        error: RouterError,
        allowsReadBackoff: Bool = false
    ) -> TimeInterval? {
        guard let retryAfter = error.retryAfter else { return nil }

        let collectable: Bool
        switch status {
        // NOT dead code, and not to be deleted as such. The vendored spec declares
        // `Retry-After` on only two answers — the `409 concurrency_limit_exceeded` and the
        // `504 deadline_exceeded` below — so a CONFORMING server's `429` carries none and
        // never reaches this line, because `collectDelay` has already returned `nil` above.
        // It stays as tolerance for an intermediary that adds the header to a `429` it is
        // rate-limiting: honouring an explicit "ask again in N seconds" is the right answer
        // to that, and costs nothing when nobody sends it.
        case 429: collectable = true
        case 409: collectable = error.errorType == .concurrencyLimitExceeded
        case 504: collectable = error.errorType == .deadlineExceeded
        // A busy GET with Retry-After can simply be read again. This pairing applies only to
        // the result and discovery reads, never a generation POST.
        case 503: collectable = allowsReadBackoff && error.errorType == .serviceUnavailable
        default: collectable = false
        }
        guard collectable else { return nil }

        // `Retry-After` is server-controlled, and `UInt64(_:)` on an out-of-range `Double`
        // traps. A value this large cannot fit any sane deadline anyway, so refusing it here
        // is the same outcome the deadline check would reach — minus the crash.
        let nanoseconds = retryAfter * 1_000_000_000
        guard nanoseconds.isFinite, nanoseconds >= 0, nanoseconds < Double(UInt64.max) else {
            return nil
        }
        return retryAfter
    }

    /// Whether a `401` is the plain credential refusal that an OAuth refresh can fix.
    ///
    /// `X-Comfy-Error-Type` absent (or blank) or equal to `unauthorized`. Read off the
    /// response rather than off the mapped ``RouterError`` on purpose: the mapping falls back
    /// to the *body's* `error_type` when the header is absent, and a body that names some
    /// other bucket must not suppress the refresh the header's silence calls for.
    internal static func isUnauthorizedCredential(_ http: HTTPURLResponse) -> Bool {
        guard let raw = http.value(forHTTPHeaderField: "X-Comfy-Error-Type")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              // A value ``RouterErrorMapping`` will not store as server-sent must not be read
              // as one here either. Without this the two readings of the same header disagree:
              // a `comfy-sdk/`-prefixed value looks like "some other bucket" to this function,
              // which skips the refresh, while the mapping discards it as unnameable, falls
              // back to the status and reports `.unauthorized` — handing the caller "the
              // credential was refused" for a response whose credential was never retried.
              RouterErrorMapping.isServerNameable(raw) else {
            return true
        }
        return raw == RouterErrorType.unauthorized.rawValue
    }

    /// The model's native JSON output as a navigable value, or ``RouterJSON/null``.
    ///
    /// A body that is not JSON degrades to `.null` rather than failing the call: the run
    /// succeeded, and ``RouterRunResult/data`` still carries the bytes byte-for-byte, so a
    /// caller that knows better than this parser can still read them.
    internal static func output(from data: Data) -> RouterJSON {
        let utf8 = RouterErrorMapping.utf8JSON(from: data)
        guard !utf8.isEmpty,
              // Same hazard as the error path: `RouterJSON(any:)` walks the parsed graph one
              // stack frame per level, and `JSONSerialization` accepts nesting far deeper than
              // that walk survives — so a provider returning a deeply nested output would take
              // the process down inside the walk. Refused from the raw bytes, before parsing.
              //
              // Degrading to `.null` here costs the caller nothing they cannot recover:
              // `RouterRunResult.data` still carries the bytes verbatim, which is already the
              // documented answer for a body this parser cannot represent.
              !RouterErrorMapping.exceedsDepth(utf8, limit: RouterErrorMapping.parsedBodyMaxDepth),
              let parsed = try? JSONSerialization.jsonObject(with: utf8, options: [.fragmentsAllowed])
        else { return .null }
        return RouterJSON(any: parsed)
    }

    /// `allHeaderFields` narrowed to `[String: String]` for ``RouterErrorMapping``.
    ///
    /// A non-`String` value is rendered rather than dropped — `URLSession` hands back
    /// `String` values in practice, but a dropped header would silently disable the
    /// `Retry-After` collect path, and a rendered one at worst fails to parse.
    internal static func headerFields(of response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        headers.reserveCapacity(response.allHeaderFields.count)
        for (name, value) in response.allHeaderFields {
            guard let name = name as? String else { continue }
            headers[name] = value as? String ?? String(describing: value)
        }
        return headers
    }

    // MARK: - Query

    /// The characters that may appear unescaped in one query VALUE: `urlQueryAllowed` less every
    /// sub-delimiter that gives a query string its structure.
    ///
    /// `urlQueryAllowed` permits `&`, `=`, `+`, `?` and `;` because it describes a whole query,
    /// not one value. Leaving them in would let a provider value carrying one re-shape the query
    /// — `fallback_provider=a&admin=1` — the same hazard `pathSegmentAllowed` closes for a path
    /// segment, so each value is encoded on its own and `+` is escaped rather than read as a
    /// space by the server. `;` is in that list because it is the legacy parameter separator
    /// some stacks still honour; the FastAPI/Starlette target is not one of them (CPython's
    /// `parse_qsl` dropped `;` support in 3.9.2), so removing it is belt-and-braces rather than
    /// a live fix — but escaping it costs nothing and round-trips identically through any
    /// conforming decoder, and the set now matches what this comment claims of it.
    ///
    /// `%` is NOT in `urlQueryAllowed` to begin with, so a literal percent in a value is already
    /// encoded as `%25` and cannot be read back as the start of an escape sequence.
    private static let queryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#;")
        return allowed
    }()

    /// The run route's optional query items, reduced to only the ones the caller set.
    ///
    /// Each parameter is omitted when `nil`, so a call that names none produces an empty array
    /// and the request URL stays byte-for-byte the one this route has always used — the same
    /// "sent only when set" discipline `run` applies through this. `strict_mode` is the boolean
    /// the contract carries as the literal `true`/`false`.
    ///
    /// ### `strict_mode` without `model_provider` is not sent
    ///
    /// The contract calls `strict_mode` "only meaningful together with `model_provider`", and so
    /// does this SDK's own `strictMode` doc: with no alternate provider selected there is no
    /// translation for it to switch off, so the server behaviour it would select is unspecified.
    /// Sending it anyway is not free — the query is part of the `Idempotency-Key` record, so a
    /// parameter that does nothing would still change the request's identity and make a
    /// same-key re-send that omitted it a different logical call. It is therefore dropped rather
    /// than refused: dropping it changes nothing about how the request is served.
    ///
    /// `fallback_provider` is deliberately NOT gated the same way. The contract defines it
    /// against "the model's other registered provider" with no dependence on `model_provider`,
    /// so `fallbackProvider: "false"` on a default-provider run is a legitimate opt-out from a
    /// second billable attempt, and swallowing it would fail open on the one control whose
    /// purpose is to prevent that.
    ///
    /// ### What is validated here
    ///
    /// The two provider-valued parameters are bounded and rejected empty, for the reason
    /// ``parseModelId(_:)`` gives for bounding its own segments: the value reaches the wire with
    /// the credential attached, and an unbounded one is a request nobody meant to send. An empty
    /// `model_provider=` in particular is easy to produce by accident (`someOptional ?? ""`) and
    /// buys a guaranteed `400 invalid_input` rather than the default-provider behaviour the
    /// caller expected. The **charset** is still the server's to judge — an unknown provider is
    /// a `model_not_found`/`invalid_input` the caller sees as a ``RouterError``, and the server
    /// knows the provider registry where this does not.
    ///
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` with ``invalidModelProviderReason`` or
    ///   ``invalidFallbackProviderReason``.
    internal static func runQuery(
        modelProvider: String?,
        strictMode: Bool?,
        fallbackProvider: String?
    ) throws -> [URLQueryItem] {
        try validateProviderValue(modelProvider, reason: invalidModelProviderReason)
        try validateProviderValue(fallbackProvider, reason: invalidFallbackProviderReason)

        var items: [URLQueryItem] = []
        if let modelProvider {
            items.append(URLQueryItem(name: "model_provider", value: modelProvider))
            if let strictMode {
                items.append(URLQueryItem(name: "strict_mode", value: strictMode ? "true" : "false"))
            }
        }
        if let fallbackProvider {
            items.append(URLQueryItem(name: "fallback_provider", value: fallbackProvider))
        }
        return items
    }

    /// The estimate route's only query item, the same `model_provider` ``runQuery(modelProvider:strictMode:fallbackProvider:)``
    /// sends — omitted when `nil`, which prices the model's own default provider.
    ///
    /// The estimate route takes no `strict_mode` or `fallback_provider`: nothing is dispatched,
    /// so there is no provider-translation toggle and no on-failure retry to control.
    ///
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` with ``invalidModelProviderReason``.
    internal static func estimateQuery(modelProvider: String?) throws -> [URLQueryItem] {
        try validateProviderValue(modelProvider, reason: invalidModelProviderReason)
        guard let modelProvider else { return [] }
        return [URLQueryItem(name: "model_provider", value: modelProvider)]
    }

    /// Refuses a provider-valued query parameter that is empty or over the contract's maximum.
    ///
    /// `nil` passes: an omitted parameter is the documented default, not a value to validate.
    private static func validateProviderValue(_ value: String?, reason: String) throws {
        guard let value else { return }
        guard !value.isEmpty, value.unicodeScalars.count <= maximumProviderLength else {
            SDKLog.routerRejectedBeforeSend(reason: reason)
            throw ComfyError.serverRejected(reason: .other(reason))
        }
    }

    // MARK: - URL

    /// `{baseURL}/v2/models/{provider}/{model}`, built from the contract-pinned template.
    ///
    /// The base is VALIDATED rather than trusted. `routerBaseURL` is a public injection point
    /// and every run stamps the client's credential onto the request this builds, so the two
    /// things that must not happen quietly are posting it somewhere else and posting it in
    /// clear:
    ///
    /// - **A query or a fragment on the base does not fail loudly when a route is appended.**
    ///   It re-parses. `https://host/?x=1` plus the route is a POST to `https://host/` — the
    ///   HOST ROOT — with the whole route buried in the query string and the credential
    ///   attached. A `404` would be the good outcome; it is not the likely one.
    /// - **`https` is required** because the credential travels in a header. Over `http` it
    ///   would go out readable, and a non-TLS Router host is not a shape this SDK supports.
    ///
    /// Composition goes through `URLComponents.percentEncodedPath` rather than
    /// `appendingPathComponent`, which percent-encodes what it is given and would double-escape
    /// segments ``parseModelId(_:)`` has already encoded. Trailing slashes on the base are
    /// trimmed so a host written either way resolves to the same route rather than to `//v2/…`.
    ///
    /// The `query` items, when any, are the SDK's own and are appended after the base is
    /// validated to carry none of its own — so this is the whole query string, not a merge with
    /// something the caller smuggled onto the base. Each value is percent-encoded on its own
    /// through ``queryValueAllowed``; the names are fixed SDK literals and need none.
    ///
    /// - Throws: ``ComfyError/serverRejected(reason:)`` carrying
    ///   ``ServerRejectionReason/other(_:)`` with ``invalidBaseURLReason``.
    private static func runURL(baseURL: URL, path: ModelPath, query: [URLQueryItem]) throws -> URL {
        try routeURL(
            baseURL: baseURL,
            template: RouterConstants.runPathTemplate,
            path: path,
            query: query
        )
    }

    /// The same composition and the same base-URL validation, for any one of the contract's
    /// route templates.
    ///
    /// Extracted from ``runURL(baseURL:path:query:)`` when the queued-delivery routes arrived
    /// rather than copied: every guard below is a guard about the *credential* this SDK stamps
    /// on the request it builds, and the queue routes carry the same credential to the same
    /// host. A second copy is where the two would start disagreeing about which base URLs are
    /// safe.
    ///
    /// `requestId` is substituted only when the template declares `{request_id}`; the run
    /// template does not, so passing `nil` for it is the ordinary case rather than a special
    /// one. Both it and `path`'s segments are expected **already percent-encoded** — by
    /// ``parseModelId(_:)`` and ``validatedRequestId(_:)`` — which is why composition goes
    /// through `percentEncodedPath` rather than `appendingPathComponent`.
    ///
    /// `path` is `nil` only for the catalog route, whose template names no model. `query` defaults
    /// to empty because only the run and catalog routes carry SDK query items.
    internal static func routeURL(
        baseURL: URL,
        template: String,
        path: ModelPath? = nil,
        requestId: String? = nil,
        query: [URLQueryItem] = []
    ) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.query == nil,
              components.fragment == nil,
              // Userinfo is refused for the same reason the query is, and it hides better.
              // `https://api.comfy.org@evil.test` parses as user `api.comfy.org` and host
              // `evil.test` — verified, not assumed — so it clears every check above while
              // reading, to anyone auditing the configured string, as the real Router host.
              // Every run would then post the body, the `Idempotency-Key` and the credential
              // to `evil.test`.
              components.user == nil,
              components.password == nil else {
            throw invalidBaseURL()
        }

        var route = template
        if let path {
            route = route
                .replacingOccurrences(of: "{provider}", with: path.provider)
                .replacingOccurrences(of: "{model}", with: path.model)
        }
        if let requestId {
            route = route.replacingOccurrences(of: "{request_id}", with: requestId)
        }
        // A template whose parameters were not all substituted would address a literal
        // `{request_id}` on the server. That is a programming error in this file rather than a
        // caller's input, and it is caught here because the alternative is a request that looks
        // plausible in a log and can never succeed.
        guard !route.contains("{"), !route.contains("}") else { throw invalidBaseURL() }

        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath + route

        // Set through `percentEncodedQueryItems` off values escaped with `queryValueAllowed`
        // rather than through `queryItems`, whose setter leaves `+` unescaped — a byte Router
        // would read as a space. Left untouched when empty so the URL keeps no `?` at all.
        if !query.isEmpty {
            components.percentEncodedQueryItems = query.map { item in
                URLQueryItem(
                    name: item.name,
                    value: item.value?.addingPercentEncoding(withAllowedCharacters: queryValueAllowed)
                )
            }
        }

        guard let url = components.url else { throw invalidBaseURL() }
        return url
    }

    internal static func invalidBaseURL() -> ComfyError {
        SDKLog.routerRejectedBeforeSend(reason: invalidBaseURLReason)
        return ComfyError.serverRejected(reason: .other(invalidBaseURLReason))
    }
}

/// Sends made by one `run`, shared across the `collect` invocations `withAuthRetry` may make.
///
/// A reference type rather than an `inout Int` because the counter has to survive `collect`
/// returning and being called again: `withAuthRetry` re-runs its closure after a 401 refresh,
/// and the cap is a per-`run` budget, not a per-`collect` one. Only ever touched from inside
/// `RouterTransport`'s actor isolation, which is what makes the mutable state safe.
internal final class AttemptCounter {
    internal var count = 0

    /// The `RouterError` from the most recently answered send, if any.
    ///
    /// Carried so that when the cap is reached on a `collect` RE-ENTRY — where no response has
    /// been read yet in this pass — the run can still fail with an error naming the
    /// `Idempotency-Key`, leaving the generation collectable, rather than a bare `.timeout`.
    internal var lastRouterError: RouterError?

    /// The queue handoff a `202` described, recorded as soon as it is read so that it survives
    /// the deadline winning the race against the answer that carries it.
    internal var handoff: RouterTransport.RunHandoff?

    internal init() {}
}

/// Refuses to follow a redirect on the model-run route.
///
/// `URLSession` follows `3xx` by default, and every validation `runURL(baseURL:path:query:)` performs
/// — `https`, a host, no query, no fragment — describes the URL the SDK *composed*, not a hop
/// target a server picked afterwards. Following one would defeat all of it, in two distinct
/// ways, both with the caller's credential attached:
///
/// - **`307`/`308` re-send the method and body**, so the request bytes, the `Idempotency-Key`
///   and the `X-API-Key`/`Authorization` header would all be replayed to whatever host the
///   redirect named — over `http`, or off-origin, with nothing left to stop it.
/// - **`301`/`302`/`303` rewrite the `POST` to a `GET`** of the same path, and that path is a
///   route the contract declares: `GET /v2/models/{provider}/{model}` is the per-model catalog
///   read. Its `200` would sail through the success branch and be handed back as a finished
///   `RouterRunResult` whose `output` is a catalog document — a run that never ran, reported as
///   one that did.
///
/// Returning `nil` from the delegate hands the `3xx` itself back as the response, so it falls
/// to the status handling below and surfaces as an error rather than silently succeeding.
///
/// Holds no state, so the single shared instance is safe to reuse across concurrent attempts —
/// which is what `@unchecked Sendable` is asserting here.
///
/// `internal` rather than file-private so the refusal itself can be asserted directly in tests:
/// a `URLProtocol` stub hands a `3xx` straight back without engaging `URLSession`'s redirect
/// machinery, so an end-to-end stub CANNOT tell a refused redirect from a followed one.
internal final class RouterRedirectRefusal: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// The `input` handed to ``RouterModels/run(_:input:idempotencyKey:timeout:)`` is not
/// representable as JSON.
///
/// Surfaced through ``ComfyError/unknown(underlying:)``. It is a distinct type rather than a
/// bare string so a caller can tell "your dictionary is not JSON" — a programming error, fixed
/// in the caller — apart from the transport failures that share that case.
internal struct RouterInputSerializationError: LocalizedError {
    internal var errorDescription: String? {
        "The `input` dictionary is not representable as JSON. Every value must be a String, "
            + "a number, a Bool, NSNull, or an Array/Dictionary of those; Dictionary keys must "
            + "be Strings, and Double values must be finite."
    }
}
