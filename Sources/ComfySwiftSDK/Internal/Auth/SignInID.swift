import Foundation

/// Which sign-in an access token came from: the `fam` claim, which is new for each sign-in and kept
/// across token rotation. Read without verification and compared only for equality, never trusted.
/// Neither the token nor the claim may be logged.
internal enum SignInID {

    /// `nil` when `token` is opaque, or is a JWT without a usable `fam`.
    static func of(_ token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var base64 = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        struct Claims: Decodable { let fam: String? }
        guard let data = Data(base64Encoded: base64),
              let fam = try? JSONDecoder().decode(Claims.self, from: data).fam,
              !fam.isEmpty else {
            return nil
        }
        return fam
    }

    /// Whether `a` and `b` are known to be different sign-ins. `false` when either is unknown, so
    /// opaque tokens are treated as one sign-in.
    static func differ(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a != b
    }
}

/// The sign-in one ``Transport/withAuthRetry(scope:perform:)`` call, or several sharing a scope, is
/// bound to. Set by the first authorized request that carries a readable one.
internal final class SignInScope: @unchecked Sendable {

    @TaskLocal static var current: SignInScope?

    private let lock = NSLock()
    private var value: String?

    var signIn: String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    /// Binds the scope to `token`'s sign-in, or throws ``ComfyError/cancelled`` when it is already
    /// bound to a different one.
    func check(_ token: String) throws {
        let id = SignInID.of(token)
        lock.lock()
        defer { lock.unlock() }
        guard !SignInID.differ(value, id) else { throw ComfyError.cancelled }
        if value == nil { value = id }
    }
}
