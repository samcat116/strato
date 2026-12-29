import Fluent
import Foundation
import StratoShared
import Vapor

/// How the objects of a gateway that Strato runs are kept on the cluster's hosts.
/// The names tell how many parts hold data, and how many more there are to replace
/// lost ones.
///
/// Splitting in two and one isn't offered: Ceph stops taking writes for some
/// objects as soon as one host is away.
enum ObjectStorageDataLayout: String, Codable, CaseIterable, Sendable {
    /// As many copies as the cluster keeps of volumes.
    case replicated
    case erasure22 = "erasure-2-2"
    case erasure42 = "erasure-4-2"

    var erasureCode: DesiredCephErasureCode? {
        switch self {
        case .replicated: nil
        case .erasure22: DesiredCephErasureCode(dataParts: 2, codingParts: 2)
        case .erasure42: DesiredCephErasureCode(dataParts: 4, codingParts: 2)
        }
    }

    /// Every part goes to another host. Nil when the copies decide.
    var hostCount: Int? { erasureCode.map { Int($0.dataParts + $0.codingParts) } }
}

struct UpsertManagedObjectStorageGatewayRequest: Content, ValidatedRequestBody {
    /// The name that S3 clients use. Somebody has to point it at `virtualAddress`.
    var hostname: String
    /// 443 when this is left out.
    var port: Int?
    /// An unused address in the network of the cluster's hosts. It moves to another
    /// host when the one that has it fails.
    var virtualAddress: String
    /// The certificate for `hostname`, then those between it and its authority, as
    /// PEM. The one there is stays when this is left out.
    var certificate: String?
    /// The certificate's private key, as PEM. The same goes for it.
    var privateKey: String?
    /// PEM certificates that agents trust for the gateway, besides their hosts' own.
    var caCertificates: String?
    /// Can't be changed later. `replicated` when this is left out.
    var dataLayout: ObjectStorageDataLayout?

    mutating func validate() throws {
        hostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard DNSNameSyntax.isValidDomainName(hostname), IPv4Address(hostname) == nil else {
            throw Abort(.badRequest, reason: "'hostname' must be a DNS name, like s3.example.com")
        }
        // The gateways and HAProxy's status page have these on the same hosts.
        guard (1...65535).contains(port ?? 443), port != 7480, port != 1967 else {
            throw Abort(.badRequest, reason: "'port' must be between 1 and 65535, and not 1967 or 7480")
        }
        virtualAddress = virtualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard IPv4Address(virtualAddress) != nil || IPv6Address(virtualAddress) != nil else {
            throw Abort(.badRequest, reason: "'virtualAddress' must be an IP address, without a prefix length")
        }
        caCertificates = try UpsertObjectStorageGatewayRequest.caCertificates(caCertificates)
    }
}

/// What `ObjectStorageGatewayResponse` adds for a gateway that Strato runs.
struct ManagedObjectStorageGatewayResponse: Content {
    let hostname: String?
    let port: Int
    /// Where the hostname has to point.
    let virtualAddress: String?
    let dataLayout: ObjectStorageDataLayout
    let certificateExpiresAt: Date?
    /// When it first ran. Projects' buckets wait until then.
    let deployedAt: Date?
    /// The hosts whose gateway runs.
    let hostnames: [String]
    /// Whether the cluster runs it with the settings above.
    let isRunning: Bool
    /// Why the gateway can't be set up, or its settings don't get to the cluster.
    let issue: String?
}

/// The S3 gateway that a site's managed Ceph cluster runs (#1679).
///
/// The cluster's storage controller sets it up as a part of the cluster. From then
/// on an agent manages the projects' space on it as on an external one, with an
/// administrator's key that Strato made up itself.
enum ManagedObjectStorageGateway {
    // MARK: Changing

    /// Sets the gateway of a site up, or changes its settings. `cluster` must be
    /// locked, and then the site's membership.
    static func upsert(
        _ request: UpsertManagedObjectStorageGatewayRequest, on cluster: CephCluster,
        secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> ObjectStorageGateway {
        let instant = try await ClusterClock.read(on: db)
        let siteID = cluster.$site.id
        let existing = try await ObjectStorageGateway.query(on: db).filter(\.$site.$id == siteID).first()
        if let existing, !existing.managed {
            throw Abort(
                .conflict,
                reason: "Somebody else's S3 gateway is registered for this site. Remove it from Strato first")
        }
        guard cluster.bootstrappedAt != nil, let plan = cluster.plan, plan.hasPool else {
            throw Abort(
                .conflict,
                reason: "The site's Ceph cluster can't hold data yet. It needs a disk on enough hosts first")
        }
        guard try await canRunGateway(cluster, on: db) else {
            throw Abort(
                .conflict,
                reason: "The agent of the cluster's storage controller is too old to run an S3 gateway. Update it")
        }

        let gateway: ObjectStorageGateway
        if let id = existing?.id, let locked = try await ObjectStorageAuthority.locked(id, on: db) {
            gateway = locked
        } else {
            let secret = StoredSecret(
                purpose: .objectStorageGatewayKey,
                encryptedValue: try secrets.encrypt(ObjectStorageKey.newSecretKey()))
            try await secret.save(on: db)
            gateway = ObjectStorageGateway(siteID: siteID, secretKeyRef: try secret.requireID())
            gateway.managed = true
            gateway.accessKey = ObjectStorageKey.newAccessKey()
        }
        try choose(request.dataLayout, for: gateway, plan: plan)
        gateway.virtualAddress = try virtualAddress(request.virtualAddress, in: plan)
        try await setCertificate(request, of: gateway, secrets: secrets, at: instant.date, on: db)

        let port = request.port ?? 443
        gateway.endpoint = "https://\(request.hostname)\(port == 443 ? "" : ":\(port)")"
        gateway.adminEndpoint = gateway.endpoint
        gateway.caCertificates = request.caCertificates
        try await gateway.forgetObservation(on: db)
        _ = try await ObjectStorageAuthority.choose(for: gateway, at: instant, on: db)
        try await gateway.save(on: db)

        // What the storage controller said was about the settings before.
        cluster.contents?.objectGateway = nil
        _ = try await ManagedCephCluster.replan(cluster, at: instant, on: db)
        try await cluster.save(on: db)
        return gateway
    }

    private static func choose(
        _ wanted: ObjectStorageDataLayout?, for gateway: ObjectStorageGateway, plan: CephClusterPlan
    ) throws {
        let current = plan.objectLayout
        let layout = wanted ?? current ?? .replicated
        gateway.dataLayout = layout
        if let current {
            guard current == layout else {
                throw Abort(
                    .conflict,
                    reason: "The cluster keeps objects as '\(current.rawValue)', and Ceph can't change that later")
            }
            return
        }
        guard let count = layout.hostCount else { return }
        guard plan.replicaCount > 1 else {
            throw Abort(
                .conflict,
                reason: "The cluster keeps one copy of everything, also of what tells where the parts of an object "
                    + "are. Have it keep three before you choose '\(layout.rawValue)'")
        }
        let hosts = plan.hosts.count { !$0.devicePaths.isEmpty }
        guard hosts >= count else {
            throw Abort(
                .conflict,
                reason: "'\(layout.rawValue)' needs disks on \(count) hosts, and the cluster has them on \(hosts)")
        }
    }

    /// `text` with the length of the prefix of the hosts' network.
    static func virtualAddress(_ text: String, in plan: CephClusterPlan) throws -> String {
        // The gateway runs beside the monitors.
        let hosts = plan.hosts.filter(\.runsMonitor)
        let networks = Set(hosts.map(\.network))
        guard networks.count == 1, let network = networks.first else {
            throw Abort(
                .conflict,
                reason: "The hosts with the cluster's monitors are in different networks "
                    + "(\(networks.sorted().joined(separator: ", "))), so no address can move between them")
        }
        if let host = plan.hosts.first(where: { isSame($0.address, text) }) {
            throw Abort(.badRequest, reason: "'virtualAddress' is the address of \(host.hostname). It must be unused")
        }
        if let cidr = IPv4CIDR(network), let address = IPv4Address(text) {
            // The first and the last address of a network are no host's.
            let isReserved = cidr.prefix < 31 && [0, ~cidr.mask].contains(address.raw & ~cidr.mask)
            if cidr.contains(address), !isReserved { return "\(address)/\(cidr.prefix)" }
        } else if let cidr = IPv6CIDR(network), let address = IPv6Address(text), cidr.contains(address) {
            return "\(address)/\(cidr.prefix)"
        }
        throw Abort(
            .badRequest,
            reason: "'virtualAddress' must be an unused address in \(network), the network of the cluster's hosts")
    }

    private static func isSame(_ left: String, _ right: String) -> Bool {
        if let left = IPv4Address(left), let right = IPv4Address(right) { return left == right }
        if let left = IPv6Address(left), let right = IPv6Address(right) { return left == right }
        return left == right
    }

    private static func setCertificate(
        _ request: UpsertManagedObjectStorageGatewayRequest, of gateway: ObjectStorageGateway,
        secrets: SecretsEncryptionService, at now: Date, on db: any Database
    ) async throws {
        var stored: StoredSecret?
        if let id = gateway.$certificateKey.id { stored = try await StoredSecret.find(id, on: db) }
        guard let chain = request.certificate ?? gateway.certificate else {
            throw Abort(.badRequest, reason: "'certificate' is required to set up a gateway")
        }
        guard let key = try request.privateKey ?? stored.map({ try secrets.decrypt($0.encryptedValue) }) else {
            throw Abort(.badRequest, reason: "'privateKey' is required to set up a gateway")
        }
        let certificate = try GatewayCertificate(chain: chain, privateKey: key)
        try certificate.validate(for: request.hostname, at: now)
        gateway.certificate = certificate.chain
        let encrypted = try secrets.encrypt(certificate.privateKey)
        if let stored {
            stored.encryptedValue = encrypted
            try await stored.save(on: db)
        } else {
            let secret = StoredSecret(purpose: .objectStorageGatewayCertificateKey, encryptedValue: encrypted)
            try await secret.save(on: db)
            gateway.$certificateKey.id = try secret.requireID()
        }
    }

    /// Turns the gateway of a cluster that Strato is about to forget into an
    /// external one, which it is from then on. `cluster` must be locked.
    static func release(from cluster: CephCluster, on db: any Database) async throws {
        guard let id = try await gateway(of: cluster, on: db)?.requireID(),
            let gateway = try await ObjectStorageAuthority.locked(id, on: db)
        else { return }
        guard gateway.deployedAt != nil else {
            throw Abort(
                .conflict, reason: "The site's S3 gateway is still being set up on this cluster. Remove it first")
        }
        let secretID = gateway.$certificateKey.id
        gateway.managed = false
        gateway.virtualAddress = nil
        gateway.certificate = nil
        gateway.$certificateKey.id = nil
        gateway.dataLayout = nil
        gateway.deployedAt = nil
        // Changes that the cluster didn't get will never be made.
        if let last = gateway.deployedSettings, last != address(of: gateway) {
            gateway.endpoint = last.endpoint
            gateway.adminEndpoint = last.endpoint
            gateway.caCertificates = last.caCertificates
            try await gateway.forgetObservation(on: db)
        }
        gateway.deployedSettings = nil
        try await gateway.save(on: db)
        if let secretID { try await StoredSecret.query(on: db).filter(\.$id == secretID).delete() }
    }

    // MARK: The cluster's side

    static func gateway(of cluster: CephCluster, on db: any Database) async throws -> ObjectStorageGateway? {
        try await ObjectStorageGateway.query(on: db)
            .filter(\.$site.$id == cluster.$site.id).filter(\.$managed == true).first()
    }

    static func canRunGateway(_ cluster: CephCluster, on db: any Database) async throws -> Bool {
        guard let controllerID = cluster.$storageControllerAgent.id else { return false }
        return try await canRunGateway(cluster, controllerID: controllerID, on: db)
    }

    /// Whether `cluster`'s gateway works with this agent as storage controller.
    static func canRunGateway(
        _ cluster: CephCluster, controllerID: UUID, on db: any Database
    ) async throws -> Bool {
        try await StorageControllerAuthority.agents(
            siteID: cluster.$site.id, supporting: AgentProtocolCompatibility.cephObjectGateway, on: db
        ).contains(controllerID)
    }

    /// What the storage controller is to run. Fails when a secret can't be read,
    /// because a gateway that is left out is one that stops.
    static func desired(
        for cluster: CephCluster, secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> DesiredCephObjectGateway? {
        guard cluster.plan?.objectGateway != nil, let gateway = try await gateway(of: cluster, on: db) else {
            return nil
        }
        guard let address = gateway.virtualAddress, let certificate = gateway.certificate,
            let keyID = gateway.$certificateKey.id, let hostname = gateway.hostname,
            let certificateKey = try await StoredSecret.find(keyID, on: db),
            let secretKey = try await StoredSecret.find(gateway.$secretKey.id, on: db)
        else { throw Abort(.internalServerError, reason: "The cluster's S3 gateway is incomplete") }
        return DesiredCephObjectGateway(
            revision: try revision(of: gateway), hostname: hostname, port: Int64(gateway.port), virtualAddress: address,
            certificateAndKey: certificate + (try secrets.decrypt(certificateKey.encryptedValue)),
            accessKey: gateway.accessKey, secretKey: try secrets.decrypt(secretKey.encryptedValue),
            erasureCode: gateway.dataLayout?.erasureCode)
    }

    private static func revision(of gateway: ObjectStorageGateway) throws -> String {
        CephClusterPlan.ObjectGateway(id: try gateway.requireID(), revision: gateway.generation).reportedRevision
    }

    private static func address(of gateway: ObjectStorageGateway) -> ObjectStorageGatewayAddress {
        ObjectStorageGatewayAddress(endpoint: gateway.endpoint, caCertificates: gateway.caCertificates)
    }

    /// Records that the gateway runs. Returns whether that is news, for then an
    /// agent can start to manage it. The cluster must be locked.
    static func record(
        _ report: ObservedCephObjectGateway, of cluster: CephCluster, at instant: ClusterInstant, on db: any Database
    ) async throws -> Bool {
        guard report.isRunning, let known = try await gateway(of: cluster, on: db),
            // One about other settings, or an earlier gateway, says nothing about this.
            report.revision == (try revision(of: known)),
            known.deployedAt == nil || known.deployedSettings != address(of: known),
            let gateway = try await ObjectStorageAuthority.locked(known.requireID(), on: db)
        else { return false }
        let isNews = gateway.deployedAt == nil
        if isNews { gateway.deployedAt = instant.date }
        gateway.deployedSettings = address(of: gateway)
        try await gateway.save(on: db)
        return isNews
    }

    // MARK: Response

    static func response(
        for gateway: ObjectStorageGateway, at instant: ClusterInstant, on db: any Database
    ) async throws -> ManagedObjectStorageGatewayResponse? {
        guard gateway.managed else { return nil }
        let cluster = try await CephCluster.query(on: db)
            .filter(\.$site.$id == gateway.$site.id).filter(\.$managed == true).first()
        var issue: String?
        if let cluster {
            let controller = try await cluster.$storageControllerAgent.get(on: db)
            issue = StorageControllerAuthority.issue(cluster: cluster, controller: controller, at: instant)
            if issue == nil, try await !canRunGateway(cluster, on: db) {
                issue =
                    "The agent of the cluster's storage controller is too old to run an S3 gateway. Update it"
            }
            issue = cluster.contents?.objectGateway?.lastError ?? issue
        }
        return ManagedObjectStorageGatewayResponse(
            hostname: gateway.hostname, port: gateway.port,
            virtualAddress: gateway.virtualAddress.flatMap { $0.split(separator: "/").first.map(String.init) },
            dataLayout: gateway.dataLayout ?? .replicated,
            certificateExpiresAt: gateway.certificate.flatMap(GatewayCertificate.expiry(ofChain:)),
            deployedAt: gateway.deployedAt, hostnames: cluster?.contents?.objectGateway?.hostnames ?? [],
            isRunning: cluster?.contents?.objectGateway?.isRunning ?? false,
            issue: issue)
    }
}
