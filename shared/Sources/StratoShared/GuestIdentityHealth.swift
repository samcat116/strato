import Foundation

public typealias GuestIdentityHealth = Strato_Agent_V1_GuestIdentityHealth
extension Strato_Agent_V1_GuestIdentityHealth {
    public init(vms: GuestIdentityKindHealth? = nil, sandboxes: GuestIdentityKindHealth? = nil) {
        self.init()
        if let vms { self.vms = vms }
        if let sandboxes { self.sandboxes = sandboxes }
    }
}

public typealias GuestIdentityKindHealth = Strato_Agent_V1_GuestIdentityKindHealth
extension Strato_Agent_V1_GuestIdentityKindHealth {
    /// No guests yet; everything that isn't given is zero.
    public init(
        issues: GuestCertificateRequestCounts = .none, renewals: GuestCertificateRequestCounts = .none,
        openStreams: Int64 = 0, undelivered: Int64 = 0
    ) {
        self.init()
        self.ready = 0
        self.expiring = 0
        self.issuing = 0
        self.refused = 0
        self.failing = 0
        self.longestFailureSeconds = 0
        self.oldestBundleAgeSeconds = 0
        self.outdatedBundles = 0
        self.channelsConnected = 0
        self.channelsIncompatible = 0
        self.channelsMissing = 0
        self.openStreams = openStreams
        self.undelivered = undelivered
        self.issues = issues
        self.renewals = renewals
    }
}

public typealias GuestCertificateRequestCounts = Strato_Agent_V1_GuestCertificateRequestCounts
extension Strato_Agent_V1_GuestCertificateRequestCounts {
    /// Zeros that are present, as the wire requires.
    public static var none: Self {
        var counts = Self()
        counts.issued = 0
        counts.refused = 0
        counts.unavailable = 0
        counts.unreachable = 0
        counts.rejected = 0
        counts.seconds = 0
        return counts
    }
}
