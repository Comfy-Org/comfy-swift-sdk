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

    static func sessionConfiguration(identity: ComfyClientIdentity? = nil) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        var headers = configuration.httpAdditionalHeaders ?? [:]
        headers[clientHeaderName] = clientHeaderValue(identity: identity)
        configuration.httpAdditionalHeaders = headers
        return configuration
    }

    /// Keeps only RFC 9110 `tchar`s. An allowlist, so CR/LF cannot split the header and neither a
    /// space nor a `/` can forge an extra `product/version` token.
    private static func headerToken(_ raw: String) -> String {
        String(String.UnicodeScalarView(raw.unicodeScalars.filter(tokenScalars.contains)))
    }

    private static let tokenScalars = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~".unicodeScalars
    )
}
