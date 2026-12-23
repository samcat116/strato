import Foundation
import Libvirt
import Logging
import NIOCore
import NIOFoundationCompat
import StratoAgentCore
import StratoShared

// libvirt's side of a live migration (STR-13, ADR 0015).
//
// `virsh migrate` needs one client that can reach both daemons. Here neither
// host can reach the other's libvirtd: each agent drives its own daemon through
// its half of libvirt's version 3 migration handshake, and the agents carry the
// cookies between them.
//
//     source                      target
//     Begin3    -> xml, cookie
//                                 Prepare3  -> cookie; QEMU listens
//     Perform3  -> cookie         (memory flows; source guest ends up paused)
//                                 Finish3   -> guest runs here
//     Confirm3  -> guest removed, or resumed

enum LibvirtMigration {
    /// `virDomainMigrateFlags`.
    ///
    /// The final pause is left at QEMU's default limit of 300 ms: it keeps
    /// copying while the guest runs until what is left fits in that.
    enum Flag {
        static let live: UInt32 = 1 << 0
        static let persistDestination: UInt32 = 1 << 3
        static let undefineSource: UInt32 = 1 << 4
        static let changeProtection: UInt32 = 1 << 8
        static let abortOnError: UInt32 = 1 << 12
        /// Slows the guest's vCPUs down if it writes memory faster than the
        /// link can carry it, so that a busy guest still gets there.
        static let autoConverge: UInt32 = 1 << 13
    }

    static let flags =
        Flag.live | Flag.persistDestination | Flag.undefineSource | Flag.changeProtection | Flag.abortOnError
        | Flag.autoConverge

    static func string(_ field: String, _ value: String) -> TypedParam {
        TypedParam(field: field, value: .string(value))
    }

    static func uri(_ socketPath: String) -> String { "unix://" + socketPath }

    static func deadline(seconds: Int = StageBudget.hypervisorSpawnSeconds) -> NIODeadline {
        .now() + .seconds(Int64(seconds))
    }

    static func number(_ field: String, in params: [TypedParam]) -> Int64? {
        switch params.first(where: { $0.field == field })?.value {
        case .ullong(let value): return Int64(clamping: value)
        case .llong(let value): return value
        case .uint(let value): return Int64(value)
        case .int(let value): return Int64(value)
        default: return nil
        }
    }

    enum Side: String {
        /// QEMU listens, and the agent connects.
        case incoming
        /// The agent listens, and libvirt connects on QEMU's behalf.
        case outgoing
    }

    /// Where QEMU and the agent meet. AppArmor confines a libvirt guest to the
    /// files its document names, plus a few patterns of libvirt's own; the one
    /// for an incoming tunnelled migration is the only one that fits, and it
    /// holds on the sending side as well.
    static func socketPath(
        _ side: Side, vmId: String, vmDirectory: String, runtimeDirectory: String = "/run/libvirt/qemu"
    ) -> String {
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        guard files.fileExists(atPath: runtimeDirectory, isDirectory: &isDirectory), isDirectory.boolValue,
            side == .incoming || files.isWritableFile(atPath: runtimeDirectory)
        else { return (vmDirectory as NSString).appendingPathComponent("\(side.rawValue).sock") }
        return "\(runtimeDirectory)/strato-\(side.rawValue).tunnelmigrate.dest.\(vmId)"
    }
}

/// Owns one libvirt connection for as long as one migration needs it. libvirt
/// ties a migration to the connection that began it, and tears an incoming
/// guest down when that connection goes, so it is never the shared one.
final class LibvirtOutgoingMigration: OutgoingMigration {
    let offer: LiveMigrationOffer
    let socketPath: String
    private let client: LibvirtClient
    private let domain: Domain

    private init(offer: LiveMigrationOffer, socketPath: String, client: LibvirtClient, domain: Domain) {
        self.offer = offer
        self.socketPath = socketPath
        self.client = client
        self.domain = domain
    }

    static func begin(
        uri: String, vmId: String, vmDirectory: String, logger: Logger,
        makeOffer: (_ domainXML: String, _ persistentXML: String, _ cookie: Data) throws -> LiveMigrationOffer
    ) async throws -> LibvirtOutgoingMigration {
        let client = try await LibvirtClient.connect(to: uri, logger: logger)
        do {
            let domain = try await client.domainLookupByName(name: vmId, deadline: LibvirtMigration.deadline())
            let persistent = try await client.domainGetXMLDesc(
                dom: domain, flags: LibvirtDomain.xmlInactive | LibvirtDomain.xmlMigratable,
                deadline: LibvirtMigration.deadline())
            var begun = try await client.domainMigrateBegin3Params(
                dom: domain, params: [], flags: LibvirtMigration.flags, deadline: LibvirtMigration.deadline())
            let cookie = begun.cookieOut.readData(length: begun.cookieOut.readableBytes) ?? Data()
            return LibvirtOutgoingMigration(
                offer: try makeOffer(begun.xml, persistent, cookie),
                socketPath: LibvirtMigration.socketPath(.outgoing, vmId: vmId, vmDirectory: vmDirectory),
                client: client, domain: domain)
        } catch {
            try? await client.close()
            throw error
        }
    }

    func perform(accepted: LiveMigrationAcceptance) async throws -> Data {
        var sent = try await client.domainMigratePerform3Params(
            dom: domain, dconnuri: nil,
            params: [
                LibvirtMigration.string("destination_xml", accepted.domainXML),
                LibvirtMigration.string("persistent_xml", accepted.persistentXML),
                LibvirtMigration.string("migrate_uri", LibvirtMigration.uri(socketPath)),
            ],
            cookieIn: ByteBuffer(data: accepted.cookie), flags: LibvirtMigration.flags,
            // Lasts as long as the transfer, which the control plane limits.
            // Without a deadline the client would give up after 30 seconds.
            deadline: .distantFuture)
        return sent.readData(length: sent.readableBytes) ?? Data()
    }

    /// libvirt counts the job as current until `confirm`, also once the last
    /// byte is sent.
    func progress() async -> LiveMigrationProgress? {
        guard
            let stats = try? await client.domainGetJobStats(
                dom: domain, flags: 0, deadline: LibvirtMigration.deadline(seconds: 5)),
            let transferred = LibvirtMigration.number("data_processed", in: stats.params),
            let remaining = LibvirtMigration.number("data_remaining", in: stats.params),
            // Both are zero again once a transfer has failed.
            transferred > 0
        else { return nil }
        return LiveMigrationProgress(
            transferredBytes: transferred, remainingBytes: remaining,
            downtimeMs: LibvirtMigration.number("downtime", in: stats.params))
    }

    func confirm(moved: Bool, cookie: Data) async throws {
        try await client.domainMigrateConfirm3Params(
            dom: domain, params: [], cookieIn: ByteBuffer(data: cookie), flags: LibvirtMigration.flags,
            cancelled: moved ? 0 : 1, deadline: LibvirtMigration.deadline())
    }

    func close() async {
        try? await client.close()
        try? FileManager.default.removeItem(atPath: socketPath)
    }
}

final class LibvirtIncomingMigration: IncomingMigration {
    let acceptance: LiveMigrationAcceptance
    let socketPath: String
    private let client: LibvirtClient
    private let vmId: String

    private init(acceptance: LiveMigrationAcceptance, socketPath: String, client: LibvirtClient, vmId: String) {
        self.acceptance = acceptance
        self.socketPath = socketPath
        self.client = client
        self.vmId = vmId
    }

    private static func parameters(vmId: String, domainXML: String, socketPath: String) -> [TypedParam] {
        [
            LibvirtMigration.string("destination_name", vmId),
            LibvirtMigration.string("destination_xml", domainXML),
            LibvirtMigration.string("migrate_uri", LibvirtMigration.uri(socketPath)),
        ]
    }

    static func prepare(
        uri: String, vmId: String, vmDirectory: String, domainXML: String, persistentXML: String, cookie: Data,
        logger: Logger
    ) async throws -> LibvirtIncomingMigration {
        let socketPath = LibvirtMigration.socketPath(.incoming, vmId: vmId, vmDirectory: vmDirectory)
        try? FileManager.default.removeItem(atPath: socketPath)
        let client = try await LibvirtClient.connect(to: uri, logger: logger)
        do {
            var prepared = try await client.domainMigratePrepare3Params(
                params: parameters(vmId: vmId, domainXML: domainXML, socketPath: socketPath),
                cookieIn: ByteBuffer(data: cookie), flags: LibvirtMigration.flags,
                deadline: LibvirtMigration.deadline(seconds: 120))
            return LibvirtIncomingMigration(
                acceptance: LiveMigrationAcceptance(
                    cookie: prepared.cookieOut.readData(length: prepared.cookieOut.readableBytes) ?? Data(),
                    domainXML: domainXML, persistentXML: persistentXML),
                socketPath: socketPath, client: client, vmId: vmId)
        } catch {
            try? await client.close()
            throw error
        }
    }

    func finish(succeeded: Bool, cookie: Data) async throws -> Data {
        var finished = try await client.domainMigrateFinish3Params(
            params: Self.parameters(vmId: vmId, domainXML: acceptance.domainXML, socketPath: socketPath),
            cookieIn: ByteBuffer(data: cookie), flags: LibvirtMigration.flags, cancelled: succeeded ? 0 : 1,
            deadline: LibvirtMigration.deadline(seconds: 120))
        return finished.cookieOut.readData(length: finished.cookieOut.readableBytes) ?? Data()
    }

    func close() async {
        try? await client.close()
        try? FileManager.default.removeItem(atPath: socketPath)
    }
}
