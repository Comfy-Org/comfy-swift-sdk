import Foundation

/// The per-app OAuth client parameters the SDK's authorization primitives are keyed on.
///
/// These are the values that differ between apps that embed the SDK — the registered
/// `clientId`, the custom URL scheme the app owns, its full redirect URI, the scopes it
/// requests, and the resource those scopes belong to. The shared protocol endpoints (issuer,
/// authorize, token, and metadata URLs) are not part of this config; they live in the SDK and are
/// the same for every app.
///
/// Pass a value to ``ComfyCloudClient/buildAuthorizationRequest(config:)`` and
/// ``ComfyCloudClient/exchangeAuthorizationCode(_:codeVerifier:config:clientIdentity:)``. Apps that don't
/// need to customize anything can rely on the default, ``comfyIOS``.
public struct OAuthClientConfig: Sendable {

    /// The OAuth `client_id` registered for this app.
    public let clientId: String

    /// The custom URL scheme this app owns for its OAuth callback (e.g. `org.comfy.ios`).
    ///
    /// This is the scheme half of ``redirectURI`` — the value an app registers under
    /// `CFBundleURLSchemes` and hands to `ASWebAuthenticationSession` as its
    /// `callbackURLScheme`.
    public let redirectScheme: String

    /// The full OAuth `redirect_uri` for this app (e.g. `org.comfy.ios://oauth-callback`).
    public let redirectURI: String

    /// The OAuth scopes this app requests, one element per scope.
    ///
    /// Joined with a single space to form the `scope` request parameter.
    public let scopes: [String]

    /// The protected resource this app's tokens are for, sent as the RFC 8707 `resource` parameter
    /// on the authorize request, the authorization-code exchange, and every token refresh.
    ///
    /// Defaults to the Comfy Cloud resource, `https://cloud.comfy.org/api`. A token is bound to one
    /// resource, and ``scopes`` must be scopes of that resource.
    ///
    /// A session keeps the resource it was issued for: restoring stored tokens under a config with
    /// a different resource does not move them to it. The user has to sign in again, which the SDK
    /// reports as ``ComfyError/authExpired`` when the server refuses the refresh for that reason.
    public let resource: String

    /// Creates an OAuth client configuration.
    ///
    /// `redirectURI`'s scheme must equal `redirectScheme`: the SDK sends `redirectURI` to the
    /// authorization server while the app registers `redirectScheme` with
    /// `ASWebAuthenticationSession`, so a mismatched pair delivers the callback to a scheme the
    /// app never observes and the sign-in silently stalls. This is enforced with a
    /// `precondition`, as both are compile-time constants the embedding app controls. So is
    /// `resource`, which must be an absolute URI with no fragment (RFC 8707 §2).
    ///
    /// - Parameters:
    ///   - clientId: The registered OAuth `client_id`.
    ///   - redirectScheme: The custom URL scheme this app owns for its callback.
    ///   - redirectURI: The full redirect URI (its scheme must be `redirectScheme`).
    ///   - scopes: The OAuth scopes to request, one element per scope.
    ///   - resource: The protected resource to request tokens for. Defaults to Comfy Cloud.
    public init(
        clientId: String,
        redirectScheme: String,
        redirectURI: String,
        scopes: [String],
        resource: String = "https://cloud.comfy.org/api"
    ) {
        precondition(
            URL(string: redirectURI)?.scheme?.caseInsensitiveCompare(redirectScheme) == .orderedSame,
            "OAuthClientConfig.redirectURI scheme must equal redirectScheme "
                + "(got redirectURI=\"\(redirectURI)\", redirectScheme=\"\(redirectScheme)\")"
        )
        precondition(
            Self.isValidResource(resource),
            "OAuthClientConfig.resource must be an absolute URI with no fragment (got \"\(resource)\")"
        )
        self.clientId = clientId
        self.redirectScheme = redirectScheme
        self.redirectURI = redirectURI
        self.scopes = scopes
        self.resource = resource
    }

    /// Whether `resource` is an absolute URI with no fragment. Internal so the rule is testable
    /// without tripping the initializer's `precondition`.
    static func isValidResource(_ resource: String) -> Bool {
        guard let components = URLComponents(string: resource),
              let scheme = components.scheme, !scheme.isEmpty else {
            return false
        }
        return components.fragment == nil
    }

    /// The configuration for the first-party Comfy iOS app.
    ///
    /// This is the default for the SDK's authorization helpers, and carries the exact values
    /// the SDK shipped with before the config was parameterized, so existing call sites are
    /// unaffected.
    public static let comfyIOS = OAuthClientConfig(
        clientId: "comfy-ios",
        redirectScheme: "org.comfy.ios",
        redirectURI: "org.comfy.ios://oauth-callback",
        scopes: [
            "comfy-cloud:workflows:read", "comfy-cloud:workflows:write",
            "comfy-cloud:jobs:read", "comfy-cloud:jobs:write",
            "comfy-cloud:files:read", "comfy-cloud:files:write",
        ]
    )

    /// The first-party Comfy iOS client, requesting Comfy Router access instead of Comfy Cloud.
    ///
    /// Same client id and redirect as ``comfyIOS``, but tokens are issued for the Comfy Router
    /// resource and carry the Router model scopes, not the `comfy-cloud` workflow, job, and file
    /// scopes.
    ///
    /// - Important: This only works once the `comfy-ios` client has been granted the `comfy-router`
    ///   resource on the server. Until then the server refuses the authorize request and redirects
    ///   back without a code. Sign-in reports that as ``ComfyError/authCodeRejected(code:detail:)``
    ///   when the redirect names an error, or ``ComfyError/authCancelled`` when it names none or
    ///   `access_denied`.
    ///
    /// - Important: Use the client's ``ComfyCloudClient/models`` surface with this config. The
    ///   workflow methods, including ``ComfyCloudClient/validate()``, call Comfy Cloud. If it
    ///   refuses the Router token they fail with ``ComfyError/serverRejected(reason:)`` carrying
    ///   `.other("oauth_resource_not_cloud")`, without refreshing or expiring the session.
    ///
    /// - Important: Sessions already issued under ``comfyIOS`` keep the Comfy Cloud resource until
    ///   the user signs in again. Passing this config to
    ///   ``ComfyAuth/restoreClient(store:config:clientIdentity:usageSource:)`` does not add Router scopes to
    ///   them, so sign the user in again when switching an app to this config. Give the new session
    ///   its own ``ComfyTokenStore``: if both share one, a Comfy Cloud client still in use can send
    ///   the Router token, and a refresh it has in flight can overwrite the Router tokens.
    public static let comfyIOSRouter = OAuthClientConfig(
        clientId: comfyIOS.clientId,
        redirectScheme: comfyIOS.redirectScheme,
        redirectURI: comfyIOS.redirectURI,
        scopes: ["comfy-router:models:read", "comfy-router:models:invoke"],
        resource: "https://cloud.comfy.org/router"
    )
}
