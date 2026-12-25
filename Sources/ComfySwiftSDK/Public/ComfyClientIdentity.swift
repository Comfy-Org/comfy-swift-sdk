import Foundation

/// The app embedding the SDK, named in the `X-Comfy-Client` header so Comfy Cloud can attribute
/// requests to the app rather than only to the SDK.
///
/// With `ComfyClientIdentity(product: "my-app", version: "1.4.0")` the header reads
/// `my-app/1.4.0 comfyswiftsdk/<sdk version>`; without an identity it carries the SDK token alone.
///
/// Both values are reduced to the characters an HTTP header token allows (ASCII letters, digits,
/// and ``!#$%&'*+-.^_`|~``). Each run of anything else, including whitespace, control characters and
/// `/`, becomes a single `-`, or is dropped at either end: `1.4.0 (77)` is sent as `1.4.0-77`. Each
/// value is then cut to 64 characters. If either has nothing left, the identity is omitted from the
/// header.
///
/// The header goes out on every request: name the app, never the user.
public struct ComfyClientIdentity: Sendable, Hashable {

    /// The app's product name, e.g. `comfy-ios`.
    public let product: String

    /// The app's version, e.g. `1.4.0`.
    public let version: String

    /// Creates an identity for the app embedding the SDK.
    ///
    /// - Parameters:
    ///   - product: The app's product name, e.g. `comfy-ios`.
    ///   - version: The app's version, e.g. `1.4.0`.
    public init(product: String, version: String) {
        self.product = product
        self.version = version
    }
}
