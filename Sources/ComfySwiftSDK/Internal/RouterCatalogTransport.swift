import Foundation

/// The transport behind Comfy Router's discovery reads: `list`, `schema`, and the single-model
/// entry a realtime session is planned from.
///
/// An extension on ``RouterTransport`` for the reason the queued routes are one: same host,
/// credential, 401 refresh, redirect refusal and error mapping. All are plain `GET`s that
/// carry no `Idempotency-Key`, dispatch nothing and bill nothing.
extension RouterTransport {

    /// Stable machine identifier for an `etag` that cannot be sent as `If-None-Match`.
    internal static let invalidEtagReason = "invalid_etag"

    /// Stable machine identifier for a `cursor` that names no page: empty, or longer than the
    /// contract allows.
    internal static let invalidCursorReason = "invalid_cursor"

    /// The contract's `RouterPageCursor` maximum.
    private static let cursorMaxLength = 512

    /// The contract declares no maximum for a tag; its own are 66 characters.
    private static let etagMaxLength = 512

    /// The contract's page size when a request names none.
    internal static let defaultPageSize = 20

    /// The contract's maximum page size, which bounds what one empty page can count for.
    internal static let maximumPageSize = 100

    /// How many entries' worth of empty pages in a row one walk follows before it gives up. An
    /// empty page is legal mid-walk, but it yields nothing, so the caller's loop body never runs
    /// and cannot `break`. Counted in entries, not pages, so a small `limit` does not end a walk
    /// that a larger one would finish. Each page counts for the size the walk asked for, never
    /// the size the server reports, so a server cannot stretch the run.
    internal static let maximumConsecutiveSkippedEntries = 32 * maximumPageSize

    /// How many pages one walk reads in total, so a server that never ends its catalog cannot
    /// keep a caller that collects the whole walk sending requests forever. Far above any real
    /// catalog, even at one model a page.
    internal static let maximumPagesPerWalk = 10_000

    // MARK: - Catalog

    /// `GET /v2/models` — one page.
    internal func catalogPage(
        cursor: String?,
        limit: Int?,
        timeout: TimeInterval
    ) async throws -> RouterModelPage {
        try Self.validateTimeout(timeout)
        try Self.validateCursor(cursor)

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
        guard !hasMore || nextCursor.map(isUsableCursor) == true else {
            throw invalidResponse(route: "catalog", detail: "has_more without a usable next_cursor")
        }

        return RouterModelPage(
            data: try entries.map(catalogModel(from:)),
            hasMore: hasMore,
            nextCursor: nextCursor,
            // Required by the contract, but a page without it is still usable. Never guessed from
            // the entry count, which a short or empty page makes wrong.
            limit: root["limit"].intValue.flatMap { $0 >= 1 ? $0 : nil },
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
              case .success = checkedModelId(id)
        else {
            throw invalidResponse(route: "catalog", detail: "entry without a usable model id")
        }
        return RouterCatalogModel(
            id: id,
            provider: provider,
            model: model,
            billing: entry["billing"],
            schemaEtag: usableEtag(entry["schema_etag"].stringValue),
            isRealtime: entry["realtime"].objectValue != nil,
            fields: entry
        )
    }

    /// `GET /v2/models/{provider}/{model}` — one model's whole catalog entry.
    ///
    /// - Parameter authorization: Credential headers to send instead of the client's current ones.
    ///   A `401` to them is thrown as ``ComfyError/authInvalid``, with no refresh here.
    internal func modelEntry(
        path: ModelPath,
        authorization: [String: String]? = nil,
        timeout: TimeInterval
    ) async throws -> RouterJSON {
        try Self.validateTimeout(timeout)
        let url = try Self.routeURL(
            baseURL: baseURL,
            template: RouterConstants.modelPathTemplate,
            path: path
        )
        let response = try await discoveryRead(
            url: url, authorization: authorization, timeout: timeout
        ) { $0 == 200 }
        let entry = Self.output(from: response.data)
        guard entry.objectValue != nil else {
            throw Self.invalidResponse(route: "model", detail: "not a readable JSON object")
        }
        return entry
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
        let servedEtag = Self.usableEtag(
            response.http.value(forHTTPHeaderField: "ETag")?
                .trimmingCharacters(in: .httpOptionalWhitespace)
        )

        if response.http.statusCode == 304 {
            // The `304` confirmed the tag that was sent, so an intermediary that strips the
            // header must not cost the caller their tag.
            return RouterSchemaResult(
                document: nil, data: nil, etag: servedEtag ?? etag, requestId: requestId
            )
        }

        let utf8 = RouterErrorMapping.utf8JSON(from: response.data)
        guard let parsed = try? JSONSerialization.jsonObject(with: utf8),
              parsed is [String: Any] else {
            throw Self.invalidResponse(route: "schema", detail: "not a readable JSON object")
        }
        // `RouterJSON` cannot safely hold a document nested past this limit, but such a document
        // is still valid, so it reads as `.null` and `data` carries it. Nesting too deep for
        // `JSONSerialization` itself (about 512 levels) has already been refused above.
        let isTooDeep = RouterErrorMapping.exceedsDepth(
            utf8, limit: RouterErrorMapping.parsedBodyMaxDepth
        )
        return RouterSchemaResult(
            document: isTooDeep ? .null : RouterJSON(any: parsed),
            data: response.data,
            etag: servedEtag,
            requestId: requestId
        )
    }

    // MARK: - Validation

    /// Refuses a cursor that names no page. An empty one is refused rather than read as "from the
    /// start", which would send a caller paging by hand back round to the first page.
    private static func validateCursor(_ cursor: String?) throws {
        guard let cursor, !isUsableCursor(cursor) else { return }
        SDKLog.routerRejectedBeforeSend(reason: invalidCursorReason)
        throw ComfyError.serverRejected(reason: .other(invalidCursorReason))
    }

    private static func isUsableCursor(_ cursor: String) -> Bool {
        (1...cursorMaxLength).contains(cursor.unicodeScalars.count)
    }

    private static func validateEtag(_ etag: String?) throws {
        guard let etag, usableEtag(etag) == nil else { return }
        SDKLog.routerRejectedBeforeSend(reason: invalidEtagReason)
        throw ComfyError.serverRejected(reason: .other(invalidEtagReason))
    }

    /// `etag` when it is exactly one entity tag — a quoted string, optionally `W/`-prefixed —
    /// and `nil` otherwise.
    ///
    /// `*` and a list of tags are valid `If-None-Match` values but not tags: a `304` to either
    /// does not say which document is current. The same rule reads the tags a server sends, so
    /// every tag the SDK hands out is one it accepts back.
    private static func usableEtag(_ etag: String?) -> String? {
        guard let etag, etag.unicodeScalars.count <= etagMaxLength else { return nil }
        let quoted = etag.hasPrefix("W/") ? etag.dropFirst(2) : etag[...]
        guard quoted.count >= 2, quoted.first == "\"", quoted.last == "\"",
              quoted.dropFirst().dropLast().unicodeScalars.allSatisfy({
                  (0x21...0x7E).contains($0.value) && $0 != "\""
              }) else { return nil }
        return etag
    }

    // MARK: - One read

    private func discoveryRead(
        url: URL,
        headers: [String: String] = [:],
        authorization: [String: String]? = nil,
        timeout: TimeInterval,
        isSuccess: @escaping @Sendable (Int) -> Bool
    ) async throws -> RouteResponse {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let read: @Sendable (AttemptCounter) async throws -> RouteResponse = { attempts in
            try await self.perform(
                url: url,
                method: "GET",
                body: nil,
                idempotencyKey: nil,
                headers: headers,
                authorization: authorization,
                // These are the only Router responses that declare `Cache-Control`. Left to the
                // session's `URLCache`, one could be stored on disk and answered from there —
                // including, since the cache is keyed by URL, to another credential.
                bypassesCache: true,
                deadline: deadline,
                attempts: attempts,
                // A `503` that names a `Retry-After` is safe to repeat: this is a read.
                allowsReadBackoff: true,
                isSuccess: isSuccess
            )
        }
        guard authorization != nil else { return try await execute(deadline: deadline, read) }
        // Not `execute`: its refresh would re-send the same refused headers.
        let attempts = AttemptCounter()
        return try await Self.withWallClockDeadline(deadline) { try await read(attempts) }
    }
}
