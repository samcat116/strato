/// Version of the host↔guest sandbox control protocol carried over vsock.
/// This is separate from ``WireProtocol``: checkpoints freeze a guest init in
/// memory, so both the control plane and the agent validate their recorded or
/// advertised guest version before using one.
public enum SandboxGuestControlProtocol {
    /// v1 introduced health/status and v2 added exec/log streaming. v3 adds
    /// explicit version advertisement plus checkpoint-fork re-identification.
    /// v4 adds in-place NIC reconfiguration, which is what lets a restored
    /// guest take the target sandbox's address instead of the source's
    /// (STR-104).
    ///
    /// This is the oldest version still accepted, and what the VM guest agent
    /// speaks. The two below add to it; neither includes the other.
    public static let currentVersion = 4
    /// Experimental idle control, negotiated from an actual guest handshake.
    public static let idlePolicyVersion = 5
    /// The guest identity channel (STR-170), which is what the published guest
    /// image speaks.
    public static let identityVersion = 6
    public static func supports(_ version: Int) -> Bool {
        version == currentVersion || version == idlePolicyVersion || version == identityVersion
    }

    /// Whether a guest at `version` could have been handed an identity
    /// credential, and so could hold a live private key in checkpointed memory
    /// (STR-382).
    ///
    /// v4 and v5 have no identity channel, so nothing could have been
    /// delivered to them. Every other version answers yes without being listed,
    /// so a later one is fenced without anyone having to remember to.
    public static func canHoldIdentityCredential(_ version: Int) -> Bool {
        !versionsWithoutIdentityChannel.contains(version)
    }

    private static let versionsWithoutIdentityChannel: Set<Int> = [4, 5]
}
