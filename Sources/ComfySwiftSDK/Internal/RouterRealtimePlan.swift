import Foundation

/// Everything about a realtime session that is decided before a socket opens: reading the
/// model's connection block, refusing one this SDK cannot open, and building the upgrade request.
///
/// Nothing here names a serving provider or builds a route. Both come from the catalog, so a
/// model Router moves keeps working without an SDK release.
internal enum RouterRealtimePlan {

    // MARK: - Reasons

    /// The model's catalog entry has no `realtime` block.
    internal static let unsupportedModelReason = "realtime_unsupported_model"

    /// The block describes something other than a WebSocket upgrade in a known encoding.
    internal static let unsupportedTransportReason = "realtime_unsupported_transport"

    /// The block's `auth` list does not accept the credential this call would use.
    internal static let unsupportedAuthReason = "realtime_unsupported_auth"

    /// An `idToken` that cannot travel as a subprotocol entry.
    internal static let invalidIdTokenReason = "invalid_id_token"

    /// Extra subprotocols that are malformed, repeated, or reserved for the SDK.
    internal static let invalidProtocolsReason = "invalid_realtime_protocols"

    // MARK: - Wire names

    internal static let subprotocol = "comfy-realtime.v1"
    internal static let bearerSubprotocolPrefix = "comfy-bearer."

    private static let apiKeyMethod = "x-api-key"
    private static let bearerMethod = "comfy-bearer"

    /// Which credential an upgrade travels under.
    internal enum Credential {
        /// The client's API key, in `X-API-Key`.
        case apiKey
        /// The client's OAuth token, in `Authorization`.
        case oauth
        /// A Firebase ID token, in a subprotocol entry and with no credential header.
        case idToken(String)
    }

    // MARK: - Reading the block

    /// The `realtime` block of one catalog entry, or `nil` when the entry has none.
    ///
    /// Judges shape only. A well-formed block this SDK cannot open is returned, for
    /// ``checkOpenable(_:credential:)`` to refuse with a reason of its own.
    internal static func connection(fromEntry entry: RouterJSON) throws -> RouterRealtimeConnection? {
        let block = entry["realtime"]
        if block == .null { return nil }
        guard block.objectValue != nil else { throw malformed("realtime is not an object") }

        func string(_ name: String) throws -> String {
            guard let value = block[name].stringValue, !value.isEmpty else {
                throw malformed("realtime without a usable \(name)")
            }
            return value
        }

        let connectURL = try string("connect_url")
        guard isRouterPath(connectURL) else {
            throw malformed("realtime connect_url is not a path on the Router host")
        }
        guard let listed = block["auth"].arrayValue else { throw malformed("realtime without an auth list") }
        let auth = listed.compactMap(\.stringValue)
        guard auth.count == listed.count else { throw malformed("realtime auth holds a non-string") }
        guard let maxSessionSeconds = block["max_session_seconds"].intValue, maxSessionSeconds >= 1 else {
            throw malformed("realtime without a usable max_session_seconds")
        }

        return RouterRealtimeConnection(
            connectURL: connectURL,
            method: try string("method"),
            transport: try string("transport"),
            wireFormat: try string("wire_format"),
            auth: auth,
            billingUnit: try string("billing_unit"),
            maxSessionSeconds: maxSessionSeconds
        )
    }

    /// `detail` is SDK text only: it reaches logs and error messages, and the block is
    /// server-controlled.
    private static func malformed(_ detail: String) -> ComfyError {
        RouterTransport.invalidResponse(route: "model", detail: detail)
    }

    /// RFC 3986 `pchar` plus the separators of a path and a query. `%` is checked separately.
    private static let pathCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?%"
    )

    /// Whether `value` can be appended to the Router host and still address that host.
    ///
    /// A credential is attached to the resulting URL, so this is an allowlist: a backslash,
    /// whitespace, a fragment, a control character or anything non-ASCII is refused by absence.
    /// Dot segments are refused percent-encoded too, as is an encoded separator, because a
    /// server or proxy that decodes before it routes would see the traversal this check did not.
    /// For the same reason an encoded `%` is refused, since a second decode could reveal either,
    /// and a segment is compared without its `;` parameters, which some servers strip.
    private static func isRouterPath(_ value: String) -> Bool {
        guard value.hasPrefix("/"), value.unicodeScalars.allSatisfy(pathCharacters.contains) else {
            return false
        }
        let parts = value.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        // Every `%` must open a valid escape: `URLComponents` traps on one that does not.
        guard parts.allSatisfy({ hasValidEscapes($0) }) else { return false }

        let path = parts[0]
        // Covers `//host` as well as a URL hidden behind one slash, `/https://host`.
        guard !path.contains("//") else { return false }
        return path.split(separator: "/").allSatisfy { segment in
            guard let decoded = String(segment).removingPercentEncoding else { return false }
            let name = decoded.prefix { $0 != ";" }
            return name != "." && name != ".."
                && !decoded.unicodeScalars.contains {
                    $0 == "/" || $0 == "\\" || $0 == "%" || $0.value < 0x20 || $0.value == 0x7F
                }
        }
    }

    private static func hasValidEscapes(_ text: Substring) -> Bool {
        let bytes = Array(text.utf8)
        func isHex(_ index: Int) -> Bool {
            index < bytes.count && Character(UnicodeScalar(bytes[index])).isHexDigit
        }
        return bytes.indices.allSatisfy { bytes[$0] != UInt8(ascii: "%") || (isHex($0 + 1) && isHex($0 + 2)) }
    }

    // MARK: - Refusals

    /// Refuses, from the catalog block alone, a session this SDK cannot open.
    internal static func checkOpenable(
        _ connection: RouterRealtimeConnection,
        credential: Credential
    ) throws {
        guard connection.method == "GET",
              ["websocket", "websocket_media_frames"].contains(connection.transport),
              ["json", "msgpack"].contains(connection.wireFormat) else {
            throw refusal(unsupportedTransportReason)
        }

        let accepted: Bool
        switch credential {
        case .apiKey:
            accepted = connection.auth.contains(apiKeyMethod)
        case .oauth:
            // The list has no name for the `Authorization` header, so its silence says nothing
            // about OAuth. The server decides.
            accepted = true
        case .idToken:
            // The server reads the bearer entry only when its own subprotocol is offered beside it.
            accepted = connection.auth.contains(bearerMethod) && connection.auth.contains(subprotocol)
        }
        guard accepted else { throw refusal(unsupportedAuthReason) }
    }

    internal static func refusal(_ reason: String) -> ComfyError {
        SDKLog.routerRejectedBeforeSend(reason: reason)
        return ComfyError.serverRejected(reason: .other(reason))
    }

    // MARK: - Caller input

    /// Refuses an ID token or extra subprotocols that cannot be offered as given.
    ///
    /// A comma would split one entry into two on the wire, and a line break would end the
    /// header, so each has to be exactly one RFC 7230 token.
    internal static func validate(idToken: String?, protocols: [String]) throws {
        if let idToken, !isToken(idToken) { throw refusal(invalidIdTokenReason) }
        guard protocols.allSatisfy({
                  isToken($0) && $0 != subprotocol && !$0.hasPrefix(bearerSubprotocolPrefix)
              }),
              Set(protocols).count == protocols.count else {
            throw refusal(invalidProtocolsReason)
        }
    }

    private static let tokenCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~"
    )

    private static func isToken(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy(tokenCharacters.contains)
    }

    // MARK: - The upgrade request

    /// The WebSocket upgrade for `connection`, complete except for the client's own credential
    /// header, which ``RouterTransport/realtimeUpgrade(path:idToken:protocols:timeout:)`` stamps.
    ///
    /// Everything is checked here, including what the caller has already checked, so no path to
    /// a request skips a refusal.
    internal static func upgradeRequest(
        baseURL: URL,
        connection: RouterRealtimeConnection,
        credential: Credential,
        protocols extraProtocols: [String] = []
    ) throws -> URLRequest {
        var idToken: String?
        if case .idToken(let token) = credential { idToken = token }
        try validate(idToken: idToken, protocols: extraProtocols)
        try checkOpenable(connection, credential: credential)

        var offered: [String] = []
        if connection.auth.contains(subprotocol) { offered.append(subprotocol) }
        if let idToken { offered.append(bearerSubprotocolPrefix + idToken) }
        offered += extraProtocols

        var request = URLRequest(url: try upgradeURL(baseURL: baseURL, connectURL: connection.connectURL))
        request.httpMethod = "GET"
        if !offered.isEmpty {
            request.setValue(offered.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }
        return request
    }

    /// `connectURL` on the Router host, over `wss`.
    ///
    /// The base goes through ``RouterTransport/routeURL(baseURL:template:path:requestId:query:)``,
    /// so a base refused for every other Router route — not `https`, or carrying userinfo, a query
    /// or a fragment — is refused here by the same check.
    private static func upgradeURL(baseURL: URL, connectURL: String) throws -> URL {
        guard isRouterPath(connectURL) else {
            throw malformed("realtime connect_url is not a path on the Router host")
        }
        let parts = connectURL.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let route = try RouterTransport.routeURL(baseURL: baseURL, template: String(parts[0]))
        guard var components = URLComponents(url: route, resolvingAgainstBaseURL: true) else {
            throw RouterTransport.invalidBaseURL()
        }
        components.scheme = "wss"
        if parts.count == 2 { components.percentEncodedQuery = String(parts[1]) }

        guard let url = components.url else { throw RouterTransport.invalidBaseURL() }
        return url
    }
}

extension RouterTransport {

    /// Reads `path`'s connection block and returns it with a ready-to-open upgrade request.
    ///
    /// The catalog read always uses the client's own credential. With an `idToken` the upgrade
    /// carries that token alone: the server ignores it when a credential header is present.
    /// Without one, the read and the upgrade carry the same credential, and a `401` to either is
    /// thrown as ``ComfyError/authInvalid`` for the caller to refresh and start again.
    ///
    /// The request holds a credential in its headers, so it must never be logged or described.
    ///
    /// - Throws: ``ComfyError`` — ``ComfyError/serverRejected(reason:)`` for a refusal made here,
    ///   ``ComfyError/router(_:)`` for the server's own, such as an unknown model, and
    ///   ``ComfyError/unknown(underlying:)`` for a malformed block.
    internal func realtimeUpgrade(
        path: ModelPath,
        idToken: String? = nil,
        protocols: [String] = [],
        timeout: TimeInterval = RouterModels.defaultDiscoveryTimeout
    ) async throws -> (connection: RouterRealtimeConnection, request: URLRequest) {
        // Before the read, so a caller's mistake costs no round trip.
        try RouterRealtimePlan.validate(idToken: idToken, protocols: protocols)

        // One credential for the read and the upgrade, taken before both: a sign-in that lands
        // during the read must not open a billed session under the new account, and a token the
        // read refuses must not go on to the upgrade.
        var authorization: [String: String]?
        if idToken == nil {
            var authorized = URLRequest(url: try Self.routeURL(baseURL: baseURL, template: "/"))
            try await transport.applyAuth(to: &authorized)
            authorization = authorized.allHTTPHeaderFields
        }

        let entry = try await modelEntry(path: path, authorization: authorization, timeout: timeout)
        guard let connection = try RouterRealtimePlan.connection(fromEntry: entry) else {
            throw RouterRealtimePlan.refusal(RouterRealtimePlan.unsupportedModelReason)
        }

        let credential: RouterRealtimePlan.Credential =
            idToken.map { .idToken($0) } ?? (transport.usesAPIKey ? .apiKey : .oauth)
        var request = try RouterRealtimePlan.upgradeRequest(
            baseURL: baseURL,
            connection: connection,
            credential: credential,
            protocols: protocols
        )
        for (name, value) in authorization ?? [:] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        guard !Task.isCancelled else { throw ComfyError.cancelled }
        return (connection, request)
    }
}
