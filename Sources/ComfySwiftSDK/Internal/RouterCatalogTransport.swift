import Foundation

/// The transport behind Comfy Router's two discovery reads: `list` and `schema`.
///
/// An extension on ``RouterTransport`` for the reason the queued routes are one: same host,
/// credential, 401 refresh, redirect refusal and error mapping. Both are plain `GET`s that
/// carry no `Idempotency-Key`, dispatch nothing and bill nothing.
extension RouterTransport {

    /// Stable machine identifier for an `etag` that cannot be sent as `If-None-Match`.
    internal static let invalidEtagReason = "invalid_etag"

    // MARK: - Catalog

    /// `GET /v2/models` — one page.
    internal func catalogPage(
        cursor: String?,
        limit: Int?,
        timeout: TimeInterval
    ) async throws -> RouterModelPage {
        try Self.validateTimeout(timeout)

        var query: [URLQueryItem] = []
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        // Sent as given, out-of-range values included: the server clamps rather than rejects,
        // and reports the size it served.
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }

        let url = try Self.routeURL(
            baseURL: baseURL,
            template: RouterConstants.catalogPathTemplate,
            query: query
        )
        let response = try await discoveryRead(url: url, timeout: timeout) { $0 == 200 }
        return try Self.modelPage(from: response)
    }

    private static func modelPage(from response: RouteResponse) throws -> RouterModelPage {
        let root = output(from: response.data)
        guard let entries = root["data"].arrayValue else {
            throw invalidResponse(route: "catalog", detail: "no data array")
        }
        // Never defaulted: reading a missing `has_more` as `false` would turn a truncated
        // catalog into one that looks complete.
        guard let hasMore = root["has_more"].boolValue else {
            throw invalidResponse(route: "catalog", detail: "no has_more")
        }
        // A cursor on the last page is dropped, and a missing one before it is refused, so a
        // caller paging by hand cannot be sent back round to the first page.
        let nextCursor = hasMore ? root["next_cursor"].stringValue : nil
        guard !hasMore || nextCursor?.isEmpty == false else {
            throw invalidResponse(route: "catalog", detail: "has_more without next_cursor")
        }

        let data = try entries.map(catalogModel(from:))
        return RouterModelPage(
            data: data,
            hasMore: hasMore,
            nextCursor: nextCursor,
            // Required by the contract, but a page without it is still usable.
            limit: root["limit"].intValue ?? data.count,
            requestId: RouterErrorMapping.successMetadata(headers: response.headers).requestId
        )
    }

    /// One catalog entry, or a throw when it does not name an addressable model.
    ///
    /// The identity is strict because callers act on it: `id` must be exactly `provider` and
    /// `model` joined, so an app that allowlists on `provider` and then runs `id` runs the
    /// provider it checked. Everything else is lenient, because nothing is addressed by it.
    private static func catalogModel(from entry: RouterJSON) throws -> RouterCatalogModel {
        guard let id = entry["id"].stringValue,
              let provider = entry["provider"].stringValue,
              let model = entry["model"].stringValue,
              id == "\(provider)/\(model)",
              (try? parseModelId(id)) != nil
        else {
            throw invalidResponse(route: "catalog", detail: "entry without a usable model id")
        }
        return RouterCatalogModel(
            id: id,
            provider: provider,
            model: model,
            billing: entry["billing"],
            schemaEtag: entry["schema_etag"].stringValue,
            isRealtime: entry["realtime"] != .null,
            fields: entry
        )
    }

    // MARK: - Schema

    /// `GET /v2/models/{provider}/{model}/openapi.json`, conditional when `etag` is given.
    internal func modelSchema(
        path: ModelPath,
        etag: String?,
        timeout: TimeInterval
    ) async throws -> RouterSchemaResult {
        try Self.validateTimeout(timeout)
        try Self.validateEtag(etag)

        let url = try Self.routeURL(
            baseURL: baseURL,
            template: RouterConstants.schemaPathTemplate,
            path: path
        )
        let response = try await discoveryRead(
            url: url,
            headers: etag.map { ["If-None-Match": $0] } ?? [:],
            timeout: timeout,
            // A `304` to a read that sent no tag cannot mean "your copy is current", so it is
            // left to the error mapping like any other undeclared status.
            isSuccess: { $0 == 200 || ($0 == 304 && etag != nil) }
        )

        let requestId = RouterErrorMapping.successMetadata(headers: response.headers).requestId
        let served = response.http.value(forHTTPHeaderField: "ETag")?
            .trimmingCharacters(in: .httpOptionalWhitespace)
        let servedEtag = served?.isEmpty == false ? served : nil

        if response.http.statusCode == 304 {
            // The `304` confirmed the tag that was sent, so an intermediary that strips the
            // header must not cost the caller their tag.
            return RouterSchemaResult(
                document: nil, data: nil, etag: servedEtag ?? etag, requestId: requestId
            )
        }

        let document = Self.output(from: response.data)
        guard document.objectValue != nil else {
            throw Self.invalidResponse(route: "schema", detail: "not a readable JSON object")
        }
        return RouterSchemaResult(
            document: document, data: response.data, etag: servedEtag, requestId: requestId
        )
    }

    /// Refuses a tag that would reach the wire as something else: a blank one is no condition at
    /// all, and a control character is a header-injection shape.
    private static func validateEtag(_ etag: String?) throws {
        guard let etag else { return }
        let scalars = etag.unicodeScalars
        guard scalars.contains(where: { $0 != " " }),
              scalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
            SDKLog.routerRejectedBeforeSend(reason: invalidEtagReason)
            throw ComfyError.serverRejected(reason: .other(invalidEtagReason))
        }
    }

    // MARK: - One read

    private func discoveryRead(
        url: URL,
        headers: [String: String] = [:],
        timeout: TimeInterval,
        isSuccess: @escaping @Sendable (Int) -> Bool
    ) async throws -> RouteResponse {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        return try await execute(deadline: deadline) { attempts in
            try await self.perform(
                url: url,
                method: "GET",
                body: nil,
                idempotencyKey: nil,
                headers: headers,
                // These are the only Router responses that declare `Cache-Control`. Left to the
                // session's `URLCache`, one could be answered from disk — including, since the
                // cache is keyed by URL, with the catalog another credential was served.
                cachePolicy: .reloadIgnoringLocalCacheData,
                deadline: deadline,
                attempts: attempts,
                // A `503` that names a `Retry-After` is safe to repeat: this is a read.
                allowsReadBackoff: true,
                isSuccess: isSuccess
            )
        }
    }
}
