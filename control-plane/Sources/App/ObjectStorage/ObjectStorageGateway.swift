import Fluent
import Foundation
import StratoShared
import Vapor

/// The S3 gateway of a site: a Ceph Object Gateway that somebody else runs and
/// an operator registered (ADR 0014, #1676), or a `managed` one that the site's
/// own Ceph cluster runs (`ManagedObjectStorageGateway`).
final class ObjectStorageGateway: Model, @unchecked Sendable {
    static let schema = "object_storage_gateways"

    /// What an agent reported longer ago than this says nothing about now. Agents
    /// report at least every five minutes.
    static let observationStaleAfter: TimeInterval = 15 * 60

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "site_id")
    var site: Site

    /// The URL that S3 clients use, without a slash at the end.
    @Field(key: "endpoint")
    var endpoint: String

    /// Where the Admin Ops API is, as the site's agents reach it.
    @Field(key: "admin_endpoint")
    var adminEndpoint: String

    /// PEM certificates that agents trust for both, besides the host's own.
    @OptionalField(key: "ca_certificates")
    var caCertificates: String?

    /// The gateway's administrator, whose secret key is in `secretKey`.
    @Field(key: "access_key")
    var accessKey: String

    @Parent(key: "secret_key_ref")
    var secretKey: StoredSecret

    /// Every change of the settings above raises it, so that nobody takes what an
    /// agent found with earlier ones for news about these.
    @Field(key: "generation")
    var generation: Int64

    /// The one agent of the site that talks to the gateway. See
    /// `ObjectStorageAuthority`.
    @OptionalParent(key: "managing_agent_id")
    var managingAgent: Agent?

    /// Until when the last managing agent may still be at it, if that one was
    /// removed from Strato.
    @OptionalField(key: "managed_until")
    var managedUntil: Date?

    /// The Ceph release that the gateway says it is.
    @OptionalField(key: "release")
    var release: String?

    /// The Ceph cluster with the projects' accounts, once an agent saw it.
    @OptionalField(key: "cluster_id")
    var clusterID: String?

    /// Why the gateway couldn't be used at the last look.
    @OptionalField(key: "last_error")
    var lastError: String?

    @OptionalField(key: "observed_at")
    var observedAt: Date?

    // MARK: Managed gateways

    @Field(key: "managed")
    var managed: Bool

    /// The address that the cluster's hosts take turns to have, with the length of
    /// its network's prefix.
    @OptionalField(key: "virtual_address")
    var virtualAddress: String?

    /// The certificate and those between it and its authority, as PEM.
    @OptionalField(key: "certificate")
    var certificate: String?

    @OptionalParent(key: "certificate_key_ref")
    var certificateKey: StoredSecret?

    @OptionalField(key: "data_layout")
    var dataLayout: ObjectStorageDataLayout?

    /// When the cluster first ran it. Until then there is nothing to manage.
    @OptionalField(key: "deployed_at")
    var deployedAt: Date?

    /// Where clients found it when the cluster last ran it as it was wanted.
    @OptionalField(key: "deployed_settings")
    var deployedSettings: ObjectStorageGatewayAddress?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(siteID: UUID, secretKeyRef: UUID) {
        self.$site.id = siteID
        self.$secretKey.id = secretKeyRef
        self.generation = 0
        self.managed = false
    }

    /// The host in `endpoint`.
    var hostname: String? { URLComponents(string: endpoint)?.host }

    var port: Int { URLComponents(string: endpoint)?.port ?? 443 }

    /// Has an agent look again, after the settings changed. The caller saves it.
    func forgetObservation(on db: any Database) async throws {
        generation += 1
        observedAt = nil
        // The projects' data stays where it is, so with any the address may
        // change but not the cluster.
        if try await isUnused(on: db) { clusterID = nil }
        release = nil
        lastError = nil
    }

    /// Whether no project has space on it.
    func isUnused(on db: any Database) async throws -> Bool {
        guard let id else { return true }
        return try await ObjectStorageAccount.query(on: db).filter(\.$gateway.$id == id).count() == 0
    }

    func health(at now: Date) -> ObjectStorageGatewayHealth {
        guard let observedAt, now.timeIntervalSince(observedAt) <= Self.observationStaleAfter else { return .unknown }
        return lastError == nil ? .ok : .error
    }
}

struct ObjectStorageGatewayAddress: Codable, Equatable, Sendable {
    let endpoint: String
    let caCertificates: String?
}

enum ObjectStorageGatewayHealth: String, Codable, Sendable {
    /// Nothing looked at it yet, or not for a while.
    case unknown
    case ok
    case error
}

extension ObjectStorageGateway {
    func syncManagingAgent(_ req: Request) async {
        guard let agent = $managingAgent.id else { return }
        await req.agentService.ringDesiredStateDoorbell(agentId: agent.uuidString)
    }
}

struct UpsertObjectStorageGatewayRequest: Content, ValidatedRequestBody {
    var endpoint: String
    /// The same as `endpoint` when this is absent.
    var adminEndpoint: String?
    var caCertificates: String?
    var accessKey: String
    /// Can be left out when the gateway is registered and `accessKey` stays.
    var secretKey: String?

    mutating func validate() throws {
        endpoint = try Self.url(endpoint, "endpoint")
        adminEndpoint = try adminEndpoint.map { try Self.url($0, "adminEndpoint") }
        try Self.key(accessKey, "accessKey")
        if let secretKey { try Self.key(secretKey, "secretKey") }
        caCertificates = try Self.caCertificates(caCertificates)
    }

    private static func url(_ raw: String, _ field: String) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard text.count <= 255, let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
            scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty, parts.path.isEmpty,
            parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil,
            parts.port.map({ (1...65535).contains($0) }) ?? true
        else {
            throw Abort(
                .badRequest,
                reason: "'\(field)' must be an http or https URL with a host and optionally a port, and nothing more")
        }
        return "\(scheme)://\(host.lowercased())\(parts.port.map { ":\($0)" } ?? "")"
    }

    private static func key(_ value: String, _ field: String) throws {
        guard (1...256).contains(value.utf8.count), value.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw Abort(
                .badRequest, reason: "'\(field)' must have 1 to 256 printable characters, and no spaces")
        }
    }
}

struct ObjectStorageGatewayResponse: Content {
    let id: UUID?
    let siteId: UUID
    let endpoint: String
    let adminEndpoint: String
    let caCertificates: String?
    let accessKey: String
    let health: ObjectStorageGatewayHealth
    let release: String?
    let lastError: String?
    let observedAt: Date?
    let managingAgentId: UUID?
    /// Why changes don't get to the gateway right now.
    let managingAgentIssue: String?
    /// Only for one that Strato runs on the site's own Ceph cluster.
    let managed: ManagedObjectStorageGatewayResponse?
    let createdAt: Date?
    let updatedAt: Date?

    /// `now` must come from ``ClusterClock``.
    init(
        from gateway: ObjectStorageGateway, managed: ManagedObjectStorageGatewayResponse?, managingAgentIssue: String?,
        at now: Date
    ) {
        id = gateway.id
        siteId = gateway.$site.id
        endpoint = gateway.endpoint
        adminEndpoint = gateway.adminEndpoint
        caCertificates = gateway.caCertificates
        accessKey = gateway.accessKey
        health = gateway.health(at: now)
        release = gateway.release
        lastError = gateway.lastError
        observedAt = gateway.observedAt
        managingAgentId = gateway.$managingAgent.id
        self.managingAgentIssue = managingAgentIssue
        self.managed = managed
        createdAt = gateway.createdAt
        updatedAt = gateway.updatedAt
    }
}
