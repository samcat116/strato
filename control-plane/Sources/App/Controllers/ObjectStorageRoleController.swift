import Fluent
import Foundation
import StratoShared
import Vapor

/// The buckets that a VM can use without an access key (#1682).
struct ObjectStorageRoleController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let buckets = routes.grouped("api", "vms", ":vmID", "buckets")
        buckets.get(use: get)
        buckets.put(":bucketId", use: grant)
        buckets.delete(":bucketId", use: revoke)
    }

    func get(req: Request) async throws -> VMBucketAccessResponse {
        try await response(for: try await vm(req, action: "vm:read"), req)
    }

    func grant(req: Request) async throws -> VMBucketAccessResponse {
        let vm = try await vm(req, action: "vm:update")
        let bucketID = try req.requireUUIDParameter("bucketId", reason: "Invalid bucket ID")
        let access = try req.content.decode(SetVMBucketAccessRequest.self).access
        // Whoever can enter the VM can use the bucket, so it takes the same rights
        // as an access key.
        try await ObjectStorageKeyController.requireAccess(access, to: [bucketID], req)
        guard vm.hypervisorType == .qemu else {
            throw Abort(
                .conflict,
                reason: "Only QEMU VMs can use buckets without an access key. Create an access key instead")
        }
        guard req.application.identityTokenIssuer != nil else {
            throw Abort(
                .conflict,
                reason: "This installation doesn't publish the keys of its identity tokens, so the gateway can't "
                    + "check them. An operator has to set SPIFFE_JWT_ISSUER first")
        }
        let isNews = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageRoles.grant(access, to: bucketID, for: vm, in: db)
        }
        if isNews { try await tell(.objectStorageVMAccessGranted, bucketID, access, vm, req) }
        return try await response(for: vm, req)
    }

    func revoke(req: Request) async throws -> VMBucketAccessResponse {
        let vm = try await vm(req, action: "vm:update")
        let (vmID, bucketID) = (
            try vm.requireID(), try req.requireUUIDParameter("bucketId", reason: "Invalid bucket ID")
        )
        let isNews = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageRoles.revoke(bucketID, from: vmID, in: db)
        }
        if isNews { try await tell(.objectStorageVMAccessRevoked, bucketID, nil, vm, req) }
        return try await response(for: vm, req)
    }

    private func vm(_ req: Request, action: String) async throws -> VM {
        try await req.authorizedVM(req.requireUUIDParameter("vmID", reason: "Invalid VM ID"), action: action)
    }

    private func role(of vm: VM, _ req: Request) async throws -> ObjectStorageRole? {
        try await ObjectStorageRole.query(on: req.db).filter(\.$vm.$id == vm.requireID())
            .with(\.$grants, { $0.with(\.$bucket) }).with(\.$account, { $0.with(\.$gateway) }).first()
    }

    private func response(for vm: VM, _ req: Request) async throws -> VMBucketAccessResponse {
        let role = try await role(of: vm, req)
        var buckets: [VMBucketAccessResponse.Bucket] = []
        for grant in (role?.grants ?? []).sorted(by: { $0.bucket.name < $1.bucket.name }) {
            let id = grant.$bucket.id
            let isVisible = try await req.can("bucket:read", on: IAMNode(type: .bucket, id: id))
            buckets.append(.init(id: id, name: isVisible ? grant.bucket.name : nil, access: grant.access))
        }
        return VMBucketAccessResponse(
            vmId: try vm.requireID(), buckets: buckets, status: role?.status, lastError: role?.lastError,
            issue: buckets.isEmpty ? nil : try await issue(with: vm, role, req), siteId: role?.account.gateway.$site.id,
            endpoint: role?.account.gateway.endpoint, roleArn: try role.map { try $0.arn(in: $0.account) })
    }

    /// Why the VM can't get credentials from its metadata service.
    private func issue(with vm: VM, _ role: ObjectStorageRole?, _ req: Request) async throws -> String? {
        let vmID = try vm.requireID()
        if req.application.identityTokenIssuer == nil {
            return "This installation doesn't publish the keys of its identity tokens. An operator has to set "
                + "SPIFFE_JWT_ISSUER"
        }
        if try await GuestIdentity.spiffeID(forVM: vmID, on: req.db) == nil {
            return "The VM's identity was revoked"
        }
        if !vm.effectiveMetadataEnabled { return "The VM's instance metadata is off" }
        let networkIDs = try await VMNetworkInterface.query(on: req.db).filter(\.$vm.$id == vmID).all()
            .map(\.logicalNetworkID)
        guard
            try await LogicalNetwork.query(on: req.db).filter(\.$id ~~ networkIDs).filter(\.$metadataEnabled == true)
                .count() > 0
        else { return "None of the VM's networks has instance metadata" }
        if let host = vm.hypervisorId.flatMap(UUID.init(uuidString:)),
            let agent = try await Agent.find(host, on: req.db),
            try await !StorageControllerAuthority.agents(
                siteID: agent.$site.id, supporting: AgentProtocolCompatibility.objectStorage, on: req.db
            ).contains(host)
        {
            return "Agent '\(agent.name)' on the VM's host is too old. Update it"
        }
        return role?.credentialsProblem.map { "The VM's host can't get credentials: \($0)" }
    }

    /// The gateway's agent changes the role, and the VM's host hands out credentials
    /// for it.
    private func tell(
        _ event: AuditEventType, _ bucketID: UUID, _ access: ObjectStorageKeyAccess?, _ vm: VM, _ req: Request
    ) async throws {
        var metadata = ["bucketId": bucketID.uuidString, "projectId": vm.$project.id.uuidString]
        metadata["bucket"] = try await ObjectStorageBucket.find(bucketID, on: req.db)?.name
        metadata["access"] = access?.rawValue
        await req.audit.record(
            AuditRecord(
                eventType: event.rawValue,
                userID: req.actingUserID,
                username: req.auditUsername,
                apiKeyID: req.apiKey?.id,
                organizationID: try? await CrossOrgBindingGate.rootOrganizationID(
                    of: IAMNode(type: .project, id: vm.$project.id), on: req.db),
                method: req.method.rawValue,
                path: req.url.path,
                resourceType: "virtual_machine",
                resourceID: vm.id?.uuidString,
                sourceIP: req.auditClientIP,
                metadata: metadata.merging(await req.auditActorMetadata()) { $1 }))
        let manager = try await role(of: vm, req)?.account.gateway.$managingAgent.id?.uuidString
        for agent in Set([manager, vm.hypervisorId].compactMap { $0 }) {
            await req.agentService.ringDesiredStateDoorbell(agentId: agent)
        }
    }
}
