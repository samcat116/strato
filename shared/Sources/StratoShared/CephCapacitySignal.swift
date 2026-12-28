/// Per-disk conditions that affect cluster admission even when muted in Ceph.
/// The agent forwards these checks and the control plane applies its usage
/// and freshness thresholds alongside them.
public enum CephCapacitySignal: Sendable, Equatable {
    case nearFull
    case full

    public init?(code: String) {
        switch code {
        case "OSD_NEARFULL", "OSD_BACKFILLFULL": self = .nearFull
        case "OSD_FULL": self = .full
        default: return nil
        }
    }
}
