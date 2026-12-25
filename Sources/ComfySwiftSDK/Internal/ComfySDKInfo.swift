import Foundation

enum ComfySDKInfo {
    /// The SDK release. A package cannot read its own version at runtime, so this must be bumped by
    /// hand before tagging; `Scripts/release/check_sdk_version.sh` fails when it differs from the tag.
    static let version = "0.6.0"

    static let clientHeaderName = "X-Comfy-Client"

    /// The SDK's own token, and the whole header value when the app supplies no identity.
    static let sdkToken = "comfyswiftsdk/\(version)"

    /// Space-separated `product/version` tokens, most specific first.
    static func clientHeaderValue(identity: ComfyClientIdentity?) -> String {
        guard let identity else { return sdkToken }
        let product = headerToken(identity.product)
        let version = headerToken(identity.version)
        guard !product.isEmpty, !version.isEmpty else { return sdkToken }
        return "\(product)/\(version) \(sdkToken)"
    }

    static let usageSourceHeaderName = "Comfy-Usage-Source"

    /// The server drops a longer value, so sending one would lose the attribution silently.
    static let maxUsageSourceBytes = 64

    /// The value to send, or `nil` when `raw` is unset or not a sendable header value. Rejected whole
    /// rather than repaired: the server matches known names, so an altered name attributes nothing.
    static func usageSourceHeaderValue(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= maxUsageSourceBytes,
              raw.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else { return nil }
        return raw
    }

    static func sessionConfiguration(
        identity: ComfyClientIdentity? = nil,
        usageSource: String? = nil
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        var headers = configuration.httpAdditionalHeaders ?? [:]
        headers[clientHeaderName] = clientHeaderValue(identity: identity)
        if let value = usageSourceHeaderValue(usageSource) {
            headers[usageSourceHeaderName] = value
        } else if usageSource != nil {
            SDKLog.usageSourceIgnored()
        }
        configuration.httpAdditionalHeaders = headers
        return configuration
    }

    /// Bounds each identity component so an oversized value cannot trip a server's header-size limit.
    static let maxTokenLength = 64

    /// Keeps only RFC 9110 `tchar`s. An allowlist, so CR/LF cannot split the header and neither a
    /// space nor a `/` can forge an extra `product/version` token. Each interior run of other
    /// characters becomes one `-`, so `1.4.0 (77)` reads `1.4.0-77` rather than `1.4.077`.
    private static func headerToken(_ raw: String) -> String {
        let token = raw.unicodeScalars
            .split { !tokenScalars.contains($0) }
            .map { String($0) }
            .joined(separator: "-")
        return String(token.prefix(maxTokenLength))
    }

    private static let tokenScalars = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~".unicodeScalars
    )
}
