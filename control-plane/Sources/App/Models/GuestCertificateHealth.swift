import StratoShared

/// How the certificates of the guests on one host are doing, out of the host's
/// last heartbeat. Only running guests with certificates turned on are counted.
///
/// Counts alone, because these change rarely: the ages in `GuestIdentityHealth`
/// differ in every heartbeat, and each difference would write the agent's row.
struct GuestCertificateHealth: Codable, Sendable, Equatable {
    /// Guests that the control plane refuses a certificate on this host.
    var refused = 0
    /// Guests that have no valid certificate yet, without having been refused one.
    /// Normal for a moment after a guest starts, so it isn't a problem by itself.
    var waiting = 0
    /// Guests whose certificate should have been replaced by now.
    var expiring = 0
    /// Guests whose last request failed.
    var failing = 0
    /// Guests whose identity daemon the host has no connection to.
    var disconnected = 0
    /// Guests whose identity daemon speaks a version that the host doesn't.
    var incompatible = 0
    /// At least this many guests have one of the above. The host doesn't say
    /// which guest has what, so a guest with two problems can't be told from two
    /// guests with one.
    var needingAttention = 0

    init() {}

    init(_ health: GuestIdentityHealth) {
        for kind in [health.optionalVms, health.optionalSandboxes].compactMap(\.self) {
            refused += Int(kind.refused)
            waiting += Int(kind.issuing)
            expiring += Int(kind.expiring)
            failing += Int(kind.failing)
            disconnected += Int(kind.channelsMissing)
            incompatible += Int(kind.channelsIncompatible)
            needingAttention += Int(
                max(kind.refused + kind.expiring, kind.failing, kind.channelsMissing + kind.channelsIncompatible))
        }
    }
}
