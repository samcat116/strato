import Foundation

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A move of the host's card onto the uplink bridge, as saved on disk (STR-440).
///
/// It is written before the host changes, so that whatever is left after a crash,
/// a lost connection or a power cut can be undone from it.
public struct HostUplinkMoveRecord: Sendable, Equatable, Codable {
    public enum Phase: String, Sendable, Codable {
        /// Saved, and nothing has changed yet.
        case prepared
        case moving
        /// The host works on the bridge, and waits for the operator to say so.
        case awaitingConfirmation
        case confirmed
        case undoing
        case undone
        /// The host is not as it was before. Someone has to look at it.
        case undoFailed
    }

    public var id: String
    public var phase: Phase
    public var card: String
    public var bridge: String
    public var createdBridge: Bool
    public var previousHardwareAddress: String?
    public var addressing: HostAddressing
    public var sourceFiles: [String]
    public var sourceDigest: String
    /// Host and port. Nil when the operator turned that check off.
    public var controlPlaneHost: String?
    public var controlPlanePort: Int?
    public var needsConfirmation: Bool
    public var checkSeconds: Int
    public var confirmSeconds: Int
    /// The boot in which the move happened. In another one, nothing has started
    /// yet when the move is undone.
    public var bootID: String
    /// Why the move was undone, or what is wrong.
    public var problem: String?

    public init(
        id: String, phase: Phase = .prepared, plan: HostUplinkMovePlan, sourceFiles: [String],
        controlPlane: (host: String, port: Int)?, needsConfirmation: Bool, checkSeconds: Int, confirmSeconds: Int,
        bootID: String
    ) {
        self.id = id
        self.phase = phase
        card = plan.card
        bridge = plan.bridge
        createdBridge = plan.createsBridge
        previousHardwareAddress = plan.previousHardwareAddress
        addressing = plan.addressing
        self.sourceFiles = sourceFiles
        sourceDigest = plan.sourceDigest
        controlPlaneHost = controlPlane?.host
        controlPlanePort = controlPlane?.port
        self.needsConfirmation = needsConfirmation
        self.checkSeconds = checkSeconds
        self.confirmSeconds = confirmSeconds
        self.bootID = bootID
    }

    /// Whether the host may be between its two setups.
    public var isUnresolved: Bool { phase != .confirmed && phase != .undone }

    /// The `ovs-vsctl` arguments that take the card off the bridge. The bridge
    /// goes too, if the move created it and nothing else uses it by now.
    public func detachArguments(bridgeIsUnused: Bool) -> [String] {
        var arguments = ["--if-exists", "del-port", bridge, card, "--"]
        if createdBridge, bridgeIsUnused { return arguments + ["--if-exists", "del-br", bridge] }
        arguments += ["--if-exists", "remove", "bridge", bridge, "external_ids", HostUplinkMovePlan.moveKey, "--"]
        if let address = previousHardwareAddress {
            arguments += ["--if-exists", "set", "bridge", bridge, "other-config:hwaddr=\"\(address)\""]
        } else {
            arguments += ["--if-exists", "remove", "bridge", bridge, "other-config", "hwaddr"]
        }
        return arguments + ["--", "--if-exists", "clear", "interface", bridge, "mtu_request"]
    }
}

/// Where a move is saved, and what keeps the agent off the bridge meanwhile.
public struct HostUplinkMoveStore: Sendable {
    /// In `/etc`, because it is needed at boot before other file systems and the
    /// network are there.
    public static let standard = HostUplinkMoveStore(
        recordPath: "/etc/strato/host-uplink-move.json", runtimeDirectory: "/run/strato")

    public let recordPath: String
    private let runtimeDirectory: String

    public init(recordPath: String, runtimeDirectory: String) {
        self.recordPath = recordPath
        self.runtimeDirectory = runtimeDirectory
    }

    /// Nil when this host's card was never moved.
    public func load() throws -> HostUplinkMoveRecord? {
        guard FileManager.default.fileExists(atPath: recordPath) else { return nil }
        return try JSONDecoder().decode(
            HostUplinkMoveRecord.self, from: Data(contentsOf: URL(fileURLWithPath: recordPath)))
    }

    public func save(_ record: HostUplinkMoveRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DurableFileWriter().write(encoder.encode(record), to: recordPath, permissions: 0o644)
    }

    private var confirmationPath: String { "\(runtimeDirectory)/host-uplink-confirmed" }

    /// Tells the process that runs the move that the operator can still reach the
    /// host. Only that process decides, so a late confirmation can't cross with
    /// an undo.
    public func confirm(_ record: HostUplinkMoveRecord) throws {
        try DurableFileWriter().write(Data(record.id.utf8), to: confirmationPath)
    }

    public func isConfirmed(_ record: HostUplinkMoveRecord) -> Bool {
        (try? String(contentsOfFile: confirmationPath, encoding: .utf8)) == record.id
    }

    /// Whoever holds it may change the uplink bridge. Nil while someone else does.
    ///
    /// The agent takes it for each sync. It could otherwise attach the card in the
    /// moment in which a move has left it without an address.
    public func lock() throws -> HostUplinkLock? {
        // An agent without root can't take part, but still reads the record.
        guard geteuid() == 0 else { return HostUplinkLock() }
        try FileManager.default.createDirectory(atPath: runtimeDirectory, withIntermediateDirectories: true)
        return try HostUplinkLock(path: "\(runtimeDirectory)/host-uplink.lock")
    }
}

/// Released when the value goes away, or when the process ends.
public final class HostUplinkLock: Sendable {
    private let descriptor: CInt

    fileprivate init() { descriptor = -1 }

    fileprivate init?(path: String) throws {
        let file = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw DurableFileWriteError(operation: "open", path: path, errorNumber: errno) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(file)
            return nil
        }
        descriptor = file
    }

    deinit {
        guard descriptor >= 0 else { return }
        // A child that is starting now has a copy of the descriptor.
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
}
