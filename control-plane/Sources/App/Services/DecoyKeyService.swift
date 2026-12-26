import Fluent
import Foundation
import NIOConcurrencyHelpers
import Vapor

/// Provides the deployment-stable secret that keys WebAuthn decoy credentials.
///
/// `WebAuthnService.beginAuthentication` answers an unknown username with a
/// decoy credential derived from HMAC(key, username) so login responses are
/// indistinguishable for existing and non-existing accounts (the
/// username-enumeration fix). The decoy is only convincing if it is *stable*:
/// the same unknown username must yield the same credential ID on every
/// request, across restarts and across replicas — hence a persisted,
/// per-deployment secret rather than an in-process random value.
///
/// The key is auto-generated on first use and stored in `app_settings`. It was
/// historically shared with image-download URL signing (the `AppSetting` key
/// name still says so); that use is gone — agents authenticate downloads with
/// their SPIFFE SVID over mTLS (issue #493) — but the stored key survives so
/// existing deployments keep emitting the same decoys.
///
/// The retired signing service also honored an `IMAGE_DOWNLOAD_SIGNING_KEY`
/// environment override, which is deliberately not carried over: it was
/// undocumented, set by no deployment path in this repo, and an operator-facing
/// knob for a value that is now purely internal. A deployment that did set it
/// starts emitting different decoys after upgrading — which changes nothing an
/// attacker can distinguish, since decoys only ever need to be stable going
/// forward, not stable across the upgrade.
enum DecoyKeyService {
    /// Gets the decoy key, generating and persisting one if none exists yet.
    static func getKey(from app: Application) async throws -> String {
        if let cachedKey = app.decoyKeyCache.key {
            return cachedKey
        }
        let key = try await AppSetting.secret(named: AppSetting.decoyCredentialKey, on: app.db)
        app.decoyKeyCache.key = key
        return key
    }
}

// MARK: - Application Extension for Decoy Key Cache

extension Application {
    /// In-memory cache for the decoy key, so login begins don't pay a DB
    /// point query each.
    var decoyKeyCache: DecoyKeyCache {
        get {
            lazyService(DecoyKeyCacheKey.self) { DecoyKeyCache() }
        }
    }

    private struct DecoyKeyCacheKey: StorageKey, LockKey {
        typealias Value = DecoyKeyCache
    }
}

/// Thread-safe cache for the decoy key
final class DecoyKeyCache: Sendable {
    private let cachedKey = NIOLockedValueBox<String?>(nil)

    var key: String? {
        get { cachedKey.withLockedValue { $0 } }
        set { cachedKey.withLockedValue { $0 = newValue } }
    }
}
