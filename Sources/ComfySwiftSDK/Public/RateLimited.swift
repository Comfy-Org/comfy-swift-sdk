import Foundation

/// A `rate_limited` refusal, in one shape for both of the SDK's surfaces.
///
/// The workflow surface throws ``ComfyError/rateLimited(retryAfter:)`` and the Router surface
/// throws ``ComfyError/router(_:)`` with ``RouterErrorType/rateLimited``. Read
/// ``ComfyError/rateLimit`` to get this type from either one:
///
/// ```swift
/// do {
///     let result = try await client.models.run(modelId, input: input)
/// } catch let error as ComfyError {
///     guard let limit = error.rateLimit else { throw error }
///     showRateLimited(retryAfter: limit.retryAfter)   // nil means no delay was advised
/// }
/// ```
///
/// This is a view over the thrown error. The SDK itself never throws it, so catch
/// ``ComfyError`` rather than `RateLimited`.
public struct RateLimited: Error, Sendable, Equatable {

    /// How long the server asked the caller to wait, in seconds, or `nil` when it sent no usable
    /// delta-seconds `Retry-After`.
    ///
    /// Always a whole number of seconds from 1 to 604,800 (seven days) when present, on both
    /// surfaces. An absent or unusable delay is never reported as `0`, so `nil` means "no advice"
    /// and not "retry now": choose a backoff of your own.
    public let retryAfter: TimeInterval?

    /// The Router call's `X-Comfy-Request-Id`, the id to quote in a support request, or `nil`
    /// when the response carried none. Always `nil` for the workflow surface, whose
    /// ``ComfyError/rateLimited(retryAfter:)`` carries no request id.
    public let requestId: String?

    /// Creates a value. A `retryAfter` that is not a whole number of seconds from 1 to 604,800
    /// becomes `nil`.
    public init(retryAfter: TimeInterval?, requestId: String? = nil) {
        // The workflow surface parses `Retry-After` as a `Double` with no ceiling, so `1e300`
        // reaches here and would trap a caller converting it to nanoseconds. `Int(exactly:)`
        // answers `nil`, rather than trapping, for a fraction, an infinity, a NaN or a value too
        // wide for `Int`.
        self.retryAfter = retryAfter
            .flatMap { Int(exactly: $0) }
            .flatMap { RouterErrorMapping.ordinaryBackoffBounds.contains($0) ? TimeInterval($0) : nil }
        self.requestId = requestId
    }
}

extension RateLimited: CustomStringConvertible, CustomDebugStringConvertible {

    /// A description that is safe to log: the response-controlled ``requestId`` is stripped of
    /// control characters and limited in length. Read the property for the full value.
    public var description: String {
        let delay = retryAfter.map { "\($0)s" } ?? "nil"
        let id = requestId.map { LogSafeText.bounded($0) } ?? "nil"
        return "RateLimited(retryAfter: \(delay), requestId: \(id))"
    }

    public var debugDescription: String { description }
}

extension ComfyError {

    /// This error as a ``RateLimited`` when it is a `rate_limited` refusal from either surface,
    /// otherwise `nil`.
    ///
    /// Non-`nil` for ``rateLimited(retryAfter:)`` and for ``router(_:)`` whose
    /// ``RouterError/errorType`` is ``RouterErrorType/rateLimited``. The other Router buckets
    /// that share HTTP `429`, ``RouterErrorType/concurrencyLimitExceeded`` and
    /// ``RouterErrorType/queueBacklogFull``, read `nil`: they clear when the caller's own calls
    /// finish, not when a time window rolls over.
    ///
    /// The Router error's other fields, such as ``RouterError/detail`` and
    /// ``RouterError/idempotencyKey``, stay on the original error.
    public var rateLimit: RateLimited? {
        switch self {
        case let .rateLimited(retryAfter):
            return RateLimited(retryAfter: retryAfter)
        case let .router(error) where error.errorType == .rateLimited:
            return RateLimited(retryAfter: error.retryAfter, requestId: error.requestId)
        default:
            return nil
        }
    }
}
