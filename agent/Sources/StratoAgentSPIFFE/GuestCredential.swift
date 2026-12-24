import Foundation
import SPIFFEKit
import StratoShared
import X509

/// One VM or sandbox hosted on this node, as the subject of an identity.
public struct GuestWorkload: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Hashable, Sendable {
        case vm
        case sandbox
    }

    public let kind: Kind
    public let id: UUID

    public init(kind: Kind, id: UUID) {
        self.kind = kind
        self.id = id
    }

    /// Nil for the kinds that are not guests, such as volumes.
    /// Disfavored so that a literal `.vm` means ``Kind``.
    @_disfavoredOverload
    public init?(kind: WorkloadKind, id: UUID) {
        switch kind {
        case .vm: self.init(kind: Kind.vm, id: id)
        case .sandbox: self.init(kind: Kind.sandbox, id: id)
        default: return nil
        }
    }

    /// The path of this guest's SPIFFE ID. The spelling is the control plane's
    /// (`GuestIdentity.path(forVM:)` and its sandbox twin): registrations match
    /// by exact string, so the UUID is lowercase.
    public var spiffePath: String { "/\(kind.rawValue)/\(id.uuidString.lowercased())" }

    public var description: String { "\(kind.rawValue)/\(id.uuidString.lowercased())" }
}

/// Everything one guest needs to speak mTLS, as one value: the leaf and chain,
/// their key, and the bundle that was current when they were published. Readers
/// never see a leaf from one renewal with a key or bundle from another.
///
/// The initializer proves the parts belong together, so a mismatched credential
/// cannot be represented. Whether the identity is the one *registered* for the
/// guest is the issuer's check; whether it names the right guest at all is
/// ``belongs(to:)``, which the server repeats before every delivery.
public struct GuestCredential: Sendable, Equatable {
    public let identity: SPIFFEIdentity
    /// DER certificates, leaf first.
    public let certificateChain: [[UInt8]]
    /// PKCS#8 DER.
    public let privateKey: [UInt8]
    /// DER roots of the identity's own trust domain.
    public let bundle: [[UInt8]]
    /// The authority's sequence number for ``bundle``.
    public let bundleSequence: UInt64
    /// DER roots of federated trust domains, keyed by bare domain name.
    public let federatedBundles: [String: [[UInt8]]]
    /// Read from the leaf rather than supplied beside it.
    public let notAfter: Date

    public enum Invalid: Error, Equatable {
        case emptyChain
        case emptyBundle
        case unreadable(String)
        case identityMismatch(expected: String, found: [String])
        case keyMismatch
    }

    public init(
        identity: SPIFFEIdentity,
        certificateChain: [[UInt8]],
        privateKey: [UInt8],
        bundle: [[UInt8]],
        bundleSequence: UInt64,
        federatedBundles: [String: [[UInt8]]] = [:]
    ) throws {
        guard let leafDER = certificateChain.first else { throw Invalid.emptyChain }
        guard !bundle.isEmpty else { throw Invalid.emptyBundle }

        let leaf: Certificate
        let uris: [String]
        let key: Certificate.PrivateKey
        do {
            leaf = try Certificate(derEncoded: leafDER)
            uris =
                try leaf.extensions.subjectAlternativeNames?.compactMap {
                    if case .uniformResourceIdentifier(let uri) = $0 { return uri }
                    return nil
                } ?? []
            key = try Certificate.PrivateKey(
                pemEncoded: WorkloadAPIConversion.pemEncode(der: Data(privateKey), label: "PRIVATE KEY"))
        } catch {
            // The error can describe the key's bytes, so only its type goes on.
            throw Invalid.unreadable("\(type(of: error))")
        }
        // An X.509-SVID carries exactly one URI, so a second one is as wrong as
        // a different one.
        guard uris == [identity.uri] else {
            throw Invalid.identityMismatch(expected: identity.uri, found: uris)
        }
        guard key.publicKey == leaf.publicKey else { throw Invalid.keyMismatch }

        self.identity = identity
        self.certificateChain = certificateChain
        self.privateKey = privateKey
        self.bundle = bundle
        self.bundleSequence = bundleSequence
        self.federatedBundles = federatedBundles
        self.notAfter = leaf.notValidAfter
    }

    public func belongs(to guest: GuestWorkload) -> Bool { identity.path == guest.spiffePath }
}

extension GuestCredential: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never prints the key: a credential in a log line must stay harmless.
    public var description: String {
        "GuestCredential(\(identity.uri), notAfter: \(notAfter), bundle: \(bundleSequence))"
    }
    public var debugDescription: String { description }
}

/// What a guest may be served right now.
public enum GuestCredentialState: Sendable, Equatable {
    /// Identity is on for this guest and the first credential is on its way.
    /// Callers are asked to retry.
    case issuing
    /// Serve this. A failed renewal keeps publishing the last credential; the
    /// server stops serving it by itself when it expires.
    case issued(GuestCredential)
    /// This guest gets nothing: connections are closed and new ones refused.
    case withheld(GuestIdentityWithheldReason)
}

public enum GuestIdentityWithheldReason: String, Sendable, Equatable {
    /// The registration is disabled, or issuance is off for this guest or host.
    case disabled
    /// The guest was deleted, or its placement moved to another node.
    case notPlaced = "not_placed"
}

/// Where the guest Workload API gets credentials (STR-168 provides the real
/// one; the server never talks to an authority itself).
public protocol GuestCredentialSource: Sendable {
    /// The guest's current state at once, then every change.
    ///
    /// Only the newest state matters, so an implementation should buffer one
    /// (`.bufferingNewest(1)`). Finishing the stream means `.withheld(.notPlaced)`.
    /// Subscribing to a guest the source has not heard of yet yields a
    /// `.withheld` state and stays open, because a sandbox can be running
    /// before its desired state has been processed.
    func states(for guest: GuestWorkload) -> AsyncStream<GuestCredentialState>
}

/// The source for a host where no issuer is configured.
public struct DisabledGuestCredentialSource: GuestCredentialSource {
    public init() {}

    public func states(for guest: GuestWorkload) -> AsyncStream<GuestCredentialState> {
        // Left open on purpose: "off" is a state, not the end of the guest.
        AsyncStream { $0.yield(.withheld(.disabled)) }
    }
}
