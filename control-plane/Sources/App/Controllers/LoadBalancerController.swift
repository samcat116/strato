import Fluent
import SQLKit
import Vapor

/// Project-scoped native OVN L4 load balancers (STR-28). The resource and its
/// membership are synchronous database mutations; the level-triggered fleet
/// sync is the retryable delivery mechanism, so no ResourceOperation is needed.
struct LoadBalancerController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let loadBalancers = routes.grouped("api", "load-balancers")
        loadBalancers.get(use: list)
        loadBalancers.post(use: create)
        loadBalancers.get(":loadBalancerId", use: get)
        loadBalancers.put(":loadBalancerId", use: update)
        loadBalancers.delete(":loadBalancerId", use: delete)

        loadBalancers.get(":loadBalancerId", "listeners", use: listListeners)
        loadBalancers.post(":loadBalancerId", "listeners", use: createListener)
        loadBalancers.put(":loadBalancerId", "listeners", ":listenerId", use: updateListener)
        loadBalancers.delete(":loadBalancerId", "listeners", ":listenerId", use: deleteListener)

        loadBalancers.get(":loadBalancerId", "backends", use: listBackends)
        loadBalancers.post(":loadBalancerId", "backends", use: createBackend)
        loadBalancers.delete(":loadBalancerId", "backends", ":backendId", use: deleteBackend)
        loadBalancers.post(":loadBalancerId", "backends", ":backendId", "retire", use: retireBackend)
    }

    // MARK: - CRUD

    @Sendable
    func list(req: Request) async throws -> PagedResponse<LoadBalancerResponse> {
        let paging = try ListPaging.decode(from: req)
        let requestedProjectId = try req.uuidQuery("project_id")

        var query = try LoadBalancer.query(on: req.db)
            .filter(req.metadataFilters())
            .with(\.$logicalNetwork)
            .sort(\.$name)
            .sort(\.$id)
        var visibility: ProjectVisibility?
        if let requestedProjectId {
            try await req.authorize(
                "project:read", on: IAMNode(type: .project, id: requestedProjectId),
                "You don't have access to this project")
            query = query.filter(\.$project.$id == requestedProjectId)
        } else {
            let resolved = try await ProjectVisibility.resolve(on: req)
            guard try await !resolved.listsNoRows(on: req) else { return paging.page([]) }
            if let candidates = resolved.candidateProjectIDs {
                query = query.filter(\.$project.$id ~~ candidates)
            }
            visibility = resolved
        }

        var rows = try await query.all()
        if let visibility {
            rows = try await visibility.readableRows(rows, projectID: { $0.$project.id }, on: req)
        }
        var responses: [LoadBalancerResponse] = []
        for row in rows {
            responses.append(try await response(for: row, on: req.db))
        }
        return paging.page(responses)
    }

    @Sendable
    func create(req: Request) async throws -> LoadBalancerResponse {
        let request = try req.content.decodeValidated(CreateLoadBalancerRequest.self)
        let name = request.name
        let healthCheck = request.healthCheck ?? .disabled
        try healthCheck.validate()

        let project = try await req.authorizedProjectForCreate(
            requested: request.projectId,
            action: "loadbalancer:create",
            resourceKind: "load balancers")
        let projectID = try project.requireID()
        let network = try await LogicalNetworkService.resolveForWorkloadCreate(
            requestedID: request.logicalNetworkId,
            requestedName: nil,
            projectID: projectID,
            on: req.db)

        let labels = try await req.authorizedInitialLabels(
            request.labels, in: IAMNode(type: .project, id: projectID), creatingWith: "loadbalancer:create")
        let networkID = try network.requireID()
        let creatorID = req.actingUserID
        let loadBalancer: LoadBalancer
        do {
            loadBalancer = try await DatabaseTransactionRetry.run(on: req.db) { db in
                try await QuotaEnforcementService.reserveLoadBalancer(for: project, on: db)
                // Admission holds the project lock shared with network
                // deletion. The request's pre-lock network may be gone.
                guard let currentNetwork = try await LogicalNetwork.find(networkID, on: db) else {
                    throw Abort(.notFound, reason: "Network no longer exists")
                }
                guard let allocation = try await IPAMService.allocateIP(for: currentNetwork, on: db) else {
                    throw Abort(
                        .conflict,
                        reason: "Load balancers need IPv4, which network '\(currentNetwork.name)' does not have. "
                            + "Add an IPv4 subnet to it first")
                }
                let row = LoadBalancer(
                    name: name,
                    projectID: projectID,
                    logicalNetworkID: networkID,
                    vip: allocation.ipAddress,
                    protocolName: request.protocol,
                    healthCheck: healthCheck,
                    createdByID: creatorID)
                row.annotations = request.annotations ?? [:]
                try await row.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
                return row
            }
        } catch let error as IPAMService.IPAMError {
            throw Abort(.conflict, reason: error.localizedDescription)
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "A load balancer named '\(name)' already exists in this project")
        }

        await req.application.agentService.syncDesiredState(of: .networkControllers(ofNetworks: [networkID]))
        return try await response(for: loadBalancer, on: req.db)
    }

    @Sendable
    func get(req: Request) async throws -> LoadBalancerResponse {
        let loadBalancer = try await find(req, action: "loadbalancer:read")
        return try await response(for: loadBalancer, on: req.db)
    }

    @Sendable
    func update(req: Request) async throws -> LoadBalancerResponse {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let request = try req.content.decodeValidated(UpdateLoadBalancerRequest.self)
        let id = try loadBalancer.requireID()

        let labels = try await req.authorizedLabelChange(
            request.labels, of: loadBalancer, at: IAMNode(type: .loadBalancer, id: id))
        // Agents realize neither labels nor annotations, so changing only those
        // must not make them do anything.
        let realizedChange = request.name != nil || request.protocol != nil || request.healthCheck != nil
        if !realizedChange, labels == nil, request.annotations == nil {
            return try await response(for: loadBalancer, on: req.db)
        }
        let name = request.name
        try request.healthCheck?.validate()

        do {
            try await DatabaseTransactionRetry.run(on: req.db) { db in
                let current = try await Self.locked(id, on: db)
                if let name { current.name = name }
                if let protocolName = request.protocol { current.protocolName = protocolName }
                if let healthCheck = request.healthCheck { current.healthCheck = healthCheck }
                if let annotations = request.annotations { current.annotations = annotations }
                if realizedChange {
                    current.observedState = .pending
                    current.lastError = nil
                }
                try await current.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
                if realizedChange { try await Self.bumpGeneration(of: id, on: db) }
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(
                .conflict, reason: "A load balancer named '\(name ?? loadBalancer.name)' already exists in this project"
            )
        }
        if realizedChange {
            await req.application.agentService.syncDesiredState(
                of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        }
        guard let refreshed = try await LoadBalancer.find(id, on: req.db) else { throw Abort(.notFound) }
        return try await response(for: refreshed, on: req.db)
    }

    @Sendable
    func delete(req: Request) async throws -> HTTPStatus {
        let loadBalancer = try await find(req, action: "loadbalancer:delete")
        let id = try loadBalancer.requireID()
        let networkID = loadBalancer.$logicalNetwork.id
        let projectID = loadBalancer.$project.id
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            // Network updates take project admission before the network row.
            // Deletion must join that order before its row/cascade locks and
            // generation write, rather than first acquiring admission at release.
            try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: db)
            let current = try await Self.locked(id, on: db)
            // FloatingIP.load_balancer_id is SET NULL: deleting the load
            // balancer withdraws external exposure without releasing the
            // project's reserved floating address.
            try await current.delete(on: db)
            // The LB and its cascading floating-IP detach both disappear from
            // this network's authoritative desired state. Advance the network
            // ordering key in the same transaction so an older payload cannot
            // recreate either OVN row after this deletion commits.
            try await DesiredStateGenerationWriter.advanceOrThrow(
                schema: LogicalNetwork.schema, id: networkID, resource: "Network", on: db)
            try await RoleBindingService.revokeAll(nodeType: .loadBalancer, nodeID: id, on: db)
            try await QuotaEnforcementService.release(for: current, on: db)
        }
        await req.application.agentService.syncDesiredState(of: .networkControllers(ofNetworks: [networkID]))
        return .noContent
    }

    // MARK: - Listeners

    @Sendable
    func listListeners(req: Request) async throws -> [LoadBalancerListenerResponse] {
        let loadBalancer = try await find(req, action: "loadbalancer:read")
        return try await LoadBalancerListener.query(on: req.db)
            .filter(\.$loadBalancer.$id == loadBalancer.requireID())
            .sort(\.$port)
            .all()
            .map(LoadBalancerListenerResponse.init(from:))
    }

    @Sendable
    func createListener(req: Request) async throws -> LoadBalancerListenerResponse {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let request = try req.content.decode(CreateLoadBalancerListenerRequest.self)
        try Self.validatePort(request.port, name: "Listener")
        try Self.validatePort(request.backendPort, name: "Backend")
        let loadBalancerID = try loadBalancer.requireID()
        let listener = LoadBalancerListener(
            loadBalancerID: loadBalancerID, port: request.port, backendPort: request.backendPort)
        do {
            try await DatabaseTransactionRetry.run(on: req.db) { db in
                try await Self.markPendingAndBump(loadBalancerID, on: db)
                DatabaseTransactionRetry.resetNewModel(listener)
                try await listener.save(on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "Listener port \(request.port) already exists on this load balancer")
        }
        await req.application.agentService.syncDesiredState(
            of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        return try LoadBalancerListenerResponse(from: listener)
    }

    @Sendable
    func updateListener(req: Request) async throws -> LoadBalancerListenerResponse {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let request = try req.content.decode(UpdateLoadBalancerListenerRequest.self)
        try Self.validatePort(request.port, name: "Listener")
        try Self.validatePort(request.backendPort, name: "Backend")
        let loadBalancerID = try loadBalancer.requireID()
        let listener = try await findListener(req, loadBalancerID: loadBalancerID)
        do {
            try await DatabaseTransactionRetry.run(on: req.db) { db in
                try await Self.markPendingAndBump(loadBalancerID, on: db)
                listener.port = request.port
                listener.backendPort = request.backendPort
                try await listener.save(on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "Listener port \(request.port) already exists on this load balancer")
        }
        await req.application.agentService.syncDesiredState(
            of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        return try LoadBalancerListenerResponse(from: listener)
    }

    @Sendable
    func deleteListener(req: Request) async throws -> HTTPStatus {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let loadBalancerID = try loadBalancer.requireID()
        let listener = try await findListener(req, loadBalancerID: loadBalancerID)
        let listenerID = try listener.requireID()
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            _ = try await Self.locked(loadBalancerID, on: db)
            guard try await LoadBalancerListener.lockRow(listenerID, on: db) else {
                throw Abort(.notFound, reason: "Listener not found on this load balancer")
            }
            try await Self.markPendingAndBump(loadBalancerID, on: db)
            try await LoadBalancerListener.query(on: db).filter(\.$id == listenerID).delete()
        }
        await req.application.agentService.syncDesiredState(
            of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        return .noContent
    }

    // MARK: - Backends

    @Sendable
    func listBackends(req: Request) async throws -> [LoadBalancerBackendResponse] {
        let loadBalancer = try await find(req, action: "loadbalancer:read")
        let current = loadBalancer.observedGeneration == loadBalancer.generation
        return try await loadedBackends(loadBalancerID: loadBalancer.requireID(), on: req.db).map {
            try LoadBalancerBackendResponse(from: $0.0, interface: $0.1, currentGeneration: current)
        }
    }

    @Sendable
    func createBackend(req: Request) async throws -> LoadBalancerBackendResponse {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let request = try req.content.decode(CreateLoadBalancerBackendRequest.self)
        let loadBalancerID = try loadBalancer.requireID()
        let target = try await resolveBackend(request, for: loadBalancer, on: req)
        let backend = LoadBalancerBackend(
            loadBalancerID: loadBalancerID,
            interfaceID: target.interface?.id,
            address: target.address)
        do {
            try await DatabaseTransactionRetry.run(on: req.db) { db in
                try await Self.markPendingAndBump(loadBalancerID, on: db)
                DatabaseTransactionRetry.resetNewModel(backend)
                try await backend.save(on: db)
            }
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "This backend is already attached to the load balancer")
        }
        await req.application.agentService.syncDesiredState(
            of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        return try LoadBalancerBackendResponse(from: backend, interface: target.interface, currentGeneration: false)
    }

    @Sendable
    func deleteBackend(req: Request) async throws -> HTTPStatus {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let loadBalancerID = try loadBalancer.requireID()
        let backendID = try req.requireUUIDParameter("backendId", reason: "Invalid backend ID")
        guard
            let _ = try await LoadBalancerBackend.query(on: req.db)
                .filter(\.$id == backendID)
                .filter(\.$loadBalancer.$id == loadBalancerID)
                .first()
        else { throw Abort(.notFound, reason: "Backend not found on this load balancer") }
        try await DatabaseTransactionRetry.run(on: req.db) { db in
            _ = try await Self.locked(loadBalancerID, on: db)
            guard try await LoadBalancerBackend.lockRow(backendID, on: db) else {
                throw Abort(.notFound, reason: "Backend not found on this load balancer")
            }
            try await Self.markPendingAndBump(loadBalancerID, on: db)
            try await LoadBalancerBackend.query(on: db).filter(\.$id == backendID).delete()
        }
        await req.application.agentService.syncDesiredState(
            of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        return .noContent
    }

    /// The application stops accepting TCP first. Leave its endpoint in OVN
    /// while offline so reverse NAT still knows about established connections.
    /// Each attempt is independent. A waiting response schedules no deletion.
    @Sendable
    func retireBackend(req: Request) async throws -> HTTPStatus {
        let loadBalancer = try await find(req, action: "loadbalancer:update")
        let id = try loadBalancer.requireID()
        let backendID = try req.requireUUIDParameter("backendId", reason: "Invalid backend ID")
        guard let generation = req.query[Int64.self, at: "generation"], generation > 0,
            let grace = req.query[Int.self, at: "graceSeconds"], (1...3600).contains(grace)
        else { throw Abort(.badRequest, reason: "Supply a positive generation and graceSeconds from 1 to 3600") }

        let removed = try await DatabaseTransactionRetry.run(on: req.db) { db in
            let current = try await Self.locked(id, on: db)
            guard current.generation == generation else {
                throw Abort(.conflict, reason: "Load balancer changed during retirement")
            }
            let listeners = try await LoadBalancerListener.query(on: db).filter(\.$loadBalancer.$id == id).all()
            // A single offline monitor can mark a multi-port backend offline.
            guard current.protocolName == .tcp, current.healthCheckEnabled,
                Set(listeners.map(\.backendPort)).count == 1
            else {
                throw Abort(.conflict, reason: "Retirement requires checked TCP listeners sharing one backend port")
            }
            let backends = try await LoadBalancerBackend.query(on: db).filter(\.$loadBalancer.$id == id).all()
            guard let target = backends.first(where: { $0.id == backendID }),
                try await LoadBalancerBackend.lockRow(backendID, on: db)
            else {
                throw Abort(.notFound, reason: "Backend not found on this load balancer")
            }
            guard target.$interface.id != nil, backends.contains(where: {
                $0.id != backendID && $0.$interface.id != nil
            }) else {
                throw Abort(.conflict, reason: "Retirement requires a VM backend and another checked VM backend")
            }
            guard current.observedGeneration == generation, current.observedState == .active,
                current.lastError == nil, target.offlineGeneration == generation,
                let epoch = target.offlineControllerEpoch,
                let start = target.offlineSince, let end = target.lastHealthCheckAt, target.offlineThrough == end,
                end <= Date(), end.timeIntervalSince(start) >= Double(grace),
                try LoadBalancerBackendResponse(from: target, currentGeneration: true).healthStatus == .offline,
                let peer = try backends.first(where: { peer in
                    guard peer.id != backendID, peer.$interface.id != nil, let checked = peer.lastHealthCheckAt,
                        checked >= end
                    else { return false }
                    return try LoadBalancerBackendResponse(from: peer, currentGeneration: true).healthStatus == .online
                }),
                try await LoadBalancerBackend.keepRow(peer.requireID(), on: db)
            else { return false }

            // A controller handoff invalidates evidence even before the
            // successor delivers its first report. Hold the designation through commit.
            let sql = try db.requireSQL()
            guard try await sql.raw(
                """
                SELECT s.id FROM sites s JOIN logical_networks n ON n.site_id = s.id
                WHERE n.id = \(bind: current.$logicalNetwork.id) AND s.network_controller_epoch = \(bind: epoch)
                  AND s.network_controller_agent_id IS NOT NULL
                FOR SHARE OF s
                """
            ).first() != nil else { return false }

            try await Self.markPendingAndBump(id, on: db)
            try await target.delete(on: db)
            return true
        }
        guard removed else { return .accepted }
        await req.application.agentService.syncDesiredState(
            of: .networkControllers(ofNetworks: [loadBalancer.$logicalNetwork.id]))
        return .noContent
    }

    // MARK: - Helpers

    private func find(_ req: Request, action: String) async throws -> LoadBalancer {
        let id = try req.requireUUIDParameter("loadBalancerId", reason: "Invalid load balancer ID")
        return try await req.authorizedLoadBalancer(id, action: action)
    }

    private func findListener(_ req: Request, loadBalancerID: UUID) async throws -> LoadBalancerListener {
        let listenerID = try req.requireUUIDParameter("listenerId", reason: "Invalid listener ID")
        guard
            let listener = try await LoadBalancerListener.query(on: req.db)
                .filter(\.$id == listenerID)
                .filter(\.$loadBalancer.$id == loadBalancerID)
                .first()
        else { throw Abort(.notFound, reason: "Listener not found on this load balancer") }
        return listener
    }

    private struct ResolvedBackend {
        let interface: VMNetworkInterface?
        let address: String?
    }

    private func resolveBackend(
        _ request: CreateLoadBalancerBackendRequest,
        for loadBalancer: LoadBalancer,
        on req: Request
    ) async throws -> ResolvedBackend {
        let namesVM = request.vmId != nil || request.nicIndex != nil
        if namesVM == (request.ipAddress != nil) {
            throw Abort(.badRequest, reason: "Specify either vmId with nicIndex, or ipAddress")
        }
        if let address = request.ipAddress {
            guard let parsed = IPAMService.parseIPv4(address) else {
                throw Abort(.badRequest, reason: "Backend IP address is not valid IPv4")
            }
            return ResolvedBackend(interface: nil, address: IPAMService.formatIPv4(parsed))
        }
        guard let vmID = request.vmId, let nicIndex = request.nicIndex, nicIndex >= 0 else {
            throw Abort(.badRequest, reason: "vmId and a non-negative nicIndex are required together")
        }
        let vm = try await req.reachableVM(vmID, action: "vm:update")
        try ProjectContainment.require(
            "VM", in: vm.$project.id,
            sameProjectAs: "the load balancer", in: loadBalancer.$project.id)
        guard
            let interface = try await VMNetworkInterface.query(on: req.db)
                .filter(\.$vm.$id == vmID)
                .filter(\.$orderIndex == nicIndex)
                .with(\.$addresses)
                .first()
        else { throw Abort(.notFound, reason: "VM interface at nicIndex \(nicIndex) not found") }
        guard interface.ipv4Address != nil else {
            throw Abort(.conflict, reason: "Backend interface has no IPv4 address")
        }
        guard
            let loadBalancerNetwork = try await LogicalNetwork.find(
                loadBalancer.$logicalNetwork.id, on: req.db),
            let backendNetwork = try await LogicalNetwork.find(
                interface.$logicalNetwork.id, on: req.db)
        else {
            throw Abort(.conflict, reason: "Load balancer or backend network no longer exists")
        }
        guard loadBalancerNetwork.$site.id == backendNetwork.$site.id else {
            throw Abort(
                .conflict,
                reason:
                    "Backend interface network '\(backendNetwork.name)' is pinned to a different site than load balancer network '\(loadBalancerNetwork.name)'"
            )
        }
        return ResolvedBackend(interface: interface, address: nil)
    }

    private func response(for loadBalancer: LoadBalancer, on db: Database) async throws -> LoadBalancerResponse {
        if loadBalancer.$logicalNetwork.value == nil {
            try await loadBalancer.$logicalNetwork.load(on: db)
        }
        let listeners = try await LoadBalancerListener.query(on: db)
            .filter(\.$loadBalancer.$id == loadBalancer.requireID())
            .sort(\.$port)
            .all()
        let backends = try await loadedBackends(loadBalancerID: loadBalancer.requireID(), on: db)
        return try LoadBalancerResponse(from: loadBalancer, listeners: listeners, backends: backends)
    }

    private func loadedBackends(loadBalancerID: UUID, on db: Database) async throws
        -> [(LoadBalancerBackend, VMNetworkInterface?)]
    {
        let backends = try await LoadBalancerBackend.query(on: db)
            .filter(\.$loadBalancer.$id == loadBalancerID)
            .sort(\.$createdAt)
            .sort(\.$id)
            .all()
        var result: [(LoadBalancerBackend, VMNetworkInterface?)] = []
        for backend in backends {
            let interface: VMNetworkInterface?
            if let interfaceID = backend.$interface.id {
                interface = try await VMNetworkInterface.query(on: db)
                    .filter(\.$id == interfaceID)
                    .with(\.$addresses)
                    .first()
            } else {
                interface = nil
            }
            result.append((backend, interface))
        }
        return result
    }

    private static func validatePort(_ port: Int, name: String) throws {
        guard (1...65_535).contains(port) else {
            throw Abort(.badRequest, reason: "\(name) port must be 1-65535")
        }
    }

    private static func locked(_ id: UUID, on db: Database) async throws -> LoadBalancer {
        guard let row = try await LoadBalancer.lockAndFetch(id, on: db) else {
            throw Abort(.notFound, reason: "Load balancer no longer exists")
        }
        return row
    }

    // Take the parent lock before touching listeners/backends. Observations
    // use the same parent-then-backend order, avoiding delete/report deadlocks.
    private static func markPendingAndBump(_ id: UUID, on db: Database) async throws {
        let row = try await locked(id, on: db)
        row.observedState = .pending
        row.lastError = nil
        try await row.save(on: db)
        try await bumpGeneration(of: id, on: db)
    }

    private static func bumpGeneration(of id: UUID, on db: Database) async throws {
        try await DesiredStateGenerationWriter.advanceOrThrow(
            schema: LoadBalancer.schema, id: id, resource: "Load balancer", on: db)
    }
}
