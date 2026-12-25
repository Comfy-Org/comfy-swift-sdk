import Foundation

/// Following a model run that Router handed to its queue instead of answering in place.
///
/// The run route answers such a call `202` with the queue submit's own body. Everything after
/// that is the existing queue reads — status, then result — so this file only decides whether a
/// `202` is a handoff and stitches the two halves into one ``RouterRunResult``.
extension RouterTransport {

    /// The RFC 7240 preference `run(respondAsync: true)` sends, and the name Router echoes on
    /// `Preference-Applied` when it honoured it.
    internal static let respondAsyncPreference = "respond-async"

    /// How the run `POST` was answered.
    internal enum RunAnswer: Sendable {
        /// The model's output, on this connection.
        case finished(RouterRunResult)
        /// The queue has the run.
        case handedOff(RunHandoff)
    }

    /// A `202` this SDK follows, with the facts that belong to the run request itself.
    internal struct RunHandoff: Sendable {
        /// The queue's id for the run, verbatim.
        let queueRequestId: String
        /// ``queueRequestId`` percent-encoded as one path segment.
        let encodedQueueRequestId: String
        let queuePosition: Int?
        /// The cost quote on the `202`, or `nil` when it carried none this SDK can read.
        let estimate: RouterCostEstimate?
        /// The `X-Comfy-Request-Id` of the `202`, or `nil` when it carried none.
        let runRequestId: String?
        /// Whether the `202` was itself a replay of an earlier handoff under the same key.
        let replayed: Bool
    }

    /// The handoff a `202` describes, or `nil` when it is not one this SDK can follow.
    ///
    /// Two signals make a `202` a handoff: `Preference-Applied` naming `respond-async`, or
    /// `Idempotent-Replayed`, which is an earlier handoff answering a re-send under its key and
    /// need not echo a preference that re-send did not state. Neither depends on whether this
    /// call opted in: the queue has the run either way, and refusing would strand it.
    ///
    /// The body's `status_url`, `response_url` and `cancel_url` are ignored. Only the id is read,
    /// and it is held to the same guard as a submit's, because every later request built from it
    /// carries the credential.
    internal static func runHandoff(headers: [String: String], body: Data) -> RunHandoff? {
        let metadata = RouterErrorMapping.successMetadata(headers: headers)
        let applied = headers.contains { name, value in
            name.lowercased() == "preference-applied" && namesRespondAsync(value)
        }
        guard applied || metadata.replayed,
              let root = RouterErrorMapping.jsonObject(from: body),
              let queueRequestId = root["request_id"].stringValue,
              let encoded = try? validatedRequestId(queueRequestId)
        else { return nil }

        return RunHandoff(
            queueRequestId: queueRequestId,
            encodedQueueRequestId: encoded,
            queuePosition: root["queue_position"].intValue,
            estimate: RouterCostEstimate(json: root["estimate"]),
            runRequestId: metadata.requestId,
            replayed: metadata.replayed
        )
    }

    /// Whether a `Preference-Applied` value names `respond-async`.
    ///
    /// Read as RFC 7240 writes it: a comma-separated list of case-insensitive names, each of
    /// which may carry a value or parameters. A value may be a quoted string, so separators count
    /// only outside quotes — `foo="x, respond-async"` applies `foo` and nothing else.
    internal static func namesRespondAsync(_ headerValue: String) -> Bool {
        var names: [String] = []
        var name = ""
        var isInName = true
        var isQuoted = false
        var isEscaped = false

        for scalar in headerValue.unicodeScalars {
            if isQuoted {
                if isEscaped {
                    isEscaped = false
                } else if scalar == "\\" {
                    isEscaped = true
                } else if scalar == "\"" {
                    isQuoted = false
                }
                continue
            }
            switch scalar {
            case "\"":
                isQuoted = true
            case ",":
                names.append(name)
                name = ""
                isInName = true
            case ";", "=":
                isInName = false
            default:
                if isInName { name.unicodeScalars.append(scalar) }
            }
        }
        names.append(name)

        return names.contains {
            $0.trimmingCharacters(in: .httpOptionalWhitespace).lowercased() == respondAsyncPreference
        }
    }

    /// Polls a handed-off run to its native result, inside what is left of the run's budget.
    ///
    /// Must be called after the run `POST`'s own `withAuthRetry` has returned: each read here
    /// refreshes and re-sends itself on a `401`, and nesting them inside the `POST`'s would let
    /// that `401` re-send the billable request.
    ///
    /// Nothing is cancelled server-side on any path out. When time runs out the run is still the
    /// queue's, so the caller gets the handle that collects it. The same goes for a new sign-in, a
    /// token store error or an unusable refresh answer that stops a read. A cancelled caller gets
    /// ``ComfyError/cancelled``.
    internal func followHandoff(
        _ handoff: RunHandoff,
        path: ModelPath,
        model: String,
        idempotencyKey: String,
        deadline: ContinuousClock.Instant
    ) async throws -> RouterRunResult {
        func detached() -> ComfyError {
            ComfyError.unknown(underlying: RouterRequestDetached(
                handle: RouterRequestHandle(
                    requestId: handoff.queueRequestId,
                    model: model,
                    queuePosition: handoff.queuePosition,
                    idempotencyKey: idempotencyKey,
                    estimate: handoff.estimate,
                    path: path,
                    encodedRequestId: handoff.encodedQueueRequestId,
                    transport: self
                ),
                cancellationError: nil
            ))
        }

        do {
            // Makes its first poll even when the `POST` spent the whole budget.
            try await pollUntilTerminal(
                path: path,
                requestId: handoff.queueRequestId,
                encodedRequestId: handoff.encodedQueueRequestId,
                deadline: deadline,
                throwsOnCompletionFailure: true,
                onEvent: nil
            )
        } catch {
            // The poll loop retries every transient failure until the deadline, so one coming
            // out of it means time ran out — whether the last poll was answered or not.
            guard !Self.callerCancelled(error) else { throw ComfyError.cancelled }
            guard !Self.leavesRunCollectable(error) else { throw detached() }
            throw Self.stamping(idempotencyKey, on: error)
        }

        let collected: RouterRunResult
        do {
            collected = try await requestResult(
                path: path,
                encodedRequestId: handoff.encodedQueueRequestId,
                idempotencyKey: idempotencyKey,
                // Floored for the reason ``resultFetchMinimumBudget`` gives: the run is finished
                // and billed, and this leg is its download.
                deadline: max(
                    deadline,
                    ContinuousClock.now.advanced(by: .seconds(Self.resultFetchMinimumBudget))
                )
            )
        } catch {
            // The run is finished and billed, and asking again may well answer, so a dropped
            // download hands over the handle just as an exhausted poll does.
            guard !Self.callerCancelled(error) else { throw ComfyError.cancelled }
            guard !Self.leavesRunCollectable(error) else { throw detached() }
            throw Self.stamping(idempotencyKey, on: error)
        }

        // The output is the result fetch's; the identity is the run request's. A `202` that
        // named no request id reports none, rather than passing the fetch's id off as the run's.
        return RouterRunResult(
            data: collected.data,
            output: collected.output,
            requestId: handoff.runRequestId,
            idempotencyKey: idempotencyKey,
            replayed: handoff.replayed,
            handedOff: true
        )
    }

    /// Whether a queue read that ended in `error` should hand the caller of `run` the handle.
    private static func leavesRunCollectable(_ error: any Error) -> Bool {
        stoppedOnlyTheWait(error) || transientPollFailure(error) != nil
    }

    /// Whether the caller was cancelled while a queue read was being stopped by `error`. The caller
    /// asked to stop, so that wins over whatever else ended the read.
    internal static func callerCancelled(_ error: any Error) -> Bool {
        guard Task.isCancelled else { return false }
        if case .cancelled? = error as? ComfyError { return true }
        return isLocalFailure(error)
    }

    /// Whether `error` stopped a queue read on this side, saying nothing about the request itself:
    /// a ``ComfyError/cancelled`` the caller did not ask for, which is how a new sign-in stops a
    /// read, or a local failure. The bare error would name neither the request nor a minted key.
    internal static func stoppedOnlyTheWait(_ error: any Error) -> Bool {
        guard !Task.isCancelled else { return false }
        if case .cancelled? = error as? ComfyError { return true }
        return isLocalFailure(error)
    }

    /// A ``ComfyError/unknown(underlying:)`` that did not come from the queue: a token store error,
    /// or a token refresh whose answer could not be used. A queue response that breaks the contract
    /// is not one.
    private static func isLocalFailure(_ error: any Error) -> Bool {
        guard case .unknown(let underlying)? = error as? ComfyError else { return false }
        return !(underlying is RouterInvalidResponseError)
    }

    /// `error` with the run's key on it when it is a ``RouterError``.
    ///
    /// The queue reads are unkeyed and so report none, but every ``RouterError`` out of `run`
    /// names the key it ran under, and re-running under that key collects this same run.
    private static func stamping(_ idempotencyKey: String, on error: any Error) -> any Error {
        guard case ComfyError.router(let routerError) = error else { return error }
        return ComfyError.router(RouterError(
            errorType: routerError.errorType,
            httpStatus: routerError.httpStatus,
            detail: routerError.detail,
            validationErrors: routerError.validationErrors,
            requestId: routerError.requestId,
            retryAfter: routerError.retryAfter,
            idempotencyKey: idempotencyKey,
            replayed: routerError.replayed,
            upstreamDetail: routerError.upstreamDetail,
            refusalCategory: routerError.refusalCategory
        ))
    }
}
