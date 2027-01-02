import Foundation
import StratoShared

// What two agents say to each other while they move a running VM (STR-13,
// ADR 0015). The connection underneath is mutually authenticated and pinned to
// the peer the control plane named, so nothing here carries a credential.

/// The first and only message format of the peer link. A peer that speaks a
/// different version is refused before it can change anything.
public struct LiveMigrationEnvelope: Codable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let message: LiveMigrationMessage

    public init(_ message: LiveMigrationMessage) {
        self.version = Self.currentVersion
        self.message = message
    }

    private struct VersionProbe: Decodable { let version: Int }

    public static func decode(_ data: Data) throws -> LiveMigrationMessage {
        let decoder = JSONDecoder()
        let version = try decoder.decode(VersionProbe.self, from: data).version
        guard version == currentVersion else { throw LiveMigrationError.unsupportedPeerVersion(version) }
        return try decoder.decode(Self.self, from: data).message
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
}

public enum LiveMigrationMessage: Codable, Sendable {
    /// Source to target: the guest, and what the target needs to receive it.
    case offer(LiveMigrationOffer)
    /// Target to source: a hypervisor is waiting for the guest's memory.
    case accepted(LiveMigrationAcceptance)
    /// Target to source: this migration will not happen, and why. The guest is
    /// not on the target and never will be under this migration id.
    case refused(reason: String)
    /// Source to target, on a second connection: what follows `streamReady` is
    /// the hypervisor's own migration stream.
    case stream(migrationId: UUID)
    case diskStream(migrationId: UUID)
    case streamReady
    /// Source to target: the source's hypervisor is done sending.
    case finish(succeeded: Bool, cookie: Data)
    /// Source to target, on a fresh connection: where is the guest?
    case status(migrationId: UUID)
    /// Target to source: the answer to `finish` and `status`.
    case outcome(LiveMigrationOutcome)
}

/// Where the target says the guest is. Only the first two settle anything.
public enum LiveMigrationOutcome: Codable, Sendable, Equatable {
    /// The guest runs on the target. The source's copy must go.
    case running(cookie: Data)
    /// The guest is not on the target and never will be under this migration
    /// id. The source may resume its copy.
    case absent(reason: String?)
    /// The target cannot tell yet, or does not know the migration.
    case undecided
}

public struct LiveMigrationOffer: Codable, Sendable {
    public let migrationId: UUID
    public let vmId: String
    /// The live document libvirt began the migration with.
    public let domainXML: String
    /// The definition the guest boots from next time.
    public let persistentXML: String
    public let cookie: Data
    /// The VM's own directory on the source, which the documents point into.
    public let vmDirectory: String
    /// The source's OVN chassis, so traffic keeps flowing there until the
    /// guest announces itself from the target.
    public let chassisName: String?
    public let cpuFeatures: [String]
    /// The source's manifest entry: sizing in effect and edges already applied.
    public let entry: VMManifestEntry
    /// The NoCloud seed, byte for byte: the guest may have it mounted.
    public let seedISO: Data?

    public init(
        migrationId: UUID, vmId: String, domainXML: String, persistentXML: String, cookie: Data,
        vmDirectory: String, chassisName: String?, cpuFeatures: [String], entry: VMManifestEntry, seedISO: Data?
    ) {
        self.migrationId = migrationId
        self.vmId = vmId
        self.domainXML = domainXML
        self.persistentXML = persistentXML
        self.cookie = cookie
        self.vmDirectory = vmDirectory
        self.chassisName = chassisName
        self.cpuFeatures = cpuFeatures
        self.entry = entry
        self.seedISO = seedISO
    }
}

/// What the source's hypervisor needs to know about the prepared target.
public struct LiveMigrationAcceptance: Codable, Sendable, Equatable {
    public let cookie: Data
    /// The offered documents, with the target's own paths and addresses.
    public let domainXML: String
    public let persistentXML: String

    public init(cookie: Data, domainXML: String, persistentXML: String) {
        self.cookie = cookie
        self.domainXML = domainXML
        self.persistentXML = persistentXML
    }
}

public enum LiveMigrationError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedPeerVersion(Int)
    case unexpectedMessage
    case refusedByTarget(String)
    case notEligible(String)
    case missingCPUFeatures([String])
    case journalUnwritable
    case manifestUnwritable
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unsupportedPeerVersion(let version):
            return "the other agent speaks live-migration version \(version), which this agent does not"
        case .unexpectedMessage: return "the other agent sent a message that does not fit this migration"
        case .refusedByTarget(let reason): return "the target refused the VM: \(reason)"
        case .notEligible(let reason): return reason
        case .missingCPUFeatures(let features):
            return "the target host's CPU lacks features the guest may be using: "
                + features.prefix(8).joined(separator: ", ") + (features.count > 8 ? ", …" : "")
        case .journalUnwritable: return "this agent could not record the migration on disk"
        case .manifestUnwritable: return "this agent could not record the VM in its manifest"
        case .cancelled: return "the migration was cancelled"
        }
    }
}

/// Compares what two hosts' processors offer. A guest of CPU type `host` was
/// started with the source's own CPU, so it may be using anything the source has.
public enum HostCPUFeatures {
    public static func parse(cpuinfo: String) -> Set<String> {
        for line in cpuinfo.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            if key == "flags" || key == "Features" { return Set(parts[1].split(separator: " ").map(String.init)) }
        }
        return []
    }

    public static func current() -> Set<String> {
        (try? String(contentsOfFile: "/proc/cpuinfo", encoding: .utf8)).map(parse) ?? []
    }

    /// Flags that describe the host's own state or its kernel's choices rather
    /// than anything a guest can execute.
    private static let hostOnly: Set<String> = [
        "arch_perfmon", "aperfmperf", "nonstop_tsc", "rep_good", "nopl", "xtopology", "cpuid", "tpr_shadow",
        "flexpriority", "ept", "vpid", "ept_ad", "vnmi", "dtherm", "ida", "arat", "pln", "pts", "hwp", "hwp_notify",
        "hwp_act_window", "hwp_epp", "hwp_pkg_req", "hfi", "acpi", "tm", "tm2", "ht", "pbe", "est", "epb", "monitor",
        "ds_cpl", "dtes64", "pebs", "bts", "ibpb_exit_to_user", "cpuid_fault", "constant_tsc", "tsc_known_freq",
    ]

    public static func missing(from target: Set<String>, neededBy source: [String]) -> [String] {
        Set(source).subtracting(target).subtracting(hostOnly).sorted()
    }
}
