import Foundation

/// A stored OAuth token triple: the access token, the refresh token, and the absolute instant the
/// access token expires.
///
/// This is the SDK's storage-facing view of a token pair — the shape apps persist and reload
/// through a ``ComfyTokenStore``. It differs from ``OAuthTokenResponse`` (the wire shape returned
/// by the token endpoint) in one way: the server reports a *relative* `expiresIn` (seconds from
/// now), while persistence needs an *absolute* ``expiresAt`` so a token loaded on a later launch
/// still knows when it lapses. Both tokens are secrets and must never be logged.
public struct ComfyStoredTokens: Sendable {

    /// The Bearer access token attached to API requests. Treat as a secret.
    public let accessToken: String

    /// The refresh token redeemed for new access tokens. Treat as a secret.
    public let refreshToken: String

    /// The absolute instant the access token expires.
    public let expiresAt: Date

    /// Creates a stored token triple.
    ///
    /// - Parameters:
    ///   - accessToken: The Bearer access token. Treat as a secret.
    ///   - refreshToken: The refresh token. Treat as a secret.
    ///   - expiresAt: The absolute instant the access token expires.
    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

extension ComfyStoredTokens {
    /// Maps a token-endpoint response (relative `expiresIn`) plus a reference instant onto stored
    /// tokens with an absolute ``expiresAt``. Internal so the mapping — and its expiry arithmetic —
    /// is exercised by a single well-tested path.
    ///
    /// - Parameters:
    ///   - response: The fresh token pair from the token endpoint.
    ///   - now: The reference instant `response.expiresIn` is measured from — the moment the tokens
    ///     were minted, in practice `Date()` at persist time.
    init(response: OAuthTokenResponse, now: Date) {
        self.init(
            accessToken: response.accessToken,
            refreshToken: response.refreshToken,
            expiresAt: now.addingTimeInterval(TimeInterval(response.expiresIn))
        )
    }
}

extension ComfyStoredTokens: CustomStringConvertible, CustomDebugStringConvertible {
    /// Both `accessToken` and `refreshToken` are secrets (see the type doc). Override the
    /// synthesized reflection so an accidental log or string interpolation of a value cannot leak
    /// the plaintext tokens; only the non-secret ``expiresAt`` is shown.
    public var description: String {
        "ComfyStoredTokens(accessToken: <redacted>, refreshToken: <redacted>, expiresAt: \(expiresAt))"
    }

    public var debugDescription: String { description }
}

/// A persistence backend for OAuth tokens, injected into ``ComfyAuth`` so the SDK can restore a
/// refreshable client and sign out without knowing how or where tokens are stored.
///
/// Implement this over whatever secure storage the app uses (Keychain, an encrypted file, a
/// test-only in-memory box). The SDK reads through ``load()`` on every token access, writes back
/// through ``save(_:replacing:)`` after each silent refresh, and wipes through ``clear()`` on sign-out.
///
/// Implementations must be safe to call concurrently. The stored tokens are secrets and must never
/// be logged.
public protocol ComfyTokenStore: Sendable {

    /// Returns the currently stored tokens, or `nil` if none are stored.
    ///
    /// Called on every access-token read and refresh, so it must be cheap. A thrown error is
    /// surfaced to the caller of the SDK operation that triggered the read, except while waiting on a
    /// request Router has queued, where the caller gets that request's handle instead.
    ///
    /// Throw your storage's own error, not a ``ComfyError``. A ``ComfyError`` is not treated as a
    /// store error but handled as the same error from the SDK would be, even while waiting on a queued
    /// request. ``ComfyError/authExpired``, for example, reports the user as signed out, without the
    /// handle, and ``ComfyError/timeout`` is retried like a poll that got no answer.
    func load() async throws -> ComfyStoredTokens?

    /// Persists a fresh token triple, replacing any previously stored tokens.
    ///
    /// Called by the SDK after a sign-in, and after a successful silent refresh by the default
    /// ``save(_:replacing:)``. A thrown error is treated as a genuine
    /// persistence failure by ``ComfyAuth/restoreClient(store:config:clientIdentity:usageSource:)`` and surfaced as
    /// ``ComfyError/unknown(underlying:)`` — never as an auth error.
    func save(_ tokens: ComfyStoredTokens) async throws

    /// Persists `tokens` only if the stored refresh token is still `refreshToken`, and returns
    /// whether it did.
    ///
    /// Called by the SDK after a silent refresh, which can finish after the user has signed out or
    /// signed in again. The default implementation calls ``load()`` and then ``save(_:)``, so a
    /// ``clear()`` or another save landing between the two is overwritten. Implement this so that
    /// no other write to the store can land between the comparison and the save. If other processes
    /// share the storage, such as an app extension, a lock inside one process does not cover them.
    func save(_ tokens: ComfyStoredTokens, replacing refreshToken: String) async throws -> Bool

    /// Removes any stored tokens. Called by ``ComfyAuth/signOut(store:)``.
    func clear() async throws
}

extension ComfyTokenStore {
    /// Compares and then saves in two separate steps. See the protocol requirement for the gap that
    /// leaves.
    public func save(_ tokens: ComfyStoredTokens, replacing refreshToken: String) async throws -> Bool {
        guard try await load()?.refreshToken == refreshToken else { return false }
        try await save(tokens)
        return true
    }
}

/// Credential glue that turns a ``ComfyTokenStore`` into a ready-to-use, self-refreshing
/// ``ComfyCloudClient`` — and tears the session down again.
///
/// Instead of hand-writing the four closures of
/// ``ComfyCredential/oauthRefreshable(tokenProvider:refreshProvider:tokenStore:expiryProvider:)``
/// over your storage, inject a ``ComfyTokenStore`` and let ``restoreClient(store:config:clientIdentity:usageSource:)`` adapt
/// it. The returned client owns proactive and 401-triggered refresh; each refresh is written back
/// through the store's ``ComfyTokenStore/save(_:replacing:)``.
public enum ComfyAuth {

    /// Restores a refreshable ``ComfyCloudClient`` from tokens held in `store`, or returns `nil`
    /// when there is no usable stored session.
    ///
    /// The store is loaded once up front: if it holds no tokens, or an access token that is empty,
    /// this returns `nil` — the caller should route to sign-in. Otherwise it builds a client in
    /// ``ComfyCredential/oauthRefreshable(tokenProvider:refreshProvider:tokenStore:expiryProvider:)``
    /// mode whose four closures adapt the store:
    ///
    /// - the token provider reads the current access token (throwing
    ///   ``ComfyError/authInvalid`` if it has gone missing or empty; a storage *read* failure is
    ///   surfaced as ``ComfyError/unknown(underlying:)`` so a transient error is not misreported as
    ///   a rejected credential),
    /// - the refresh provider reads the current refresh token (throwing
    ///   ``ComfyError/authExpired`` if it has gone missing or empty; a read failure likewise
    ///   surfaces as ``ComfyError/unknown(underlying:)``),
    /// - the token store persists each refreshed pair via ``ComfyTokenStore/save(_:replacing:)``. If
    ///   that finds the store cleared, nothing is saved and the calls waiting on the refresh
    ///   throw ``ComfyError/authExpired``; if it finds other tokens, they throw
    ///   ``ComfyError/cancelled``. A sign-out or sign-in after the save is not detected here: a call
    ///   not yet sent continues with the refreshed token, and a `401` retry is checked again as
    ///   described below. It surfaces a
    ///   persistence failure as ``ComfyError/unknown(underlying:)`` — never ``ComfyError/authInvalid``,
    ///   so an infrastructure write error is not misreported as expiry,
    /// - the expiry provider reports when the access token lapses, so the SDK can refresh
    ///   proactively.
    ///
    /// The client follows the store, so a call made after a new sign-in is saved uses that sign-in.
    /// A request already in progress stays with the sign-in it started under: if it gets a `401` and
    /// the retry finds a newer sign-in in `store`, it throws ``ComfyError/cancelled`` rather than
    /// being sent again as the new one. Signing in again as the same user also counts as a new
    /// sign-in.
    ///
    /// - Parameters:
    ///   - store: The token store to restore from and write refreshes back to.
    ///   - config: The OAuth client config the stored tokens were minted under; its
    ///     ``OAuthClientConfig/clientId`` and ``OAuthClientConfig/resource`` are sent on the refresh
    ///     grant. A different config does not change what the stored tokens can access: if the server
    ///     refuses the refresh because the resource differs, requests throw
    ///     ``ComfyError/authExpired`` and the user has to sign in again. Defaults to
    ///     ``OAuthClientConfig/comfyIOS``.
    ///   - clientIdentity: The app embedding the SDK, sent in the `X-Comfy-Client` header. See
    ///     ``ComfyClientIdentity``.
    ///   - usageSource: The product surface the returned client's calls come from, sent in the
    ///     `Comfy-Usage-Source` header. See
    ///     ``ComfyCloudClient/init(credential:config:routerBaseURL:projectId:clientIdentity:usageSource:)``.
    /// - Returns: A refreshable client, or `nil` if `store` holds no usable session.
    /// - Throws: Rethrows any error from the initial ``ComfyTokenStore/load()``.
    public static func restoreClient(
        store: ComfyTokenStore,
        config: OAuthClientConfig = .comfyIOS,
        clientIdentity: ComfyClientIdentity? = nil,
        usageSource: String? = nil
    ) async throws -> ComfyCloudClient? {
        guard let stored = try await store.load(), !stored.accessToken.isEmpty else {
            return nil
        }
        return ComfyCloudClient(
            credential: makeRefreshableCredential(store: store, initialExpiry: stored.expiresAt),
            config: config,
            clientIdentity: clientIdentity,
            usageSource: usageSource
        )
    }

    /// Signs the session out by clearing all stored tokens.
    ///
    /// A token refresh can still be running, even after the call that started it was cancelled. A
    /// client from ``restoreClient(store:config:clientIdentity:usageSource:)`` saves through
    /// ``ComfyTokenStore/save(_:replacing:)``, which does not write over a cleared store or a newer
    /// sign-in. A store that keeps the default implementation leaves a short gap in that check.
    ///
    /// - Parameter store: The token store to wipe.
    /// - Throws: Rethrows any error from ``ComfyTokenStore/clear()``.
    public static func signOut(store: ComfyTokenStore) async throws {
        try await store.clear()
    }

    /// Builds the four-closure refreshable credential that adapts `store`.
    ///
    /// Internal so the closures' contract — the error each throws, and that a `save` failure maps
    /// to `.unknown` rather than `.authInvalid` — is unit-testable without driving the transport.
    ///
    /// `initialExpiry` seeds the synchronous expiry cache described on ``LockedBox``.
    static func makeRefreshableCredential(
        store: ComfyTokenStore,
        initialExpiry: Date?
    ) -> ComfyCredential {
        // The SDK's `expiryProvider` is synchronous, but `store.load()` is async, so the expiry
        // cannot be read from the store on the proactive-refresh check. A last-known expiry is
        // cached in memory instead: seeded from the load that gated `restoreClient`, and refreshed
        // by the `tokenStore` closure on every successful save. Returning `nil` here instead would
        // make the SDK treat the token as always-expired and refresh before *every* request.
        let expiryCache = LockedBox<Date?>(initialExpiry)
        // The refresh token the running refresh is spending. A refresh can outlive the call that
        // started it, so by the time it saves, the user may have signed out or switched account.
        let spentRefreshToken = LockedBox<String?>(nil)
        // Storage I/O failures are infrastructure, not credential problems. `Transport.applyAuth`
        // maps any *non*-`ComfyError` thrown by these closures to `.authInvalid` (and
        // `withAuthRetry` escalates a second `.authInvalid` to `.authExpired`), so a raw
        // Keychain/storage error would be misreported as a rejected credential and force a spurious
        // sign-out. Normalize store errors before they escape the closures: pass `ComfyError`s
        // through unchanged, surface cooperative cancellation as `.cancelled`, and wrap everything
        // else as `.unknown`. A genuinely missing/empty token still throws the auth cases below.
        @Sendable func mapStoreError(_ error: Error) -> ComfyError {
            switch error {
            case let comfy as ComfyError: return comfy
            case is CancellationError: return .cancelled
            default: return .unknown(underlying: error)
            }
        }
        @Sendable func loadTokens() async throws -> ComfyStoredTokens? {
            do {
                return try await store.load()
            } catch {
                throw mapStoreError(error)
            }
        }
        return .oauthRefreshable(
            tokenProvider: {
                guard let tokens = try await loadTokens(), !tokens.accessToken.isEmpty else {
                    throw ComfyError.authInvalid
                }
                return tokens.accessToken
            },
            refreshProvider: {
                guard let tokens = try await loadTokens(), !tokens.refreshToken.isEmpty else {
                    throw ComfyError.authExpired
                }
                spentRefreshToken.set(tokens.refreshToken)
                return tokens.refreshToken
            },
            tokenStore: { response in
                let refreshed = ComfyStoredTokens(response: response, now: Date())
                // A persistence failure must surface as `.unknown` — never `.authInvalid` — so a
                // store write error is not misreported as an invalid credential (matches the
                // existing OAuthTokenStore contract). Cooperative cancellation is passed through as
                // `.cancelled` rather than swallowed into `.unknown`, so a cancelled save unwinds
                // the task instead of reading as a persistence failure.
                do {
                    if let spent = spentRefreshToken.get() {
                        // Save only over the tokens this refresh started from.
                        guard try await store.save(refreshed, replacing: spent) else {
                            // An emptied store means the user signed out. Different tokens mean a
                            // newer sign-in or refresh owns it. Throwing keeps the waiting calls
                            // from using the discarded token, or re-sending as the new account.
                            guard let current = try await store.load() else { throw ComfyError.authExpired }
                            expiryCache.set(current.expiresAt)
                            throw ComfyError.cancelled
                        }
                    } else {
                        try await store.save(refreshed)
                    }
                } catch {
                    throw mapStoreError(error)
                }
                expiryCache.set(refreshed.expiresAt)
            },
            expiryProvider: {
                expiryCache.get()
            }
        )
    }
}

/// A thread-safe value shared by the credential closures.
///
/// Holding the access token's last-known expiry in one bridges the SDK's synchronous
/// ``OAuthExpiryProvider`` to the async ``ComfyTokenStore``: it is seeded at restore time and
/// updated on every refresh, so the proactive refresh check needs no async store round-trip.
private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}
