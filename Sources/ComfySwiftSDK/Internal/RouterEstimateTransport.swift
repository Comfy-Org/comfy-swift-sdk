import Foundation

/// The transport behind ``RouterModels/estimate(_:input:modelProvider:timeout:)``.
///
/// `POST /v2/models/{provider}/{model}/estimate` prices a body the way Router would dispatch
/// it, without dispatching it: nothing runs and nothing is charged. The contract reserves no
/// `Idempotency-Key` on this route, so there is no key-replay discipline to carry — a re-send is
/// safe because nothing it re-sends was ever billed. That makes this route a safe READ to retry
/// rather than a run to collect, and it shares ``RouterTransport/perform(url:method:body:idempotencyKey:headers:authorization:bypassesCache:deadline:attempts:maximumAttempts:allowsReadBackoff:acceptsResponse:isSuccess:)``
/// with `allowsReadBackoff: true` for exactly the reason the discovery reads do: a `429` or a
/// `503` naming `Retry-After` can simply be asked again.
extension RouterTransport {

    /// `POST /v2/models/{provider}/{model}/estimate`.
    internal func estimateModelCost(
        path: ModelPath,
        body: Data,
        modelProvider: String?,
        timeout: TimeInterval
    ) async throws -> RouterCostEstimate {
        try Self.validateTimeout(timeout)
        let query = try Self.estimateQuery(modelProvider: modelProvider)
        let url = try Self.routeURL(
            baseURL: baseURL,
            template: RouterConstants.estimatePathTemplate,
            path: path,
            query: query
        )
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let response = try await execute(deadline: deadline) { attempts in
            try await self.perform(
                url: url,
                method: "POST",
                body: body,
                idempotencyKey: nil,
                deadline: deadline,
                attempts: attempts,
                allowsReadBackoff: true,
                isSuccess: { $0 == 200 }
            )
        }

        // Never a fake zero: a `200` this SDK cannot read as a quote fails the way an
        // unreadable envelope fails everywhere else in this file, rather than handing back an
        // invented `RouterCostEstimate` that would read as a real, if boring, answer.
        guard let estimate = RouterCostEstimate(json: Self.output(from: response.data)) else {
            throw Self.invalidResponse(route: "estimate", detail: "not a readable cost estimate")
        }
        // The caller decides whether to make a billable run on this figure, so a quote for
        // another model, or for another provider's rate, must not read as this one's.
        guard Self.quotes(estimate, path) else {
            throw Self.invalidResponse(route: "estimate", detail: "a quote for another model")
        }
        guard Self.quotes(estimate, modelProvider: modelProvider) else {
            throw Self.invalidResponse(route: "estimate", detail: "a quote for another provider")
        }
        return estimate
    }

    /// Whether `estimate` names the model `path` addresses.
    ///
    /// Compared in the encoded form ``ModelPath`` holds. Case is ignored because
    /// ``parseModelId(_:)`` leaves the charset to the server, and the quote carries the
    /// canonical, lowercase ID.
    private static func quotes(_ estimate: RouterCostEstimate, _ path: ModelPath) -> Bool {
        guard case .success(let quoted) = checkedModelId(estimate.model) else { return false }
        return quoted.provider.lowercased() == path.provider.lowercased()
            && quoted.model.lowercased() == path.model.lowercased()
    }

    /// The `model_provider` values the contract accepts without naming a provider: each asks for
    /// the model's own one, so there is no specific provider to hold the quote to.
    private static let ownProviderAliases: Set<String> = ["default", "comfy", "comfyui"]

    /// Whether `estimate` is priced on the provider the caller named, when they named one.
    ///
    /// With no `modelProvider`, or one of ``ownProviderAliases``, any provider passes: the
    /// contract lets such a quote name `comfy` rather than a specific provider.
    private static func quotes(_ estimate: RouterCostEstimate, modelProvider: String?) -> Bool {
        guard let requested = modelProvider?.lowercased(),
              !ownProviderAliases.contains(requested) else { return true }
        return estimate.provider.lowercased() == requested
    }
}
