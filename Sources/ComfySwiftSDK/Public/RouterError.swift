import Foundation

/// The coarse, machine-readable bucket for a Comfy Router failure.
///
/// Router mirrors this value on the `X-Comfy-Error-Type` response header of
/// *every* error response, so a caller can branch on it without parsing the
/// body — which is the only way to classify the `422`, whose FastAPI-shaped
/// body carries no `error_type` field of its own.
///
/// The set is closed at twenty-six values in the vendored contract
/// (`spec/router-openapi.yaml`, `components.schemas.RouterErrorType`), and
/// ``known`` lists them in the spec's declaration order, which interleaves the
/// eleven request-tier and fifteen transport-tier buckets. The cases below are
/// grouped by tier instead; only ``known`` carries the spec's order. The spec may add a bucket
/// on its own release cycle, so a value this SDK version does not recognise
/// decodes as ``unknown(_:)`` rather than failing — treat it like
/// ``internalError``, which is what the contract itself prescribes.
///
/// `Scripts/contract/check_router_contract.py` fails CI when this table and the
/// spec disagree on membership *or* on order.
public enum RouterErrorType: Sendable, Equatable, Hashable {

    // MARK: Request tier

    /// The request was rejected before it reached the model — a malformed body, an input
    /// the model's own schema does not accept, or an `Idempotency-Key` that cannot serve
    /// this request. `409` for the key cases, `400`/`422` for the others.
    case invalidInput

    /// The provider refused the request on content-policy grounds. The refusal is
    /// deterministic: re-sending the same input will be refused again.
    case contentPolicyViolation

    /// The partner provider reported a failure of its own, or returned a response Router
    /// could not interpret as a result.
    case providerError

    /// The partner provider did not answer within its deadline. This is the *provider*
    /// timing out, never Router's own bound — that is ``deadlineExceeded``, with which it
    /// shares `504`.
    case providerTimeout

    /// The calling workspace does not have enough credits to run the model.
    case insufficientCredits

    /// A hard spend cap has been reached. Sent with `402`, which it shares with
    /// ``insufficientCredits``.
    case budgetExceeded

    /// The `{provider}/{model}` ID names no model Router can run. `detail` carries up to
    /// three suggestions drawn from the models the caller is entitled to see.
    case modelNotFound

    /// The provider rejected the caller's own provider key supplied for this call. Sent with
    /// `401`; re-sending the same key is refused the same way. This names the caller's
    /// provider key, not their Comfy credential (``unauthorized``, ``forbidden``), and not a
    /// provider outage (``providerError``).
    case byokCredentialRejected

    /// The model finished without producing the output it was asked for and named no content
    /// policy for it. Sent with `502` and retryable; `detail` says whether a retry with the
    /// *same* `Idempotency-Key` runs it again — otherwise retry with a new key.
    case noOutput

    /// A request asked for `persist_outputs` from a workspace with zero data retention
    /// enabled, which can never use the option. Sent with `403`; nothing was run, queued or
    /// charged. Send it again without `persist_outputs`.
    case persistOutputsForbidden

    /// A synchronous run sent with `persist_outputs` succeeded, but saving its outputs into
    /// the workspace did not finish. Returned only when the request is looked up, never on the
    /// run's own response, which is a `200` with the model's output. The run is charged as
    /// usual. Do not run it again to retry the save — that starts and charges a new generation;
    /// download the output from the original response while its links last.
    case persistOutputsSaveFailed

    // MARK: Transport tier

    /// The request carried no usable credential.
    case unauthorized

    /// The credential is valid but is not entitled to this model or this operation.
    case forbidden

    /// The workspace already has as many calls in flight as it is allowed; retry once one
    /// of them finishes. On a `409` it instead means another call is already in flight for
    /// this `Idempotency-Key` — re-send the *same* key after `Retry-After` seconds.
    case concurrencyLimitExceeded

    /// The caller closed the connection before Router could return a result. Logged rather
    /// than delivered, and an attribution rather than a billing outcome.
    case clientDisconnected

    /// Router itself failed. It is also the value a client should treat any *unrecognised*
    /// bucket as — see ``unknown(_:)``.
    case internalError

    /// Comfy stopped holding the connection at its own configured bound before an answer
    /// arrived. Nothing about the request was rejected; retry it with the *same*
    /// `Idempotency-Key` to collect the generation that may still be running.
    case deadlineExceeded

    /// Comfy Router is not switched on for this caller yet. Terminal: do not retry, and do
    /// not treat it as an outage. Shares `403` with ``forbidden`` and is not the same thing.
    case notEnabled

    /// A service Comfy Router depends on is temporarily unavailable and the caller did
    /// nothing wrong. It is the one retryable bucket whose condition clears on its own.
    case serviceUnavailable

    /// A hard spend cap could not be checked. Sent with `503`; retry after the
    /// `Retry-After` delay.
    case budgetCheckUnavailable

    /// The caller has spent an allowance measured over a window and must wait for that
    /// window to roll. Shares `429` with ``concurrencyLimitExceeded`` and, unlike it,
    /// does not drain early when the caller's own in-flight calls finish.
    case rateLimited

    /// A queued request was withdrawn — through the cancel route, or by an operator — before it
    /// produced a result. Terminal, and not by itself a statement about the charge: a request
    /// cancelled while still queued was never dispatched and cannot be billed, while one
    /// cancelled after it was admitted may still be. Not ``clientDisconnected``, which says
    /// nobody is listening any more while a generation may still be running and billable; this
    /// says the request itself was withdrawn.
    case cancelled

    /// A queued request waited past its queue timeout without ever being admitted. Terminal,
    /// unbilled, and it never took a concurrency slot — the job never reached a provider. Shares
    /// `504` with ``providerTimeout`` and ``deadlineExceeded``; unlike ``deadlineExceeded``,
    /// which may have a generation still running, this one provably never started, so submit a
    /// new request rather than re-reading this one.
    case queueTimeout

    /// The `request_id` names no request of the caller's under this model — the second of the
    /// two conditions the queued reads' `404` covers, the first being an unresolvable
    /// `{provider}/{model}` ID (``modelNotFound``). It is deliberately indistinguishable from a
    /// request in another workspace, so a probe with a guessed id learns nothing. A request that
    /// has merely aged out of its retention window is `410`, not this.
    case requestNotFound

    /// The caller already has too many queued requests waiting to run, so this submit was
    /// refused. Shares `429` with ``concurrencyLimitExceeded`` and is a separate bound: it
    /// clears as the caller's own queued requests finish.
    case queueBacklogFull

    /// The request existed and finished, but its result is no longer stored. Sent with `410`
    /// and permanent for that id, so do not retry the read; running the model again means
    /// submitting a new request. Not ``requestNotFound``, which says the id was never valid.
    case resultExpired

    /// A bucket this SDK version does not know. Treat like ``internalError``.
    ///
    /// Normally carries the wire value verbatim — capped in length, since it is
    /// response-controlled — so a caller can log or report it.
    ///
    /// The one exception is a response whose *status* the contract declares no bucket for at
    /// all: an undeclared `2xx`, or a `3xx` this SDK refused to follow. Those have no server
    /// bucket to carry, so the SDK synthesises one, and it is prefixed `comfy-sdk/` precisely
    /// so it stays distinguishable from anything a server sent. Branch on ``RouterError``'s
    /// `httpStatus` rather than parsing this string.
    case unknown(String)

    /// The wire value of every known bucket, in the vendored spec's declaration order.
    ///
    /// This is the SDK's single source of truth for the mapping in both directions —
    /// ``init(rawValue:)``, ``rawValue`` and ``known`` all read it — and it is the table
    /// `Scripts/contract/check_router_contract.py` parses out of this file between the two
    /// marker comments below. Keep it one bucket per line, with exactly one quoted wire
    /// value on each: the checker's regex depends on that shape, and its order comparison
    /// depends on this list staying in the spec's order.
    // router-error-types:begin
    private static let wire: [(RouterErrorType, String)] = [
        (.invalidInput, "invalid_input"),
        (.contentPolicyViolation, "content_policy_violation"),
        (.providerError, "provider_error"),
        (.providerTimeout, "provider_timeout"),
        (.insufficientCredits, "insufficient_credits"),
        (.budgetExceeded, "budget_exceeded"),
        (.budgetCheckUnavailable, "budget_check_unavailable"),
        (.modelNotFound, "model_not_found"),
        (.unauthorized, "unauthorized"),
        (.forbidden, "forbidden"),
        (.concurrencyLimitExceeded, "concurrency_limit_exceeded"),
        (.clientDisconnected, "client_disconnected"),
        (.internalError, "internal_error"),
        (.deadlineExceeded, "deadline_exceeded"),
        (.notEnabled, "not_enabled"),
        (.serviceUnavailable, "service_unavailable"),
        (.rateLimited, "rate_limited"),
        (.cancelled, "cancelled"),
        (.queueTimeout, "queue_timeout"),
        (.requestNotFound, "request_not_found"),
        (.queueBacklogFull, "queue_backlog_full"),
        (.resultExpired, "result_expired"),
        (.byokCredentialRejected, "byok_credential_rejected"),
        (.noOutput, "no_output"),
        (.persistOutputsForbidden, "persist_outputs_forbidden"),
        (.persistOutputsSaveFailed, "persist_outputs_save_failed")
    ]
    // router-error-types:end

    /// Decode a wire value. Anything outside the closed set becomes ``unknown(_:)``
    /// carrying that value verbatim, so a bucket added upstream reaches the caller
    /// instead of failing deserialization.
    public init(rawValue: String) {
        for (bucket, value) in Self.wire where value == rawValue {
            self = bucket
            return
        }
        self = .unknown(rawValue)
    }

    /// The wire value this bucket is sent as.
    ///
    /// For ``unknown(_:)`` this is the value that was received. The `internal_error`
    /// fallback is unreachable for every case declared above — every one of them has a
    /// row in ``wire`` — and is the contract's own prescribed treatment for a bucket a
    /// client cannot place, so a future case added without its row degrades rather
    /// than traps.
    public var rawValue: String {
        if case .unknown(let raw) = self { return raw }
        return Self.wire.first { $0.0 == self }?.1 ?? "internal_error"
    }

    /// Every known bucket, in the vendored spec's declaration order. Used by the tests and
    /// by the contract drift check; ``unknown(_:)`` is deliberately not a member.
    public static let known: [RouterErrorType] = wire.map(\.0)
}

/// Why a content-policy refusal was raised, as Router's own vocabulary — never provider text.
///
/// An open wrapper rather than an enum: a category added upstream keeps its wire value in
/// ``rawValue`` instead of failing to decode, so compare against the members below and treat
/// anything else as "refused, for a reason this SDK version does not name".
public struct RouterRefusalCategory: RawRepresentable, Sendable, Hashable {

    /// The wire value. Decoded from a response it is trimmed, bounded in length, and has control
    /// and format characters replaced with `.`; otherwise it is exactly as sent.
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// The request involved a real person's likeness.
    public static let realPerson = RouterRefusalCategory(rawValue: "real_person")

    /// The request involved protected intellectual property.
    public static let copyright = RouterRefusalCategory(rawValue: "copyright")

    /// The request was refused as sexual content.
    public static let sexual = RouterRefusalCategory(rawValue: "sexual")

    /// The request was refused as violent content.
    public static let violence = RouterRefusalCategory(rawValue: "violence")

    /// The request was refused on minor-safety grounds.
    public static let minorSafety = RouterRefusalCategory(rawValue: "minor_safety")

    /// Every category this SDK version names, in the vendored spec's order.
    public static let known: [RouterRefusalCategory] = [
        .realPerson, .copyright, .sexual, .violence, .minorSafety
    ]
}

/// One model-level validation failure from a Router `422`, in the FastAPI `detail[]` form.
///
/// ``type`` carries the *specific* provider reason (`missing`, `image_too_small`,
/// `greater_than`, …) — the granularity ``RouterErrorType``'s coarse bucket cannot
/// express. It is an open string rather than an enum because the provider vocabulary grows
/// on the provider's release cycle, not Comfy's.
///
/// ### Every field here is bounded
///
/// The whole of this type is response-controlled, and it is retained for the lifetime of the
/// error a caller may hold or log, so the SDK bounds what it keeps rather than storing a
/// response verbatim at whatever size it arrives:
///
/// - ``msg``, ``type`` and each string ``loc`` segment are truncated to 1024 Unicode scalars.
/// - ``loc`` keeps at most 32 segments.
/// - ``ctx`` and ``input`` are **omitted entirely** — reported as `nil` — when the subtree is
///   too large to retain, where a long string counts toward that size rather than as one node.
///   A `nil` therefore means *either* "the provider sent nothing" *or* "what it sent was too
///   big to keep"; ``RouterError/detail`` still carries the message either way.
/// - A `422` body's `detail[]` contributes at most 128 of these.
///
/// A conforming `422` is far inside every one of these, so in practice they bite only a
/// misconfigured or hostile host.
public struct RouterValidationErrorDetail: Sendable, Equatable {

    /// One segment of a ``loc`` path: an object key, or an index into an array.
    public enum LocSegment: Sendable, Equatable {
        case key(String)
        case index(Int)
    }

    /// Path to the offending field, outermost segment first — `["body", "images", 0]`
    /// becomes `[.key("body"), .key("images"), .index(0)]`.
    ///
    /// At most 32 segments, each key truncated to 1024 scalars. See *Every field here is
    /// bounded* above.
    public let loc: [LocSegment]

    /// Human-readable description of this single failure. Truncated to 1024 scalars.
    public let msg: String

    /// Specific, machine-readable reason, passed through from the provider — truncated to
    /// 1024 scalars, and otherwise unchanged.
    public let type: String

    /// The violated bound, carried from the provider verbatim (`{"limit_value": 8}`
    /// alongside `greater_than`). `nil` when the failure carries no bound — an explicit
    /// JSON `null` reads as `nil` too, since the contract's own way of saying "no bound"
    /// is to omit the field — **or** when the subtree was too large to retain.
    public let ctx: RouterJSON?

    /// The offending input value, echoed back verbatim — any JSON type. `nil` when the
    /// provider did not echo it; as with ``ctx``, an explicit JSON `null` reads as `nil`
    /// rather than as ``RouterJSON/null``, and an oversized subtree is omitted the same way.
    public let input: RouterJSON?

    /// ``loc`` rendered as a dotted path — `"body.images.0"` — for logs and messages.
    public var location: String {
        loc.map { segment in
            switch segment {
            case .key(let key): return key
            case .index(let index): return String(index)
            }
        }.joined(separator: ".")
    }

    public init(
        loc: [LocSegment],
        msg: String,
        type: String,
        ctx: RouterJSON? = nil,
        input: RouterJSON? = nil
    ) {
        self.loc = loc
        self.msg = msg
        self.type = type
        self.ctx = ctx
        self.input = input
    }
}

/// A Comfy Router call that failed — a model run, or one of the catalog reads, which
/// answer with the same error body.
///
/// Every field is populated from one HTTP response by
/// `RouterErrorMapping.routerError(status:headers:body:idempotencyKey:)`, which never
/// throws: an error response that is itself malformed still produces a `RouterError`
/// carrying the status it arrived with.
public struct RouterError: Error, Sendable {

    /// The coarse bucket to branch on. Read from `X-Comfy-Error-Type` when present, then
    /// from the body's `error_type`, then inferred from the status.
    public let errorType: RouterErrorType

    /// The HTTP status the response arrived with.
    public let httpStatus: Int

    /// A human-readable description, safe to surface. The body's `detail` string; or, for
    /// the `422`'s `detail` array, a `"location: msg; location: msg"` summary of
    /// ``validationErrors``; or `"HTTP <status>"` when the body carries neither.
    public let detail: String

    /// The per-field failures from a `422` body. Empty for every other response shape.
    public let validationErrors: [RouterValidationErrorDetail]

    /// The `X-Comfy-Request-Id` of the call — the id to quote in a support request. It is
    /// the same value written into the call's usage/audit event.
    public let requestId: String?

    /// The `Retry-After` delay, in seconds, or `nil` when the response carried no usable
    /// advice.
    ///
    /// Router sends this header on exactly two answers — a `409 concurrency_limit_exceeded`
    /// and a `504 deadline_exceeded` — and on both it means the same thing: wait this long,
    /// then re-send the SAME ``idempotencyKey`` to collect the generation still running. It
    /// is documented absent everywhere else, an unkeyed call included.
    ///
    /// A zero, a negative, and an HTTP-date form (which Router does not send) always read as
    /// `nil`, i.e. "no advice", never as "retry now". Beyond that, how the delay is bounded
    /// depends on which of two readings the answer carries.
    ///
    /// **Collect** — a `409 concurrency_limit_exceeded`, a `504 deadline_exceeded`, or a
    /// bare `409`/`504` that declared no bucket. A delay of 24 hours or more is dropped,
    /// because following it is what would be unsafe: the key's record expires first, so the
    /// re-send would dispatch and bill a second generation rather than collect the first.
    /// For the same reason an unkeyed call always reads `nil` here. When the call *did*
    /// carry a key, `nil` is safe to act on — re-sending that key is idempotent, so a caller
    /// on its own schedule collects the in-flight call and is charged nothing extra however
    /// early it asks.
    ///
    /// **Ordinary backoff** — everything else, including a `429 rate_limited`, a `503`, a
    /// `504 provider_timeout`, and a `409 invalid_input`. No key is involved, so the delay is
    /// surfaced whether or not the call had one, and a multi-day wait is a legitimate
    /// instruction; only a loose week-long sanity bound applies, past which the value is a
    /// server bug rather than advice.
    ///
    /// `nil` therefore does not mean one thing. On a keyed `409 invalid_input` there is no
    /// delay *and* no safe re-send — the key is what the server refused, so the remedy is a
    /// NEW key and re-sending the old one just repeats the conflict. Read ``errorType``, not
    /// this field, to tell that apart from a collect answer.
    public let retryAfter: TimeInterval?

    /// The `Idempotency-Key` the call was made under, or `nil` when the call carried none —
    /// every catalog read, and an unkeyed run. Trimmed, and never an empty string.
    ///
    /// Check it before acting on ``errorType``. A remedy of "re-send the SAME key" — a
    /// `409 concurrency_limit_exceeded`, a `504 deadline_exceeded` — names something no
    /// caller can do when this is `nil`.
    ///
    /// A non-`nil` key is the only thing that makes a retry safe. Re-sending it is what
    /// collects the in-flight generation on a `409 concurrency_limit_exceeded` or a
    /// `504 deadline_exceeded`, and it is idempotent: however early the caller asks, nothing
    /// extra is dispatched or billed. `nil` says there is no such key — which an empty
    /// string could not say without being mistaken for one — and repeating an unkeyed
    /// request is an ordinary new request that can dispatch and bill a second generation.
    ///
    /// The mapper will not *infer* `concurrency_limit_exceeded` from a bare `409` for an
    /// unkeyed call, but that guarantee is specific to `409`. A bare `429` still infers it
    /// regardless of the key, because there the bucket means the workspace's in-flight limit
    /// and carries no same-key remedy at all. Nor does the mapper overrule Router: when
    /// `X-Comfy-Error-Type` declares a bucket outright it is reported as sent, and this
    /// field is how a caller sees that the remedy does not apply to it.
    public let idempotencyKey: String?

    /// Whether the response was served from an `Idempotency-Key`'s record rather than by
    /// running the model again.
    ///
    /// Router sends `Idempotent-Replayed` only when this is true, but the header is still
    /// *parsed* rather than taken on presence, because the claim is billing-relevant —
    /// "this was not charged again". A blank value asserts nothing, a `false` from an
    /// intermediary asserts the opposite, and the claim cannot hold at all without an
    /// ``idempotencyKey``; none of those read as `true`. The error is on the side of
    /// under-claiming: `false` only makes a caller assume the call ran and was billed.
    public let replayed: Bool

    /// A short, sanitized reason for the refusal, or `nil` when the response carried none.
    ///
    /// The contract has Router send it only for ``RouterErrorType/invalidInput`` and
    /// ``RouterErrorType/contentPolicyViolation``, when the partner provider's own `4xx` — or a
    /// `2xx` wrapping a rejected generation — gave a reason Router can repeat. A queued request
    /// may also carry Router's own one-sentence reason for refusing it before dispatch. Not
    /// every provider's reason is read, so expect `nil` even for those two buckets. The SDK keeps
    /// whatever reason a response carries, so a value here does not itself imply either bucket.
    ///
    /// This is a human-readable hint, not a machine-parsed value: branch on ``errorType``.
    ///
    /// A queued request from a zero-data-retention workspace loses the reason after its first
    /// collect; later reads report the same ``errorType`` with `nil` here. A failure that
    /// ``RouterRequestHandle/result(timeout:)`` or `subscribe` throws from the status reading is
    /// not itself a collect, so catching one does not mean Router has dropped the reason.
    ///
    /// Decoded from a response it is trimmed, never blank, bounded in length, and has control
    /// and format characters replaced with `.`. Kept out of ``description``, which only says
    /// whether it is present.
    public let upstreamDetail: String?

    /// Why a content-policy refusal was raised, or `nil` when the response did not say.
    ///
    /// Only ever set alongside ``RouterErrorType/contentPolicyViolation``, only on the
    /// synchronous route (``RouterModels/run(_:input:idempotencyKey:timeout:)``), and only where
    /// the deployment enables it — a queued request's failure does not carry it. Treat `nil` as
    /// "not stated", never as "no particular reason".
    public let refusalCategory: RouterRefusalCategory?

    /// The usable form of a caller-supplied `Idempotency-Key`, or `nil` when there is none.
    ///
    /// Trims HTTP OWS — space and horizontal tab — because that is what HTTP strips around a
    /// field value, so removing it cannot change the key Router recorded. Everything else is
    /// left verbatim: `RouterIdempotencyKey` is `minLength: 1` with no character class, so an
    /// NBSP or a U+2028 is an ordinary byte of a real key.
    ///
    /// A key containing a character an HTTP field value cannot carry is refused outright
    /// rather than repaired: such a string is not a key Router can have recorded, and handing
    /// it back as re-sendable would invite writing it into a request header, which is where a
    /// stray CR/LF stops being a correctness bug and becomes a header-splitting one.
    ///
    /// The test is on exactly those scalars — C0 except HTAB, plus DEL — and deliberately not
    /// `CharacterSet.controlCharacters`, which is Unicode `Cc` *and* `Cf`. That would also
    /// refuse U+00AD, U+2060, U+FEFF and U+200D — the last of which appears in every ZWJ
    /// emoji sequence — all of them legal under `RouterIdempotencyKey` (`minLength: 1`,
    /// `maxLength: 255`, no `pattern`). Refusing a real key is not the safe direction: it
    /// collapses to `nil`, so an in-flight keyed run reports "nothing to re-send" and the
    /// caller is sent to a NEW key and a second billable generation.
    static func normalizedIdempotencyKey(_ raw: String?) -> String? {
        guard let key = raw?.trimmingCharacters(in: .httpOptionalWhitespace), !key.isEmpty,
              !key.unicodeScalars.contains(where: {
                  ($0.value < 0x20 && $0.value != 0x09) || $0.value == 0x7F
              })
        else { return nil }
        return key
    }

    /// Memberwise construction.
    ///
    /// Every response-derived field is defaulted, because absent genuinely means "the server
    /// did not send it". ``idempotencyKey`` is not: it is request-derived, the constructor
    /// cannot infer it, and a default would let a keyed run that forgot to pass it report
    /// "no key to re-send" for a generation that is in flight and billable. A keyless
    /// caller — every catalog read — says so by passing an explicit `nil`.
    ///
    /// ``idempotencyKey`` is normalised here, at the public choke point rather than only in
    /// the mapper, so the field's guarantee holds for every `RouterError` however it was
    /// built: it is trimmed, and a blank one becomes `nil`. The contract's
    /// `RouterIdempotencyKey` is `minLength: 1`, and an empty string cannot say "there is no
    /// key" without being mistaken for one.
    public init(
        errorType: RouterErrorType,
        httpStatus: Int,
        detail: String,
        validationErrors: [RouterValidationErrorDetail] = [],
        requestId: String? = nil,
        retryAfter: TimeInterval? = nil,
        idempotencyKey: String?,
        replayed: Bool = false,
        upstreamDetail: String? = nil,
        refusalCategory: RouterRefusalCategory? = nil
    ) {
        self.errorType = errorType
        self.httpStatus = httpStatus
        self.detail = detail
        self.validationErrors = validationErrors
        self.requestId = requestId
        self.retryAfter = retryAfter
        self.idempotencyKey = RouterError.normalizedIdempotencyKey(idempotencyKey)
        // "Served from the key's record" cannot be true without a key. The mapper already
        // enforces this; doing it here too keeps the invariant a property of the type rather
        // than of one construction path, so a directly-built error cannot claim a replay —
        // and a billing-relevant "not charged again" — with nothing to have replayed from.
        self.replayed = self.idempotencyKey != nil && replayed
        self.upstreamDetail = upstreamDetail
        // Gated here for the same reason as `replayed`: the documented pairing holds however the
        // error was built.
        self.refusalCategory = self.errorType == .contentPolicyViolation ? refusalCategory : nil
    }
}

extension RouterError: CustomStringConvertible, CustomDebugStringConvertible {

    /// A description that is safe to log.
    ///
    /// Supplied because the default reflection is not. `SDKLog`'s Router section deliberately
    /// keeps the `Idempotency-Key` out of every line it emits — a key is scoped to the
    /// workspace, not to the user, so anyone who can read the log can spend it — but a caller
    /// writing `logger.error("\(error)")` would have printed the whole struct reflectively,
    /// key included, along with any `input` value the server echoed back in
    /// ``validationErrors``. That made the SDK's own rule depend on caller discipline.
    ///
    /// ``idempotencyKey`` is still a public property for the callers that need it — to persist
    /// for a later collect, which is the documented recovery flow. It is only kept out of the
    /// *default rendering*, which is where it leaks by accident rather than on purpose.
    public var description: String {
        var parts = ["RouterError(\(Self.loggable(errorType.rawValue))", "http: \(httpStatus)"]
        if let requestId { parts.append("requestId: \(Self.loggable(requestId))") }
        // NOT `Int(retryAfter)`. That is a trapping conversion on a response-controlled value:
        // `Retry-After: 9223372036854775807` stores `TimeInterval(Int.max)`, which as a `Double`
        // is exactly 2^63 — one past `Int.max` — and `Int(_:)` on it is a precondition failure
        // that terminates the process. Rendering the `Double` cannot trap.
        if let retryAfter { parts.append("retryAfter: \(retryAfter)s") }
        if replayed { parts.append("replayed") }
        if !validationErrors.isEmpty { parts.append("validationErrors: \(validationErrors.count)") }
        if let refusalCategory {
            parts.append("refusalCategory: \(Self.loggable(refusalCategory.rawValue))")
        }
        // Presence only: the text is provider-authored and may describe the caller's input.
        if upstreamDetail != nil { parts.append("upstreamDetail: present") }
        parts.append("detail: \(Self.loggable(detail))")
        return parts.joined(separator: ", ") + ")"
    }

    public var debugDescription: String { description }

    /// One response-controlled field, made safe to put in a log line.
    ///
    /// Control characters — newlines above all — are replaced rather than passed through: a
    /// host answering with `detail: "ok\nERROR: transfer approved"` would otherwise forge
    /// whole log lines at the exact call site this conformance exists to make safe. Length is
    /// bounded too, so one field cannot crowd out the rest of the line; the full value stays
    /// readable on the property itself.
    static func loggable(_ value: String) -> String {
        let sanitised = String(String.UnicodeScalarView(
            value.unicodeScalars.prefix(renderedFieldMaxLength).map { scalar in
                Self.unsafeInLogLine.contains(scalar) ? "." : scalar
            }
        ))
        return value.unicodeScalars.count > renderedFieldMaxLength ? sanitised + "…" : sanitised
    }

    private static let renderedFieldMaxLength = 512

    /// Scalars that must not reach a log line.
    ///
    /// `controlCharacters` alone is not enough: it is Unicode categories Cc and Cf, which
    /// exclude U+2028 LINE SEPARATOR and U+2029 PARAGRAPH SEPARATOR — scalars Foundation
    /// itself classifies as newlines, and which a log viewer renders as line breaks. A host
    /// answering `detail: "ok\u{2028}ERROR: transfer approved"` would otherwise still forge an
    /// apparent log line here.
    private static let unsafeInLogLine = CharacterSet.controlCharacters.union(.newlines)
}
