import os
import Foundation

internal typealias SDKLogSink = @Sendable (_ category: String, _ message: String) -> Void

internal enum SDKLog {

    private static let transportLogger = Logger(
        subsystem: "org.comfy.ComfySwiftSDK",
        category: "transport"
    )
    private static let websocketLogger = Logger(
        subsystem: "org.comfy.ComfySwiftSDK",
        category: "websocket"
    )
    private static let pollingLogger = Logger(
        subsystem: "org.comfy.ComfySwiftSDK",
        category: "polling"
    )
    private static let routerLogger = Logger(
        subsystem: "org.comfy.ComfySwiftSDK",
        category: "router"
    )
    private static let configurationLogger = Logger(
        subsystem: "org.comfy.ComfySwiftSDK",
        category: "configuration"
    )

    nonisolated(unsafe) internal static var _testSink: SDKLogSink?

    internal static func overrideSink(_ sink: @escaping SDKLogSink) {
        _testSink = sink
    }

    internal static func resetSink() {
        _testSink = nil
    }

    private static func emit(
        category: String,
        logger: Logger,
        _ message: @escaping @autoclosure () -> String
    ) {
        let msg = message()
        if let sink = _testSink {
            sink(category, msg)
            return
        }
        logger.error("\(msg, privacy: .public)")
    }

    internal static func transportPOSIXTranslated(code: Int32) {
        emit(
            category: "transport",
            logger: transportLogger,
            "translate: POSIX socket-drop posix=\(code)"
        )
    }

    internal static func transportUnknownFallback(errorType: String) {
        emit(
            category: "transport",
            logger: transportLogger,
            "translate: unknown error type=\(errorType)"
        )
    }

    internal static func wsOutputBuildFailed(error: ComfyError, jobId: String) {
        emit(
            category: "websocket",
            logger: websocketLogger,
            "ws.output-build failed: \(comfyErrorCaseName(error)) job=\(jobId)"
        )
    }

    internal static func wsReadLoopError(
        error: ComfyError,
        jobId: String,
        handingOffToPolling: Bool
    ) {
        let decision = handingOffToPolling ? "→polling-handoff" : "→failed"
        emit(
            category: "websocket",
            logger: websocketLogger,
            "ws.read-loop error: \(comfyErrorCaseName(error)) job=\(jobId) decision=\(decision)"
        )
    }

    internal static func wsExecutionError(jobId: String) {
        emit(
            category: "websocket",
            logger: websocketLogger,
            "ws.execution-error frame received job=\(jobId)"
        )
    }

    internal static func pollingOutputAssemblyFailed(error: ComfyError, jobId: String) {
        emit(
            category: "polling",
            logger: pollingLogger,
            "polling.output-assembly failed: \(comfyErrorCaseName(error)) job=\(jobId)"
        )
    }

    internal static func pollingGaveUp(error: ComfyError, jobId: String) {
        emit(
            category: "polling",
            logger: pollingLogger,
            "polling.gave-up: \(comfyErrorCaseName(error)) job=\(jobId)"
        )
    }

    internal static func pollingEmptyOutputExhausted(jobId: String) {
        emit(
            category: "polling",
            logger: pollingLogger,
            "polling.empty-output-exhausted job=\(jobId)"
        )
    }

    /// A `usageSource` that cannot be sent, so the client goes out unattributed. Takes no value:
    /// the rejected text is the caller's and must not reach a public log line.
    internal static func usageSourceIgnored() {
        emit(
            category: "configuration",
            logger: configurationLogger,
            "usageSource ignored: must be 1 to \(ComfySDKInfo.maxUsageSourceBytes) bytes of printable ASCII with no spaces"
        )
    }

    // MARK: - Comfy Router
    //
    // Nothing below ever takes the `Idempotency-Key`, the request body, the response body or
    // a credential as a parameter, so none of them can reach a log line: the Router surface
    // logs only a status, a spec-declared error bucket, and a retry delay. The key in
    // particular is deliberately absent — it is the caller's billing-idempotence token, and a
    // shared workspace keyspace makes a logged key usable by anyone who can read the log.

    /// One collect-loop resend: a `409`/`429`/`504` the contract pairs with a `Retry-After`,
    /// about to be re-sent under the same key after `retryAfter` seconds.
    internal static func routerCollectRetry(
        status: Int,
        errorType: RouterErrorType,
        retryAfter: TimeInterval
    ) {
        emit(
            category: "router",
            logger: routerLogger,
            "router.run collect-retry status=\(status) type=\(loggableType(errorType)) "
                // NOT `Int(retryAfter)`. `retryAfter` is an unconstrained `TimeInterval` read
                // from a response-controlled `Retry-After`, and the `Double`->`Int` conversion
                // TRAPS above `Int.max` — terminating the process. It is unreachable today only
                // because `collect` calls this after the fit check has bounded `delay`, which is
                // a guarantee living in the caller rather than here.
                + "retryAfter=\(retryAfter)s"
        )
    }

    /// A Router run that ended on a `RouterError` — the terminal refusals, and the collectable
    /// ones whose `Retry-After` did not fit inside the caller's remaining deadline.
    internal static func routerRunFailed(status: Int, errorType: RouterErrorType) {
        emit(
            category: "router",
            logger: routerLogger,
            "router.run failed status=\(status) type=\(loggableType(errorType))"
        )
    }

    /// A realtime upgrade the server answered with something other than a `101`.
    internal static func routerRealtimeRefused(status: Int, errorType: RouterErrorType) {
        emit(
            category: "router",
            logger: routerLogger,
            "router.realtime refused status=\(status) type=\(loggableType(errorType))"
        )
    }

    /// One status poll that failed transiently and will be retried on the next schedule tick.
    ///
    /// Distinct from ``routerCollectRetry(status:errorType:retryAfter:)`` because nothing is
    /// being re-sent under a key here: the status route is an unkeyed `GET`, and this line is
    /// the only record that a watch lost a poll and kept going. The cause is named by its
    /// `ComfyError` case — plus the status and bucket when the poll was refused by the server —
    /// and never by the underlying error's text, which can carry a host or a server message.
    internal static func routerPollRetry(error: ComfyError, retryAfter: TimeInterval) {
        let cause: String
        if case .router(let routerError) = error {
            cause = "status=\(routerError.httpStatus) type=\(loggableType(routerError.errorType))"
        } else {
            cause = comfyErrorCaseName(error)
        }
        emit(
            category: "router",
            logger: routerLogger,
            // NOT `Int(retryAfter)` — see `routerCollectRetry`. The value is bounded by the
            // caller's fit check rather than by anything here.
            "router.request poll-retry: \(cause) retryAfter=\(retryAfter)s"
        )
    }

    /// A queued request that reached a terminal state carrying a failure bucket.
    ///
    /// Distinct from ``routerRunFailed(status:errorType:)`` because the HTTP call SUCCEEDED —
    /// a `200` status read — and the failure is in what it reported. Logging it as a failed run
    /// with a status of 200 would put a contradiction in the log for anyone reading it later.
    internal static func routerRequestCompletedWithError(errorType: RouterErrorType) {
        emit(
            category: "router",
            logger: routerLogger,
            "router.request completed with failure type=\(loggableType(errorType))"
        )
    }

    /// A Comfy Router queue or discovery response whose envelope did not carry the field the
    /// contract declares. `route` and `detail` are the SDK's own fixed strings, never response text.
    internal static func routerInvalidResponse(route: String, detail: String) {
        emit(
            category: "router",
            logger: routerLogger,
            "router.\(route) invalid response: \(detail)"
        )
    }

    /// The bucket name that is safe to put in a log line.
    ///
    /// Every known bucket is a closed set declared in the vendored spec, so its wire value is
    /// the SDK's own text. ``RouterErrorType/unknown(_:)`` is not: it carries whatever the
    /// response's `X-Comfy-Error-Type` header — or the body's `error_type` — said, verbatim and
    /// unbounded, and both call sites above emit at `privacy: .public`. Folding it to a fixed
    /// string keeps response-controlled text out of the log while leaving the raw value on
    /// ``RouterError/errorType`` for callers that want to report it.
    private static func loggableType(_ errorType: RouterErrorType) -> String {
        if case .unknown = errorType { return "unknown" }
        return errorType.rawValue
    }

    /// A run refused before any request went out — a malformed model ID, an `Idempotency-Key`
    /// the contract cannot carry, a `timeout` that bounds nothing, or a base URL this SDK will
    /// not post a credential to. `reason` is one of the SDK's own stable identifiers, never
    /// caller text and never the rejected value.
    internal static func routerRejectedBeforeSend(reason: String) {
        emit(
            category: "router",
            logger: routerLogger,
            "router.run rejected before send: \(reason)"
        )
    }

    /// The stable case vocabulary the log lines use. `internal` rather than `private` so
    /// `ComfyError.description` can be asserted to lead with the same label — a reader
    /// correlating a log line with a rendered error should not have to know two spellings.
    internal static func comfyErrorCaseName(_ error: ComfyError) -> String {
        switch error {
        case .authInvalid:        return "ComfyError.authInvalid"
        case .authExpired:        return "ComfyError.authExpired"
        case .authStateMismatch:  return "ComfyError.authStateMismatch"
        case .authCancelled:      return "ComfyError.authCancelled"
        case .authCodeRejected:   return "ComfyError.authCodeRejected"
        case .network:            return "ComfyError.network"
        case .offline:            return "ComfyError.offline"
        case .timeout:            return "ComfyError.timeout"
        case .serverRejected:     return "ComfyError.serverRejected"
        case .contentFiltered:    return "ComfyError.contentFiltered"
        case .jobFailed:          return "ComfyError.jobFailed"
        case .rateLimited:        return "ComfyError.rateLimited"
        case .cancelled:          return "ComfyError.cancelled"
        case .router:             return "ComfyError.router"
        case .unknown:            return "ComfyError.unknown"
        }
    }
}
