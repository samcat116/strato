import AppTestSupport
import Crypto
import Fluent
import Foundation
import NIOConcurrencyHelpers
import SPIREServerAPI
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// One database that holds at least one of everything a write endpoint can act
/// on, and the names of what is in it. Each run of a case clones it.
struct DoubleFireWorld: Sendable {
    let database: String
    /// What `{name}` stands for in the path and the body of a case.
    let values: [String: String]
    /// Every route of the control plane.
    let routes: [Route]

    /// Whether the endpoint accepts an `Idempotency-Key`.
    func takesKey(_ request: DoubleFireRequest) -> Bool {
        routes.contains { request.matches($0) && $0.isIdempotencySupported }
    }

    func fill(_ template: String) -> String {
        var text = template
        for (name, value) in values where text.contains("{\(name)}") {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    private actor Store {
        private var task: Task<DoubleFireWorld, any Error>?
        func value() async throws -> DoubleFireWorld {
            if let task { return try await task.value }
            // The task inherits the fixture scope of whichever case comes first.
            let task = Task { try await DoubleFireWorld.build() }
            self.task = task
            return try await task.value
        }
    }
    private static let store = Store()
    static func shared() async throws -> DoubleFireWorld { try await store.value() }

    private static func build() async throws -> DoubleFireWorld {
        let database = try await PostgresTestDatabases.shared.createSharedDatabase()
        let app = try await Application.makeForTesting(database: database, owningDatabase: false)
        app.acceptsOlderRules = true
        try await DoubleFireOutside().connect(app)
        let builder = DoubleFireWorldBuilder(app: app)
        do {
            try await builder.build()
        } catch {
            try? await app.asyncShutdown()
            throw TestSetupError.message("the world could not be built: \(String(reflecting: error))")
        }
        // The application forgets its routes when it stops.
        let routes = app.routes.all
        try await app.asyncShutdown()
        return DoubleFireWorld(database: database, values: builder.values, routes: routes)
    }
}

/// The services that replicas share in production. A pair of replicas gets one.
final class DoubleFireOutside: Sendable {
    private static let settings = [
        "STRATO_SECRET_ENCRYPTION_KEY": String(repeating: "07", count: 32),
        "SSF_ALLOW_UNVERIFIED_TOKENS": "true",
        "SSF_TRANSMITTER_ALLOWED_SUFFIXES": ".example.com",
        "OIDC_DISCOVERY_ALLOWED_SUFFIXES": ".example.com",
        "AGENT_TARGET_VERSION": "9.9.9",
        "AUDIT_RETENTION_DAYS": "30",
        "GUEST_IDENTITY_AUDIENCES": "strato",
        "SANDBOX_PREVIEW_ORIGIN": "https://*.previews.example.com",
    ]

    let coordination = InMemoryCoordinationStore()
    let spire = DoubleFireSPIREServer()
    let images = FileManager.default.temporaryDirectory.appendingPathComponent("double-fire-\(UUID().uuidString)")

    /// What the replicas requested from the outside world.
    let sent = NIOLockedValueBox<[String]>([])

    func connect(_ app: Application, reachingValkey: Bool = true) async throws {
        app.logger.logLevel = .error
        app.cedarPolicySet = CedarPolicySetCache(engine: DoubleFireCedarEngine.shared, logger: app.logger)
        try await configure(
            app, environmentVariables: ProcessInfo.processInfo.environment.merging(Self.settings) { $1 })
        app.guardrailAnalyzer = PermissiveGuardrailAnalyzer()
        app.coordination = CoordinationService(
            store: reachingValkey ? coordination : InMemoryCoordinationStore(), logger: app.logger)
        app.imageObjectStore = FilesystemImageObjectStore(rootPath: images.path)
        app.imageFetchService = MockImageFetchService()
        app.clients.use { [sent] in DoubleFireInternet(on: $0.eventLoopGroup.next(), sent: sent) }
        DoubleFireSPIREServer.install(spire, on: app)
        app.guestCertificateAuthority = DoubleFireCertificateAuthority()
        app.identityTokenIssuer = try IdentityTokenIssuer(
            issuer: "https://strato.example.com/api/public/identity", source: StaticJWTAuthoritySource(),
            logger: app.logger)
        app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in
            ResolvedAgentArtifact(
                url: "https://releases.example.com/agent.tar.gz", sha256: String(repeating: "a", count: 64),
                kind: .tarball, tarballMember: AgentUpdateArtifacts.defaultTarballMember)
        }
        // A third replica holds the hosts' sockets, as far as these two can tell.
        for name in reachingValkey ? ["host", "target"] : [] {
            _ = await app.coordination.recordAgentRoute(agentKey: agentKey(name), replicaId: "elsewhere")
            _ = await app.coordination.recordAgentPresence(agentKey: agentKey(name))
        }
        app.logger.logLevel = .error
    }

    deinit { try? FileManager.default.removeItem(at: images) }
}

final class DoubleFireWorldBuilder {
    let app: Application
    private(set) var values: [String: String] = [:]
    private var db: any Database { app.db }

    init(app: Application) { self.app = app }

    private static let capabilities = [
        AgentProtocolCompatibility.cephCluster, AgentProtocolCompatibility.volumeRestore,
        AgentProtocolCompatibility.volumeSnapshotExport, AgentProtocolCompatibility.sandboxStreams,
        AgentProtocolCompatibility.updatePreview,
        AgentProtocolCompatibility.sandboxFiles, AgentProtocolCompatibility.vmGuestIdentity,
        AgentProtocolCompatibility.uplinkAddresses, AgentProtocolCompatibility.uplinkSwitchMove,
        AgentProtocolCompatibility.siteUplink,
    ]
    private static func healthy(
        _ id: NodeDependencyID, _ role: NodeDependencyRole, _ capabilities: [NodeCapability]
    ) -> NodeDependencyObservation {
        NodeDependencyObservation(
            id: id, role: role, desiredState: .required, ownership: .observeOnly, supervisorState: .active,
            compatibility: .compatible, functionalState: .healthy, checkedAt: Date(), lastHealthyAt: Date(),
            affectedCapabilities: capabilities)
    }

    private func id(_ name: String) -> UUID { UUID(uuidString: values[name]!)! }

    private func set(_ name: String, _ id: UUID?) { values[name] = id!.uuidString }

    /// Calls the API as the administrator and returns the JSON object.
    @discardableResult
    private func api(
        _ method: HTTPMethod, _ path: String, _ body: String? = nil, as name: String? = nil, id key: String = "id"
    ) async throws -> [String: Any] {
        let world = DoubleFireWorld(database: "", values: values, routes: [])
        var result: [String: Any] = [:]
        try await app.test(method, world.fill(path)) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: self.values["adminToken"]!)
            if let body {
                req.headers.contentType = .json
                req.body = ByteBuffer(string: world.fill(body))
            }
        } afterResponse: { res in
            guard (200..<300).contains(res.status.code) else {
                throw TestSetupError.message("\(method) \(world.fill(path)): \(res.status.code) \(res.body.string)")
            }
            result =
                (try? JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]) ?? [:]
        }
        if let name {
            func find(_ object: [String: Any]) -> String? {
                if let id = object[key] as? String { return id }
                for value in object.values {
                    if let nested = value as? [String: Any], let id = find(nested) { return id }
                }
                return nil
            }
            guard let id = find(result) else {
                throw TestSetupError.message("\(path) returned no \(key): \(result)")
            }
            values[name] = id
        }
        return result
    }

    private func sql(_ statement: String) async throws {
        let world = DoubleFireWorld(database: "", values: values, routes: [])
        try await (db as! any SQLDatabase).raw("\(unsafeRaw: world.fill(statement))").run()
    }

    func build() async throws {
        try await buildPeople()
        try await buildSite()
        try await buildNetworks()
        try await buildWorkloads()
        try await buildIntegrations()
        try await buildAccess()
        try await buildSignIn()
        try await buildCeph()
        // Authentication must not write inside a race.
        try await sql("UPDATE api_keys SET last_used_at = now() + interval '1 hour'")
        try await sql("UPDATE cli_sessions SET last_used_at = now() + interval '1 hour'")
        try await sql("UPDATE scim_tokens SET last_used_at = now() + interval '1 hour'")
        await app.backgroundTasks.drain()
    }

    // MARK: - People and folders

    private func buildPeople() async throws {
        let builder = TestDataBuilder(db: db)
        let fixture = try await builder.createAuthenticatedProject(prefix: "world", systemAdmin: true)
        set("admin", fixture.user.id)
        set("org", fixture.organization.id)
        values["lowerOrg"] = fixture.organization.id!.uuidString.lowercased()
        set("project", fixture.project.id)
        values["adminToken"] = fixture.token
        for role in [IAMRole.viewer, .operator, .editor, .admin] { set("\(role)Role", role.seededID) }

        defer { values["lowerOutsider"] = values["outsider"]?.lowercased() }
        for name in ["member", "outsider", "grouped", "leaver", "invitee"] {
            let user = try await builder.createUser(
                username: name, email: "\(name)@example.com", displayName: name)
            set(name, user.id)
            values["\(name)Token"] = try await user.generateAPIKey(on: db)
            if name != "outsider" && name != "invitee" {
                try await builder.addUserToOrganization(
                    user: user, organization: fixture.organization, role: "member")
            }
        }
        try await api(.POST, "/api/organizations", #"{"name":"Second","description":""}"#, as: "secondOrg")
        try await api(.POST, "/api/organizations", #"{"name":"Third","description":""}"#, as: "thirdOrg")
        let folders = "/api/organizations/{org}/ous"
        try await api(.POST, folders, #"{"name":"Folder","description":""}"#, as: "folder")
        try await api(.POST, folders, #"{"name":"Empty","description":""}"#, as: "emptyFolder")
        try await api(.POST, folders, #"{"name":"Moving","description":""}"#, as: "movingFolder")
        try await api(
            .POST, "/api/organizations/{org}/projects", #"{"name":"Empty","description":""}"#, as: "emptyProject")
        try await api(
            .POST, "/api/organizations/{org}/projects", #"{"name":"Storage","description":""}"#,
            as: "storageProject")
        try await api(.POST, "/api/projects/{project}/environments", #"{"environment":"spare"}"#)
        try await api(.POST, "/api/organizations/{org}/groups", #"{"name":"Group","description":""}"#, as: "group")
        try await api(.POST, "/api/organizations/{org}/groups/{group}/members", #"{"userIds":["{grouped}"]}"#)
        try await api(
            .POST, "/api/organizations/{org}/groups", #"{"name":"Spare","description":""}"#, as: "spareGroup")
        let invitation = OrganizationInvitation(
            userID: UUID(uuidString: values["invitee"]!)!, organizationID: UUID(uuidString: values["org"]!)!,
            invitedBy: UUID(uuidString: values["admin"]!)!, roleID: IAMRole.viewer.seededID)
        try await invitation.save(on: db)
        set("invitation", invitation.id)
    }

    // MARK: - Site and hosts

    private func buildSite() async throws {
        try await api(.POST, "/api/sites", #"{"name":"site","organizationId":"{org}"}"#, as: "site")
        try await api(.POST, "/api/sites", #"{"name":"empty-site","organizationId":"{org}"}"#, as: "emptySite")
        let builder = TestDataBuilder(db: db)
        let site = UUID(uuidString: values["site"]!)!
        for name in ["host", "target"] {
            values[name] = try await builder.registerAgent(
                on: app, named: name,
                hypervisors: [
                    HypervisorSupport(
                        type: .qemu, available: true, accelerated: true, supportsSnapshots: true,
                        supportsVsock: true, supportsGuestExec: true, supportsVolumeIOLimits: true,
                        supportsLiveMigration: true, liveMigrationEndpoint: "\(name):16510"),
                    HypervisorSupport(
                        type: .firecracker, available: true, accelerated: true, supportsSnapshots: true,
                        version: "1.16.2"),
                ],
                protocolCapabilities: Self.capabilities,
                sandboxCapable: true, sandboxNetworkingCapable: true, tpmCapable: true,
                hostInfo: HostInfo(cpuModel: "EPYC 9354", cpuVendor: "AuthenticAMD"),
                resolverCapable: true, metadataServiceCapable: true,
                dependencyObservations: [
                    Self.healthy(.libvirt, .compute, [.qemuPlacement]),
                    Self.healthy(
                        .ovnOvs, .networking, [.overlayNetworking, .sandboxNetworking, .networkResolver]),
                    Self.healthy(.cephClient, .storage, [.cephVolumes]),
                ], siteID: site)
        }
        let organization = OrganizationScope.organization(UUID(uuidString: values["org"]!)!)
        for name in ["idleHost", "deadHost"] {
            let agent = try await builder.createAgent(
                named: name.lowercased(), status: name == "deadHost" ? .offline : .online,
                lastHeartbeat: name == "deadHost" ? Date().addingTimeInterval(-86_400) : Date(),
                siteID: site, organizationScope: organization)
            set(name, agent.id)
        }
        try await sql("UPDATE agents SET operating_system = 'linux', architecture = 'x86_64' WHERE id = '{idleHost}'")
        try await api(.PUT, "/api/sites/{site}", #"{"networkControllerAgentId":"{host}"}"#)
        let enrollment = try await api(
            .POST, "/api/agent-enrollments",
            #"{"agentName":"expected-host","siteId":"{site}","organizationId":"{org}"}"#, as: "enrollment")
        values["enrollmentToken"] = enrollment["bootstrapToken"] as? String
    }

    // MARK: - Networks

    private func buildNetworks() async throws {
        func network(_ name: String, _ octet: Int) async throws {
            try await api(
                .POST, "/api/networks",
                """
                {"name":"\(name.lowercased())","subnet":"10.\(octet).0.0/24","projectId":"{project}",
                 "siteId":"{site}","externalAccess":true}
                """, as: name)
        }
        try await network("network", 1)
        try await network("aclNetwork", 2)
        try await network("emptyNetwork", 3)
        try await network("zonedNetwork", 4)
        try await api(.POST, "/api/networks/{aclNetwork}/acl")
        try await api(
            .POST, "/api/networks/{aclNetwork}/acl/rules",
            """
            {"ruleNumber":100,"direction":"ingress","ethertype":"ipv4","action":"allow",
             "protocolName":"tcp","portRangeMin":22,"portRangeMax":22,"remoteCIDR":"0.0.0.0/0"}
            """, as: "aclRule")
        try await api(
            .POST, "/api/security-groups", #"{"name":"web","projectId":"{project}"}"#, as: "securityGroup")
        try await api(
            .POST, "/api/security-groups", #"{"name":"spare","projectId":"{project}"}"#, as: "spareSecurityGroup")
        try await api(
            .POST, "/api/security-groups/{securityGroup}/rules",
            #"{"direction":"ingress","ethertype":"ipv4","protocolName":"tcp","portRangeMin":80,"portRangeMax":80}"#,
            as: "securityGroupRule")
        try await api(
            .POST, "/api/dns-zones", #"{"name":"one.internal","projectId":"{project}"}"#, as: "zone")
        try await api(
            .POST, "/api/dns-zones/{zone}/records", #"{"name":"a","type":"A","value":"10.1.0.9"}"#, as: "record")
        try await api(.POST, "/api/dns-zones/{zone}/networks", #"{"networkId":"{zonedNetwork}"}"#)
        try await api(
            .POST, "/api/dns-zones", #"{"name":"spare.internal","projectId":"{project}"}"#, as: "spareZone")
        try await api(
            .POST, "/api/load-balancers",
            #"{"name":"lb","projectId":"{project}","logicalNetworkId":"{network}","protocol":"tcp"}"#,
            as: "loadBalancer")
        try await api(
            .POST, "/api/load-balancers/{loadBalancer}/listeners", #"{"port":80,"backendPort":8080}"#, as: "listener")
        try await api(
            .POST, "/api/load-balancers/{loadBalancer}/backends", #"{"ipAddress":"10.1.0.200"}"#, as: "backend")
        try await api(
            .POST, "/api/floating-ip-pools",
            #"{"name":"pool","cidr":"203.0.113.0/28","siteId":"{site}","organizationId":"{org}"}"#, as: "pool")
        try await api(
            .POST, "/api/floating-ip-pools",
            #"{"name":"spare","cidr":"198.51.100.0/28","siteId":"{site}","organizationId":"{org}"}"#, as: "sparePool")
        let address = #"{"poolId":"{pool}","projectId":"{project}"}"#
        try await api(.POST, "/api/floating-ips", address, as: "freeAddress")
        try await api(.POST, "/api/floating-ips", address, as: "usedAddress")
        try await api(
            .POST, "/api/floating-ips/{usedAddress}/attach", #"{"loadBalancerId":"{loadBalancer}"}"#)
    }

    // MARK: - VMs, volumes and sandboxes

    private func buildWorkloads() async throws {
        let builder = TestDataBuilder(db: db)
        let admin = try await User.find(id("admin"), on: db)!
        let project = try await Project.find(id("project"), on: db)!
        let image = try await builder.createImage(project: project, uploadedBy: admin)
        set("image", image.id)
        let spareImage = try await builder.createImage(name: "Spare", project: project, uploadedBy: admin)
        set("spareImage", spareImage.id)

        for (name, state) in [
            ("runningVM", "Running"), ("stoppedVM", "Shutdown"), ("pausedVM", "Paused"), ("certifiedVM", "Running"),
        ] {
            try await api(
                .POST, "/api/vms",
                """
                {"name":"\(name.lowercased())","imageId":"{image}","projectId":"{project}","cpu":1,
                 "memory":1073741824,"disk":10737418240,"networkId":"{network}","guestAgentEnabled":true}
                """, as: name)
            try await sql(
                """
                UPDATE vms SET status = '\(state)', desired_status = '\(state)', hypervisor_id = '{host}',
                  observed_generation = generation, convergence_deadline = NULL WHERE id = '{\(name)}'
                """)
            let vm = try await VM.find(id(name), on: db)!
            try await vm.$networkInterfaces.load(on: db)
            set("\(name)Interface", vm.networkInterfaces[0].id)
            // The API made a boot volume; a host holds it once the machine has run.
            let volumes = try await Volume.query(on: db).filter(\.$vm.$id == vm.requireID()).all()
            for volume in volumes { try await settle(volume, status: .attached) }
        }
        for (name, kind) in [
            ("runningSandbox", "Running"), ("stoppedSandbox", "Stopped"), ("certifiedSandbox", "Running"),
        ] {
            try await api(
                .POST, "/api/sandboxes",
                """
                {"name":"\(name.lowercased())","image":"docker.io/library/alpine:3","projectId":"{project}",
                 "cpus":1,"memory":268435456,"networkId":"{network}"}
                """, as: name)
            try await sql(
                """
                UPDATE sandboxes SET status = '\(kind)', desired_status = '\(kind)', hypervisor_id = '{host}',
                  observed_generation = generation, convergence_deadline = NULL WHERE id = '{\(name)}'
                """)
        }
        try await api(.POST, "/api/security-groups/{securityGroup}/attach", #"{"vmId":"{stoppedVM}"}"#)

        for name in ["volume", "attachedVolume"] {
            try await api(
                .POST, "/api/volumes", #"{"name":"\#(name.lowercased())","projectId":"{project}","sizeGB":1}"#,
                as: name)
            let volume = try await Volume.find(id(name), on: db)!
            if name == "attachedVolume" {
                volume.$vm.id = UUID(uuidString: values["stoppedVM"]!)!
                volume.deviceName = "disk1"
                volume.bootOrder = 1
            }
            try await settle(volume, status: name == "volume" ? .available : .attached)
        }
        let snapshot = VolumeSnapshot(
            name: "snapshot", description: "", volumeID: UUID(uuidString: values["volume"]!)!,
            projectID: project.id!, environment: "development", size: 1 << 30, agentId: values["host"],
            createdByID: admin.id!)
        snapshot.status = .available
        snapshot.observedGeneration = 1
        try await snapshot.save(on: db)
        set("volumeSnapshot", snapshot.id)

        for name in ["vmSnapshot", "spareVMSnapshot"] {
            let snapshot = VMSnapshot(
                name: name, vmID: id("runningVM"), projectID: project.id!, environment: "development",
                agentId: values["host"], createdByID: admin.id!)
            snapshot.status = .ready
            snapshot.observedGeneration = 1
            try await snapshot.save(on: db)
            set(name, snapshot.id)
        }
        let captured = SandboxSnapshot(
            name: "captured", sandboxID: id("stoppedSandbox"), projectID: project.id!, environment: "development",
            agentId: values["host"], createdByID: admin.id!)
        captured.status = .ready
        captured.observedGeneration = 1
        captured.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
        captured.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
        try await captured.save(on: db)
        set("sandboxSnapshot", captured.id)

        let session = UUID()
        try await VMExecSessionLimits.reserve(
            id: session, vmID: id("runningVM"), caller: IAMPrincipal(type: .user, id: id("admin")),
            username: admin.username, on: db)
        try await VMExecSessionLimits.attach(id: session, on: db)
        set("execSession", session)

        let device = StorageDevice(
            agentID: id("host"), identityKind: .serial, identityValue: "disk", devicePath: "/dev/sdb",
            stablePath: "/dev/disk/by-id/disk", sizeBytes: 1000, serial: "disk", rotational: false, uses: [],
            state: .available, present: true, lastSeenAt: Date())
        try await device.save(on: db)
        set("disk", device.id)

        // A machine that is still placed on the dead host, while another holds it.
        try await api(
            .POST, "/api/vms",
            """
            {"name":"stray","imageId":"{image}","projectId":"{project}","cpu":1,"memory":1073741824,
             "disk":10737418240,"networkId":"{network}"}
            """, as: "strayVM")
        try await sql("UPDATE vms SET hypervisor_id = '{deadHost}' WHERE id = '{strayVM}'")
        try await sql("UPDATE vms SET graphics_console = true WHERE id = '{runningVM}'")
        try await api(.PUT, "/api/vms/{certifiedVM}/certificate-issuance", #"{"enabled":true}"#)
        try await api(.PUT, "/api/sandboxes/{certifiedSandbox}/certificate-issuance", #"{"enabled":true}"#)
        try await sql("UPDATE vms SET graphics_console = true WHERE id = '{runningVM}'")
        values["certifiedVMPlacement"] =
            try await VM.find(id("certifiedVM"), on: db)?.placementGeneration.map(String.init)
        values["certifiedSandboxPlacement"] =
            try await Sandbox.find(id("certifiedSandbox"), on: db)?.placementGeneration.map(String.init)
        try await AgentWorkloadClaim(
            agentId: values["idleHost"]!, resourceKind: .virtualMachine, resourceID: id("strayVM"),
            disposition: .held, reason: AgentWorkloadClaim.heldOnOtherAgentReason(values["deadHost"]!),
            observedGeneration: 1, observedStatus: "Running"
        ).save(on: db)

        let response = try await api(
            .POST, "/api/vm-fleet-runs", #"{"selector":"project={project}","command":["true"]}"#, as: "fleetRun")
        let entries = response["entries"] as? [[String: Any]] ?? []
        values["fleetVMs"] = entries.compactMap { $0["vmID"] as? String }.map { "\"\($0)\"" }.joined(separator: ",")
    }

    /// Records that `host` holds the volume in the state it was asked for.
    private func settle(_ volume: Volume, status: VolumeStatus) async throws {
        volume.status = status
        volume.attachedAgentId = values["host"]
        volume.reconcilerAgentId = values["host"]
        volume.observedGeneration = volume.generation
        volume.convergenceDeadline = nil
        try await volume.save(on: db)
        try await VolumeReplica.query(on: db).filter(\.$volume.$id == volume.requireID()).delete()
        try await placeVolume(
            volume, on: values["host"], at: "/var/lib/strato/volumes/\(volume.requireID())/volume.qcow2", using: db)
    }

    // MARK: - Integrations

    private func buildIntegrations() async throws {
        let organization = "/api/organizations/{org}"
        try await api(
            .POST, "\(organization)/webhooks",
            #"{"name":"hook","url":"https://hooks.example.com/a","eventTypes":["operation.completed"]}"#,
            as: "webhook")
        let delivery = WebhookDelivery()
        delivery.$subscription.id = UUID(uuidString: values["webhook"]!)!
        delivery.eventID = UUID()
        delivery.eventType = "operation.completed"
        delivery.payload = "{}"
        delivery.status = "failed"
        delivery.attempts = 8
        delivery.nextAttemptAt = Date()
        delivery.enqueuedAt = Date()
        try await delivery.save(on: db)
        set("delivery", delivery.id)
        try await api(
            .POST, "\(organization)/oidc-providers",
            """
            {"name":"idp","clientID":"c","clientSecret":"s","authorizationEndpoint":"https://idp.example.com/a",
             "tokenEndpoint":"https://idp.example.com/t","jwksURI":"https://idp.example.com/k"}
            """, as: "oidcProvider")
        try await api(
            .POST, "/organizations/{org}/settings/scim-tokens", #"{"name":"directory"}"#, as: "scimTokenID")
    }

    // MARK: - Access

    private func buildAccess() async throws {
        let viewer = #""role":"{viewerRole}""#
        for node in ["/api/organizations/{org}/ous/{folder}", "/api/projects/{project}"] {
            try await api(.POST, "\(node)/members", #"{"userID":"{grouped}",\#(viewer)}"#)
            try await api(.POST, "\(node)/groups", #"{"groupID":"{spareGroup}",\#(viewer)}"#)
        }
        values["resourceBinding"] = UUID().uuidString
        try await sql(
            """
            INSERT INTO role_bindings (id, principal_type, principal_id, node_type, node_id, created_at, role_id)
            VALUES ('{resourceBinding}', 'user', '{member}', 'virtual_machine', '{runningVM}', now(), '{viewerRole}')
            """)
        try await api(.POST, "/api/api-keys", #"{"name":"spare"}"#, as: "apiKey")
        try await api(
            .POST, "/api/projects/{project}/service-accounts", #"{"name":"robot"}"#, as: "serviceAccount")
        // A group of its own: one with a machine can't be synced or filled by sign-in.
        try await api(
            .POST, "/api/organizations/{org}/groups", #"{"name":"Machines","description":""}"#, as: "machineGroup")
        try await api(
            .POST, "/api/organizations/{org}/groups/{machineGroup}/machines",
            #"{"machines":[{"type":"service_account","id":"{serviceAccount}"}]}"#)
        try await api(
            .POST, "/api/service-accounts/{serviceAccount}/registrations",
            #"{"spiffeId":"spiffe://strato.local/workload/robot"}"#, as: "accountRegistration")
        try await api(
            .POST, "/api/service-accounts/{serviceAccount}/oidc-trusts",
            #"{"name":"ci","issuer":"https://ci.example.com","subject":"project_path:org/ci:ref_type:branch:ref:main"}"#,
            as: "oidcTrust")
        try await api(
            .POST, "/api/workload-registrations",
            #"{"spiffeId":"spiffe://strato.local/workload/job","organizationId":"{org}"}"#, as: "registration")
        try await api(
            .PUT, "/api/projects/{project}/workload-grants/{registration}", #"{"role":"viewer"}"#)
        try await api(
            .POST, "/api/projects/{project}/registry-credentials",
            #"{"registry":"ghcr.io","username":"u","secret":"s"}"#, as: "registryCredential")
        let quota =
            #"{"name":"quota","maxVCPUs":100,"maxMemoryGB":500,"maxStorageGB":5000,"maxVMs":50}"#
        try await api(.POST, "/api/projects/{project}/quotas", quota, as: "quota")
        try await api(.POST, "/api/projects/{emptyProject}/quotas", quota, as: "emptyQuota")
        try await api(
            .POST, "/api/iam/roles",
            #"{"name":"starter","ownerType":"organization","ownerId":"{org}","actions":["vm:read","vm:start"]}"#,
            as: "role")
        try await api(
            .POST, "/api/iam/guardrails",
            """
            {"name":"no-deletes","effect":"forbid","nodeType":"organization","nodeId":"{org}",
             "actions":["vm:delete"],"principalMatch":{"kind":"group","id":"{spareGroup}"},
             "resourceMatch":{"kind":"any"}}
            """, as: "guardrail")
        try await api(
            .POST, "/api/organizations/{org}/label-locks", #"{"key":"class"}"#, as: "labelLock")
        try await api(
            .POST, "/api/iam/policies",
            """
            {"name":"starter","ownerType":"organization","ownerId":"{org}",
             "cedarText":"forbid (principal == User::\\"{lowerOutsider}\\", action == Action::\\"image:delete\\",\
             resource in Organization::\\"{lowerOrg}\\");"}
            """, as: "policy")
        try await api(
            .POST, "/api/policies",
            """
            {"name":"spare-readers","effect":"allow","permissions":["viewer"],
             "who":[{"type":"group","id":"{spareGroup}"}],"where":[{"type":"project","id":"{project}"}]}
            """, as: "accessPolicy")
        try await api(
            .POST, "/api/policies/plan", "{\(DoubleFireRequest.policyFiles)}", as: "filesPlan", id: "fingerprint")
    }

    // MARK: - Signing in

    private func approve(_ userCode: String) async throws {
        let admin = try #require(try await User.find(UUID(uuidString: values["admin"]!), on: db))
        let cookies = try await admin.browserCookies(on: app)
        try await app.test(.POST, "/api/oauth/device/\(userCode)/approve") { req in
            req.headers.cookie = cookies
        } afterResponse: { res in
            #expect(res.status == .ok, "\(res.body.string)")
        }
    }

    private func buildSignIn() async throws {
        for name in ["pending", "approved"] {
            let start = try await api(.POST, "/oauth/device_authorization", #"{"client_name":"cli"}"#)
            values["\(name)Code"] = start["user_code"] as? String
            values["\(name)DeviceCode"] = start["device_code"] as? String
        }
        try await approve(values["approvedCode"]!)
        for name in ["cli", "spareCLI"] {
            let start = try await api(.POST, "/oauth/device_authorization", #"{"client_name":"cli"}"#)
            values["code"] = start["user_code"] as? String
            values["deviceCode"] = start["device_code"] as? String
            try await approve(values["code"]!)
            let tokens = try await api(
                .POST, "/oauth/token",
                #"{"grant_type":"urn:ietf:params:oauth:grant-type:device_code","device_code":"{deviceCode}"}"#)
            values["\(name)Refresh"] = tokens["refresh_token"] as? String
            let session = try await CLISession.query(on: db).sort(\.$createdAt, .descending).first()
            set("\(name)Session", session?.id)
        }

        for name in ["passkey", "sparePasskey"] {
            let credential = UserCredential(
                userID: id("member"), credentialID: Data(name.utf8), publicKey: Data("key".utf8), name: name)
            try await credential.save(on: db)
            set(name, credential.id)
        }
        let claim = AccountClaimToken.generateToken()
        try await AccountClaimToken(
            userID: id("invitee"), tokenHash: AccountClaimToken.hashToken(claim),
            tokenPrefix: AccountClaimToken.extractPrefix(claim), expiresAt: Date().addingTimeInterval(86_400),
            createdByID: id("admin")
        ).save(on: db)
        values["claim"] = claim

        func passkey(_ name: String) -> DoubleFirePasskey {
            DoubleFirePasskey(
                credentialID: Array("credential-\(name)".utf8),
                relyingParty: app.controlPlaneConfiguration.requiredString(.webauthnRelyingPartyID),
                origin: app.controlPlaneConfiguration.requiredString(.webauthnRelyingPartyOrigin))
        }
        func challenge(_ name: String, _ operation: String, for user: String? = nil) async throws -> String {
            let text = Base64URL.encode(Array(SHA256.hash(data: Data(name.utf8))))
            values["\(name)Challenge"] = text
            let row = AuthenticationChallenge(challenge: text, userID: user.map(id), operation: operation)
            row.expiresAt = Date().addingTimeInterval(86_400)
            try await row.save(on: db)
            return text
        }
        let known = passkey("known")
        try await UserCredential(
            userID: id("member"), credentialID: Data(known.credentialID), publicKey: Data(known.publicKey),
            name: "known"
        ).save(on: db)
        values["loginResponse"] = try known.assertion(challenge: await challenge("login", "authentication"))
        for (name, user) in [("claim", "invitee"), ("registration", "member"), ("passkeyAdd", "member")] {
            values["\(name)Response"] = passkey(name).registration(
                challenge: try await challenge(
                    name, name == "passkeyAdd" ? PasskeyController.addChallengeOperation : name, for: user))
        }

        let directory = SCIMToken.generateToken()
        try await SCIMToken(
            organizationID: id("org"), name: "directory", tokenHash: SCIMToken.hashToken(directory),
            tokenPrefix: SCIMToken.extractPrefix(directory), createdByID: id("admin")
        ).save(on: db)
        values["directoryToken"] = directory
        let provisioned = User(
            username: "provisioned", email: "provisioned@example.com", displayName: "Provisioned", source: .scim,
            scimProvisioned: true, scimOrganizationID: id("org"))
        try await provisioned.save(on: db)
        set("provisioned", provisioned.id)
        try await TestDataBuilder(db: db).addUserToOrganization(
            user: provisioned, organization: Organization.find(id("org"), on: db)!, role: "member")
        try await SCIMExternalID(
            organizationID: id("org"), resourceType: "User", externalId: "ext-1", internalId: provisioned.id!
        ).save(on: db)
        try await SCIMExternalID(
            organizationID: id("org"), resourceType: "Group", externalId: "ext-group", internalId: id("group")
        ).save(on: db)

        let events = SSFStream(
            organizationID: id("org"), name: "push", transmitterURL: "https://idp.example.com",
            deliveryMethod: .push, createdByID: id("admin"))
        let pushToken = SSFStream.generatePushToken()
        events.pushTokenHash = SSFStream.hashPushToken(pushToken)
        events.pushTokenPrefix = SSFStream.extractPushTokenPrefix(pushToken)
        events.remoteStreamID = "remote"
        try await events.save(on: db)
        set("pushStream", events.id)
        values["pushToken"] = pushToken
        let polled = SSFStream(
            organizationID: id("org"), name: "poll", transmitterURL: "https://idp.example.com",
            authToken: try app.secretsEncryption.encrypt("management"), deliveryMethod: .poll,
            createdByID: id("admin"))
        try await polled.save(on: db)
        set("newStream", polled.id)
        let registered = SSFStream(
            organizationID: id("org"), name: "registered", transmitterURL: "https://idp.example.com",
            authToken: try app.secretsEncryption.encrypt("management"), deliveryMethod: .poll,
            createdByID: id("admin"))
        registered.remoteStreamID = "remote-2"
        registered.pollEndpoint = "https://idp.example.com/events"
        try await registered.save(on: db)
        set("pollStream", registered.id)
        values["securityEvent"] = Self.securityEvent(about: "provisioned@example.com")
    }

    /// An unsigned token, which the control plane takes in tests only.
    static func securityEvent(about email: String) -> String {
        func part(_ json: String) -> String {
            Data(json.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let event = "https://schemas.openid.net/secevent/risc/event-type/account-disabled"
        let payload = """
            {"iss":"https://idp.example.com","jti":"event-1","iat":\(Int(Date().timeIntervalSince1970)),
             "events":{"\(event)":{}},"sub_id":{"format":"email","email":"\(email)"}}
            """
        return [part(#"{"alg":"none","typ":"secevent+jwt"}"#), part(payload), part("sig")].joined(separator: ".")
    }

    // MARK: - Ceph

    private func buildCeph() async throws {
        let builder = TestDataBuilder(db: db)
        let external = """
            {"fsid":"11111111-2222-3333-4444-555555555555","monEndpoints":["v2:10.0.0.1:3300"],
             "clientName":"client.strato","keyring":"[client.strato]\\nkey = AQBSdFhcAAAAABAAzO1T3NFuXzPwNQIlnKAuzw==\\n"}
            """
        values["externalSite"] = values["site"]
        try await api(.POST, "/api/sites/{externalSite}/ceph-cluster", external)
        try await api(
            .PUT, "/api/sites/{externalSite}/ceph-cluster/projects/{project}",
            """
            {"clientName":"client.p","keyring":"[client.p]\\nkey = AQBSdFhcAAAAABAAzO1T3NFuXzPwNQIlnKAuzw==\\n\
             caps mon = \\"profile rbd\\"\\ncaps mgr = \\"profile rbd pool=rbd namespace=p\\"\\n\
             caps osd = \\"profile rbd pool=rbd namespace=p\\"\\n",
             "storagePoolName":"external","cephPoolName":"rbd","namespace":"p"}
            """)
        try await api(
            .PUT, "/api/sites/{externalSite}/object-storage",
            #"{"endpoint":"http://10.0.0.1:7480","accessKey":"admin","secretKey":"secret"}"#)
        try await api(
            .PUT, "/api/projects/{project}/object-storage/{externalSite}", #"{"reservedGB":5}"#)
        try await api(
            .POST, "/api/buckets", #"{"name":"assets","projectId":"{project}","siteId":"{externalSite}"}"#,
            as: "bucket")
        try await api(
            .POST, "/api/projects/{project}/object-storage/{externalSite}/keys",
            #"{"name":"backup","access":"read","bucketIds":["{bucket}"]}"#, as: "storageKey")
        try await api(.PUT, "/api/vms/{stoppedVM}/buckets/{bucket}", #"{"access":"read"}"#)
        for name in ["movableVM", "movingVM"] { try await buildMovable(name) }
        try await api(
            .POST, "/api/vms/{movingVM}/migrate", #"{"targetAgentId":"{target}"}"#, as: "migration")

        try await api(.POST, "/api/sites", #"{"name":"bare","organizationId":"{org}"}"#, as: "bareSite")
        let bare = ManagedCephFixture(
            app: app, builder: builder, site: try await Site.find(id("bareSite"), on: db)!,
            project: try await Project.find(id("project"), on: db)!, token: values["adminToken"]!, memberToken: "")
        set("bareHost", try await bare.addAgent("storage-9"))

        try await api(.POST, "/api/sites", #"{"name":"managed-ceph","organizationId":"{org}"}"#, as: "cephSite")
        let ceph = ManagedCephFixture(
            app: app, builder: builder, site: try await Site.find(id("cephSite"), on: db)!,
            project: try await Project.find(id("project"), on: db)!, token: values["adminToken"]!, memberToken: "")
        var agents: [String: UUID] = [:]
        for number in 1...4 {
            agents["storage-\(number)"] = try await ceph.addAgent(
                "storage-\(number)",
                capabilities: [AgentProtocolCompatibility.cephCluster, AgentProtocolCompatibility.cephObjectGateway])
        }
        let controller = try await ceph.createWithMembers(agents)
        var osds: [ObservedCephOsd] = []
        for (name, agent) in agents.sorted(by: { $0.key < $1.key }) {
            try await ceph.addDisk("disk-\(name)", to: agent)
            osds.append(
                ObservedCephOsd(
                    id: Int64(osds.count), hostname: name, devicePath: "/dev/sdb", deviceId: "QEMU_disk-\(name)",
                    isUp: true, isIn: true, capacityBytes: 1000, usedBytes: 10))
        }
        try await ceph.reportController(controller, name: "storage-1", osds: osds)
        set("cephHost", agents["storage-4"])
        set("cephMonitorHost", agents["storage-2"])
        // As it stands in a JSON string.
        let certificate = try TestCertificate(for: ["s3.example.com"])
        values["gatewayCertificate"] = certificate.chain.replacing("\n", with: #"\n"#)
        values["gatewayCertificateKey"] = certificate.privateKey.replacing("\n", with: #"\n"#)
        try await api(
            .PUT, "/api/sites/{cephSite}/ceph-cluster/projects/{storageProject}/managed", #"{"storagePoolName":"m"}"#)
    }

    /// A running machine whose only disk is in Ceph, so that another host can take it.
    private func buildMovable(_ name: String) async throws {
        let builder = TestDataBuilder(db: db)
        let project = try await Project.find(id("project"), on: db)!
        let pool = try await StoragePool.query(on: db).filter(\.$name == "external").first()!
        let vm = try await builder.createVM(name: name, project: project)
        vm.hypervisorId = values["host"]
        vm.setStatus(.running)
        vm.desiredStatus = .running
        vm.generation = 1
        vm.observedGeneration = 1
        try await vm.save(on: db)
        set(name, vm.id)
        let volume = try await builder.createVolume(
            name: "root-\(name)", project: project, format: .raw, volumeType: .boot, status: .attached,
            generation: 1, observedGeneration: 1, poolID: pool.id, vmID: vm.id, deviceName: "disk0", bootOrder: 0,
            attachedAgentID: values["host"], createdBy: User.find(id("admin"), on: db)!)
        volume.reconcilerAgentId = values["host"]
        let access = try await CephProjectAccess.find(pool.$cephProjectAccess.id, on: db)!
        let cluster = access.$cluster.id
        let credential = access.$keyringSecret.id
        volume.diskAttachment = .rbd(
            pool: "rbd", image: CephVolumeStorage.imageName(volumeId: volume.id!), namespace: "p", user: "p",
            monEndpoints: ["v2:10.0.0.1:3300"], clusterId: cluster, credentialId: credential,
            configPath: CephVolumeStorage.configPath(clusterId: cluster, credentialId: credential))
        try await volume.save(on: db)
    }
}
