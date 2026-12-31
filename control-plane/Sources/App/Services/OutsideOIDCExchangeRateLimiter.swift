import Foundation
import Vapor

/// Separate exchange counters keep device-code polling on its existing policy.
/// Account counters include the address: another caller cannot exhaust an
/// account-wide bucket and lock its legitimate CI clients out.
struct OutsideOIDCExchangeRateLimiter: Sendable {
    private let enabled: Bool
    private let backend: RateLimitBackend
    private let window: Int
    private let addressLimit: Int
    private let accountLimit: Int

    init(config: RateLimitConfig, backend: RateLimitBackend) {
        enabled = config.enabled
        window = config.oidcExchangeWindow
        addressLimit = config.oidcExchangeAddressLimit
        accountLimit = config.oidcExchangeAccountLimit
        self.backend = backend
    }

    func hit(accountID: UUID, address: String, request: Request) async -> FixedWindowRateLimitResult? {
        guard enabled else { return nil }
        do {
            let addressKey = SecureToken.sha256Hex(address)
            let byAddress = try await backend.hit(
                "rl:oidc-exchange:address:\(addressKey)", window: window,
                useValkey: request.application.valkeyEnabled)
            let byAccountAndAddress = try await backend.hit(
                "rl:oidc-exchange:account:\(accountID.uuidString):\(addressKey)", window: window,
                useValkey: request.application.valkeyEnabled)
            let addressResult = FixedWindowRateLimitResult(limit: addressLimit, count: byAddress)
            let accountResult = FixedWindowRateLimitResult(limit: accountLimit, count: byAccountAndAddress)
            return accountResult.exceeded ? accountResult : addressResult
        } catch {
            // Rate limiting is coordination data. An outage cannot block sign-in.
            request.logger.error(
                "outside_oidc_exchange_rate_limit_backend_error", metadata: ["error": "\(String(reflecting: error))"])
            return nil
        }
    }
}

extension Application {
    private struct OutsideOIDCExchangeRateLimiterKey: StorageKey {
        typealias Value = OutsideOIDCExchangeRateLimiter
    }

    var outsideOIDCExchangeRateLimiter: OutsideOIDCExchangeRateLimiter? {
        get { storage[OutsideOIDCExchangeRateLimiterKey.self] }
        set { setStorageValue(OutsideOIDCExchangeRateLimiterKey.self, to: newValue) }
    }
}
