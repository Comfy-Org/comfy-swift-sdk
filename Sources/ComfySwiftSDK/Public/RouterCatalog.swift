import Foundation

/// One entry in the Comfy Router model catalog.
///
/// ``id`` is what every other call on ``RouterModels`` takes: hand it straight to
/// ``RouterModels/schema(_:etag:timeout:)``, or — unless ``isRealtime`` — to
/// ``RouterModels/run(_:input:modelProvider:strictMode:fallbackProvider:idempotencyKey:timeout:)``.
public struct RouterCatalogModel: Sendable, Equatable, Hashable, Identifiable {

    /// The canonical `{provider}/{model}` model ID.
    public let id: String

    /// The partner the model belongs to — the first segment of ``id``.
    public let provider: String

    /// The model within that provider — the second segment of ``id``.
    public let model: String

    /// Billing facts worth knowing before a call — never prices.
    ///
    /// Today this holds `charges_on_policy_rejection`. Carried as navigable JSON rather than a
    /// type, so a field the server adds is readable without an SDK release. ``RouterJSON/null``
    /// when the entry carried none.
    public let billing: RouterJSON

    /// The current `ETag` of this model's schema document, when the server reported one.
    ///
    /// Pass it as `etag:` to ``RouterModels/schema(_:etag:timeout:)``, or compare it with the
    /// value seen last time to learn whether the schema changed without fetching it. `nil` is
    /// not a schema change: it means the server named no usable tag for this response.
    public let schemaEtag: String?

    /// Whether this is a realtime model, which is opened as a session rather than run.
    ///
    /// The run route refuses a realtime model's ID with ``RouterErrorType/modelNotFound``, so
    /// leave these out of a picker that feeds `run`. The connection details are in
    /// ``fields`` under `realtime`.
    public let isRealtime: Bool

    /// The whole entry as the server sent it, including any field this type does not name.
    public let fields: RouterJSON

    /// Hashes the ID alone, which is consistent with `==`: equal entries have equal IDs.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// One page of the Comfy Router model catalog, as ``RouterModelList/page()`` returns it.
public struct RouterModelPage: Sendable, Equatable {

    /// The models on this page.
    public let data: [RouterCatalogModel]

    /// Whether another page exists. This is the only end-of-catalog signal: a short or empty
    /// ``data`` can appear mid-walk.
    public let hasMore: Bool

    /// The cursor for the next page. Never `nil` while ``hasMore`` is `true`, and always `nil`
    /// once it is `false`.
    ///
    /// Opaque, and only meaningful for the walk it came from — do not parse or persist it.
    public let nextCursor: String?

    /// The page size the server served, which is smaller than the one asked for when that was
    /// above the server's maximum. `nil` when the server did not report one.
    public let limit: Int?

    /// The `X-Comfy-Request-Id` of this read — the id to quote in a support request.
    public let requestId: String?
}

/// The Comfy Router model catalog, as ``RouterModels/list(cursor:limit:timeout:)`` returns it.
///
/// Iterate it to walk every page, or call ``page()`` to read exactly one. Nothing is requested
/// until you do either, and each `for` loop starts a fresh walk.
///
/// ```swift
/// for try await model in client.models.list() where !model.isRealtime {
///     print(model.id)
/// }
/// ```
public struct RouterModelList: AsyncSequence, Sendable {
    public typealias Element = RouterCatalogModel

    private let transport: RouterTransport
    private let cursor: String?
    private let limit: Int?
    private let timeout: TimeInterval
    private let maximumPages: Int

    internal init(
        transport: RouterTransport,
        cursor: String?,
        limit: Int?,
        timeout: TimeInterval,
        maximumPages: Int = RouterTransport.maximumPagesPerWalk
    ) {
        self.transport = transport
        self.cursor = cursor
        self.limit = limit
        self.timeout = timeout
        self.maximumPages = maximumPages
    }

    /// Reads exactly one page — the one `cursor:` names, or the first.
    ///
    /// For a caller driving its own pagination, such as a "load more" button. Pass
    /// ``RouterModelPage/nextCursor`` back as `cursor:` while ``RouterModelPage/hasMore`` is
    /// `true`.
    ///
    /// - Throws: ``ComfyError`` — see ``RouterModels/list(cursor:limit:timeout:)``.
    public func page() async throws -> RouterModelPage {
        try await transport.catalogPage(cursor: cursor, limit: limit, timeout: timeout)
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(list: self)
    }

    /// Walks the catalog one page at a time, fetching the next only once the last is consumed.
    public struct AsyncIterator: AsyncIteratorProtocol {
        private let list: RouterModelList
        private var cursor: String?
        /// Every cursor this walk has asked with, so a server that repeats one ends the walk
        /// with an error instead of looping forever.
        private var followed: Set<String>
        private var pagesRead = 0
        private var consecutiveSkippedEntries = 0
        private var buffer: ArraySlice<RouterCatalogModel> = []
        private var isFinished = false

        fileprivate init(list: RouterModelList) {
            self.list = list
            self.cursor = list.cursor
            self.followed = list.cursor.map { [$0] } ?? []
        }

        public mutating func next() async throws -> RouterCatalogModel? {
            // A loop, not an `if`: an empty page with `has_more` is a legal mid-walk page.
            while buffer.isEmpty {
                guard !isFinished else { return nil }
                // Set before the fetch and cleared only when another page is known to exist, so
                // a walk that threw stays ended.
                isFinished = true
                guard pagesRead < list.maximumPages else {
                    throw RouterTransport.invalidResponse(
                        route: "catalog",
                        detail: "too many pages in one walk"
                    )
                }
                let page = try await list.transport.catalogPage(
                    cursor: cursor,
                    limit: list.limit,
                    timeout: list.timeout
                )
                pagesRead += 1
                if let next = page.nextCursor {
                    guard followed.insert(next).inserted else {
                        throw RouterTransport.invalidResponse(
                            route: "catalog",
                            detail: "next_cursor was already followed"
                        )
                    }
                    if page.data.isEmpty {
                        // The contract reads a `limit` below 1 as "use the default".
                        let pageSize = list.limit.flatMap { $0 >= 1 ? $0 : nil }
                            ?? RouterTransport.defaultPageSize
                        consecutiveSkippedEntries += Swift.min(
                            pageSize, RouterTransport.maximumPageSize
                        )
                    } else {
                        consecutiveSkippedEntries = 0
                    }
                    guard consecutiveSkippedEntries
                        < RouterTransport.maximumConsecutiveSkippedEntries else {
                        throw RouterTransport.invalidResponse(
                            route: "catalog",
                            detail: "too many empty pages in a row"
                        )
                    }
                    cursor = next
                    isFinished = false
                }
                buffer = page.data[...]
            }
            return buffer.popFirst()
        }
    }
}

/// What ``RouterModels/schema(_:etag:timeout:)`` returns: a model's schema document, or the
/// news that the copy you already hold is current.
///
/// ```swift
/// let result = try await client.models.schema("bfl/flux-2-pro", etag: cached?.etag)
/// if let data = result.data {
///     cached = (data, result.etag)
/// }
/// ```
public struct RouterSchemaResult: Sendable, Equatable {

    /// The model's input and output schemas, as a standalone OpenAPI document. `nil` exactly
    /// when ``isUnchanged`` is `true`.
    ///
    /// ``RouterJSON/null`` for a document nested too deeply for ``RouterJSON``. Cache ``data``
    /// rather than this, so an ``etag`` is never stored with a document that was not kept.
    public let document: RouterJSON?

    /// The document byte-for-byte as the server sent it, for a decoder or a cache of your own.
    /// `nil` exactly when ``isUnchanged`` is `true`.
    public let data: Data?

    /// The current document's `ETag`. Store it with the document and pass it as `etag:` next
    /// time. `nil` when the server sent no usable tag.
    public let etag: String?

    /// The `X-Comfy-Request-Id` of this read — the id to quote in a support request.
    public let requestId: String?

    /// Whether the `etag:` you passed still matches, so the server sent no document.
    public var isUnchanged: Bool { document == nil }
}
