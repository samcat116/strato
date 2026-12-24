/// The trust domain every identity Strato issues lives in: the control plane's
/// own, its agents' and its guests'.
enum PlatformTrustDomain {
    /// Default used by model/test convenience initializers. Runtime SPIRE
    /// services use the startup-resolved `spireTrustDomain` setting instead.
    static let current = "strato.local"
}
