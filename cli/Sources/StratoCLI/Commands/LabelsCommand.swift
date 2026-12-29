import ArgumentParser
import StratoAPIClient
import StratoCLICore

struct VMMetadataTarget: MetadataTarget {
    static let description = "a VM"
    @Argument(help: "VM id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getVM(path: .init(vmID: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateVM(
            path: .init(vmID: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct SandboxMetadataTarget: MetadataTarget {
    static let description = "a sandbox"
    @Argument(help: "Sandbox id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getSandbox(path: .init(sandboxID: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateSandbox(
            path: .init(sandboxID: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct VolumeMetadataTarget: MetadataTarget {
    static let description = "a volume"
    @Argument(help: "Volume id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getVolume(path: .init(volumeId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateVolume(
            path: .init(volumeId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct NetworkMetadataTarget: MetadataTarget {
    static let description = "a network"
    @Argument(help: "Network id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getNetwork(path: .init(networkId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateNetwork(
            path: .init(networkId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct LoadBalancerMetadataTarget: MetadataTarget {
    static let description = "a load balancer"
    @Argument(help: "Load balancer id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getLoadBalancer(path: .init(loadBalancerId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateLoadBalancer(
            path: .init(loadBalancerId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct FloatingIPMetadataTarget: MetadataTarget {
    static let description = "a floating IP"
    @Argument(help: "Floating IP id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getFloatingIP(path: .init(floatingIpId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateFloatingIP(
            path: .init(floatingIpId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct BucketMetadataTarget: MetadataTarget {
    static let description = "a bucket"
    @Argument(help: "Bucket id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getBucket(path: .init(bucketId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateBucket(
            path: .init(bucketId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct SecurityGroupMetadataTarget: MetadataTarget {
    static let description = "a security group"
    @Argument(help: "Security group id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getSecurityGroup(path: .init(securityGroupId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateSecurityGroup(
            path: .init(securityGroupId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

/// Everyone and everything in a group carries its labels.
struct GroupMetadataTarget: MetadataTarget {
    static let description = "a group"
    @Argument(help: "Org id.") var org: String
    @Argument(help: "Group id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getGroup(path: .init(organizationID: org, groupID: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateGroup(
            path: .init(organizationID: org, groupID: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct DNSZoneMetadataTarget: MetadataTarget {
    static let description = "a DNS zone"
    @Argument(help: "Zone id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getDNSZone(path: .init(zoneId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateDNSZone(
            path: .init(zoneId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct DNSRecordMetadataTarget: MetadataTarget {
    static let description = "a DNS record"
    @Argument(help: "Zone id.") var zone: String
    @Argument(help: "Record id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getDNSRecord(path: .init(zoneId: zone, recordId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateDNSRecord(
            path: .init(zoneId: zone, recordId: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct OrganizationMetadataTarget: MetadataTarget {
    static let description = "an organization"
    @Argument(help: "Organization id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getOrganization(path: .init(organizationID: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateOrganization(
            path: .init(organizationID: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct FolderMetadataTarget: MetadataTarget {
    static let description = "a folder"
    @Argument(help: "Org id.") var org: String
    @Argument(help: "Folder id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getFolder(path: .init(organizationID: org, ouID: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateFolder(
            path: .init(organizationID: org, ouID: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct ProjectMetadataTarget: MetadataTarget {
    static let description = "a project"
    @Argument(help: "Project id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getProject(path: .init(projectID: id)).ok.body.json.value1
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateProject(
            path: .init(projectID: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct ServiceAccountMetadataTarget: MetadataTarget {
    static let description = "a service account"
    @Argument(help: "Service account id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getServiceAccount(path: .init(serviceAccountID: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateServiceAccount(
            path: .init(serviceAccountID: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct AgentMetadataTarget: MetadataTarget {
    static let description = "an agent"
    @Argument(help: "Agent id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let resource = try await client.getAgent(path: .init(agentId: id)).ok.body.json
        return ResourceMetadata(resource.labels, resource.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateAgentProperties(
            path: .init(agentId: id), body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct ImageMetadataTarget: MetadataTarget {
    static let description = "an image"
    @Argument(help: "Image id.") var id: String
    @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let image = try await client.getImage(
            path: .init(projectID: resolveProject(project, environment: environment), imageID: id)
        ).ok.body.json
        return ResourceMetadata(image.labels, image.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateImage(
            path: .init(projectID: resolveProject(project, environment: environment), imageID: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct SiteMetadataTarget: MetadataTarget {
    static let description = "a site"
    @Argument(help: "Site id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        let site = try await client.getSite(path: .init(siteId: id)).ok.body.json
        // Sites had labels before they had annotations, and those meant something else.
        guard site.annotations != nil else { return nil }
        return ResourceMetadata(site.labels, site.annotations)
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        // An update of a site clears the settings it leaves out.
        let site = try await client.getSite(path: .init(siteId: id)).ok.body.json
        _ = try await client.updateSite(
            path: .init(siteId: id),
            body: .json(
                .init(
                    description: site.description, networkControllerAgentId: site.networkControllerAgentId,
                    latitude: site.latitude, longitude: site.longitude, locationLabel: site.locationLabel,
                    regionCode: site.regionCode, labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

/// Snapshots can only be listed, so their labels are read from the list.
private func snapshotMetadata<Snapshot>(
    _ id: String, idOf: @escaping (Snapshot) -> String?, metadata: (Snapshot) -> ResourceMetadata?,
    fetch: (_ limit: Int, _ offset: Int) async throws -> ([Snapshot], Int?, Int?)
) async throws -> ResourceMetadata? {
    let snapshots = try await collectListItems(id: idOf, fetch: fetch)
    guard let snapshot = snapshots.first(where: { idOf($0)?.lowercased() == id.lowercased() }) else {
        throw CLIError.config("There is no snapshot \(id) here.")
    }
    return metadata(snapshot)
}

struct VMSnapshotMetadataTarget: MetadataTarget {
    static let description = "a VM checkpoint"
    @Argument(help: "VM id.") var vm: String
    @Argument(help: "Snapshot id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        try await snapshotMetadata(id, idOf: { $0.id }, metadata: { ResourceMetadata($0.labels, $0.annotations) }) {
            limit, offset in
            let page = try await client.listVMSnapshots(
                path: .init(vmID: vm), query: .init(limit: limit, offset: offset)
            ).ok.body.json
            return (page.items, page.total, page.offset)
        }
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateVMSnapshot(
            path: .init(vmID: vm, snapshotID: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct SandboxSnapshotMetadataTarget: MetadataTarget {
    static let description = "a sandbox snapshot"
    @Argument(help: "Sandbox id.") var sandbox: String
    @Argument(help: "Snapshot id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        try await snapshotMetadata(id, idOf: { $0.id }, metadata: { ResourceMetadata($0.labels, $0.annotations) }) {
            limit, offset in
            let page = try await client.listSandboxSnapshots(
                path: .init(sandboxID: sandbox), query: .init(limit: limit, offset: offset)
            ).ok.body.json
            return (page.items, page.total, page.offset)
        }
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateSandboxSnapshot(
            path: .init(sandboxID: sandbox, snapshotID: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}

struct VolumeSnapshotMetadataTarget: MetadataTarget {
    static let description = "a volume snapshot"
    @Argument(help: "Volume id.") var volume: String
    @Argument(help: "Snapshot id.") var id: String

    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata? {
        try await snapshotMetadata(id, idOf: { $0.id }, metadata: { ResourceMetadata($0.labels, $0.annotations) }) {
            limit, offset in
            let page = try await client.listVolumeSnapshots(
                path: .init(volumeId: volume), query: .init(limit: limit, offset: offset)
            ).ok.body.json
            return (page.items, page.total, page.offset)
        }
    }

    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws {
        _ = try await client.updateVolumeSnapshot(
            path: .init(volumeId: volume, snapshotId: id),
            body: .json(.init(labels: update.labels, annotations: update.annotations))
        ).ok
    }
}
