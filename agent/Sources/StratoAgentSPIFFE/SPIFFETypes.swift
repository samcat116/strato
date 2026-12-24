import Foundation

// MARK: - X.509 SVID

/// An X.509 SPIFFE Verifiable Identity Document (SVID)
/// Contains the certificate, private key, and trust bundle
public struct X509SVID: Sendable {
    /// The SPIFFE ID embedded in the certificate
    public let spiffeID: SPIFFEIdentity

    /// The X.509 certificate chain (leaf first)
    /// PEM-encoded certificates
    public let certificateChain: [String]

    /// The private key for the certificate
    /// PEM-encoded private key
    public let privateKey: String

    /// Trust bundle for validating peer certificates in this SVID's **own**
    /// trust domain. PEM-encoded CA certificates.
    public let trustBundle: [String]

    /// Roots for the foreign trust domains this SVID's registration entry
    /// federates with, keyed by bare trust domain name (`strato.local`, not
    /// `spiffe://strato.local`). PEM-encoded, as `trustBundle` is.
    ///
    /// Populated from `X509SVIDResponse.federated_bundles`. Once an agent
    /// lives in its organization's own trust domain (issue #600) the control
    /// plane is a *foreign* workload — its SVID is issued by the platform
    /// domain's CA, which `trustBundle` knows nothing about — so these are the
    /// only roots that can verify it.
    ///
    /// Deliberately kept separate from `trustBundle` rather than merged into
    /// one pile: verification always selects the roots of the peer's own trust
    /// domain (`roots(forTrustDomain:)`). A union would let any federated
    /// domain's CA vouch for a peer in any other, which is exactly the
    /// cross-tenant confusion per-org trust domains exist to prevent.
    public let federatedBundles: [String: [String]]

    /// Certificate expiration time
    public let expiresAt: Date

    /// Hint for identifying this SVID (optional)
    public let hint: String?

    public init(
        spiffeID: SPIFFEIdentity,
        certificateChain: [String],
        privateKey: String,
        trustBundle: [String],
        federatedBundles: [String: [String]] = [:],
        expiresAt: Date,
        hint: String? = nil
    ) {
        self.spiffeID = spiffeID
        self.certificateChain = certificateChain
        self.privateKey = privateKey
        self.trustBundle = trustBundle
        self.federatedBundles = federatedBundles
        self.expiresAt = expiresAt
        self.hint = hint
    }

    /// The PEM roots that may verify a peer in `trustDomain`: this SVID's own
    /// bundle for its own domain, otherwise the federated bundle for that
    /// domain.
    ///
    /// Returns nil when the domain is neither — the fail-closed case. A caller
    /// that cannot name roots for its peer must refuse the connection rather
    /// than fall back to the local bundle, which would never match a foreign
    /// peer anyway and would only turn a configuration error into an opaque
    /// handshake failure.
    public func roots(forTrustDomain trustDomain: String) -> [String]? {
        if trustDomain == spiffeID.trustDomain { return trustBundle }
        return federatedBundles[trustDomain]
    }

    /// Check if the SVID is expired
    public var isExpired: Bool {
        Date() >= expiresAt
    }

    /// Combined trust bundle as single PEM string
    public var trustBundlePEM: String {
        trustBundle.joined(separator: "\n")
    }
}

// MARK: - Errors

/// Errors that can occur when working with SPIFFE identities
public enum SPIFFEError: Error, LocalizedError, Sendable {
    case invalidSPIFFEID(String)
    case workloadAPIUnavailable(String)
    case noSVIDAvailable
    case svidExpired
    case trustBundleUnavailable
    case connectionFailed(String)
    case parseError(String)
    /// The SVID carries no roots for a peer's trust domain: neither its own
    /// domain nor any domain it federates with. Fail-closed counterpart of
    /// `X509SVID.roots(forTrustDomain:)` returning nil.
    case noRootsForTrustDomain(peerTrustDomain: String, ownTrustDomain: String, federated: [String])
    /// The local SPIRE agent refused this process as a delegate on its
    /// Delegated Identity API. The associated value is SPIRE's own message.
    case delegateNotAuthorized(String)
    /// A delegated subscription that named the identity it was for received an
    /// SVID for someone else — meaning its selectors match a registration entry
    /// they should not. Fail-closed: the whole response is refused, not filtered.
    case unexpectedDelegatedIdentity(expected: String, received: [String])

    public var errorDescription: String? {
        switch self {
        case .invalidSPIFFEID(let id):
            return "Invalid SPIFFE ID: \(id)"
        case .workloadAPIUnavailable(let reason):
            return "SPIRE Workload API unavailable: \(reason)"
        case .noSVIDAvailable:
            return "No SVID available from SPIRE"
        case .svidExpired:
            return "SVID has expired"
        case .trustBundleUnavailable:
            return "Trust bundle not available"
        case .connectionFailed(let reason):
            return "Failed to connect to SPIRE: \(reason)"
        case .parseError(let details):
            return "Failed to parse SPIFFE data: \(details)"
        case .noRootsForTrustDomain(let peer, let own, let federated):
            let known = federated.isEmpty ? "none" : federated.sorted().joined(separator: ", ")
            return
                "No trust roots for peer trust domain '\(peer)': this SVID is issued in '\(own)' and federates with [\(known)]. "
                + "Establish federation between the two trust domains, or correct the pinned peer identity."
        case .delegateNotAuthorized(let reason):
            // This string is the entire operator experience of the failure, so
            // it names both the setting and the file it lives in.
            return
                "SPIRE refused this process as a delegate (\(reason)). Add this agent's SPIFFE ID to "
                + "`authorized_delegates` in the `agent { }` block of /etc/spire/agent.conf and restart spire-agent."
        case .unexpectedDelegatedIdentity(let expected, let received):
            let others = received.sorted().joined(separator: ", ")
            return
                "Delegated subscription for '\(expected)' received an SVID for [\(others)]. "
                + "The subscription's selectors match a registration entry they should not — check that every "
                + "guest entry carries a unique strato:instance:<uuid> selector."
        }
    }
}
