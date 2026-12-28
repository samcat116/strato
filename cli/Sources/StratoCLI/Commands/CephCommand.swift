import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct CephCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ceph", abstract: "Manage site Ceph storage and project access.",
        subcommands: [
            Get.self, Create.self, Update.self, Delete.self, CreateManaged.self, Controller.self, HostRemove.self,
            HostKeep.self, DiskRemove.self, DiskKeep.self, Replicas.self, Upgrade.self, StopUpgrade.self,
            ProjectGrant.self, ProjectGet.self, ProjectSet.self, ProjectDelete.self,
        ])

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSiteCephCluster(path: .init(siteId: site)).ok.body.json
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Register an external Ceph cluster for a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(
            name: .long,
            help:
                "CreateExternalCephClusterRequest JSON file. Required fields include fsid, monEndpoints, clientName, keyring."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createSiteCephCluster(path: .init(siteId: site), body: .json(requestDocument(file)))
                .created.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "update", abstract: "Update a site's external Ceph client configuration.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(
            name: .long,
            help:
                "UpdateExternalCephClusterRequest JSON file. Required fields include monEndpoints, clientName. Optional fields include keyring."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateSiteCephCluster(path: .init(siteId: site), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "delete", abstract: "Remove a site's Ceph cluster from Strato.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Flag(name: .long, inversion: .prefixedNo, help: "Leave the managed Ceph cluster running.") var leaveRunning:
            Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteSiteCephCluster(
                path: .init(siteId: site), query: .init(leaveRunning: leaveRunning)
            ).noContent
            return ["status": "completed", "siteId": site]
        }
    }

    struct CreateManaged: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "create-managed", abstract: "Create a Ceph cluster on a site's hosts.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(
            name: .long,
            help:
                "CreateManagedCephClusterRequest JSON file. Optional fields include storageControllerAgentId, clusterNetwork, containerImage, replicaCount."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createSiteManagedCephCluster(path: .init(siteId: site), body: .json(requestDocument(file)))
                .accepted.body.json
        }
    }

    struct Controller: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "controller", abstract: "Choose the storage controller of a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(
            name: .long,
            help: "UpdateStorageControllerRequest JSON file. Required fields include storageControllerAgentId.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateSiteStorageController(path: .init(siteId: site), body: .json(requestDocument(file)))
                .ok.body.json
        }
    }

    struct HostRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "host-remove", abstract: "Take a host out of a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Agent id.") var agent: String
        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Declare the host permanently lost. Use only after it has been fenced.") var lost: Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.removeSiteCephClusterHost(
                path: .init(siteId: site, agentId: agent), query: .init(lost: lost)
            ).accepted.body.json
        }
    }

    struct HostKeep: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "host-keep", abstract: "Keep a host in a site's Ceph cluster, or let it in again.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.keepSiteCephClusterHost(path: .init(siteId: site, agentId: agent)).accepted.body.json
        }
    }

    struct DiskRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "disk-remove", abstract: "Take a disk out of a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Osd id.") var osd: Int
        @Flag(name: .long, inversion: .prefixedNo, help: "Mark the disk for replacement.") var replace: Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.removeSiteCephClusterDisk(
                path: .init(siteId: site, osdId: osd), query: .init(replace: replace)
            ).accepted.body.json
        }
    }

    struct DiskKeep: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "disk-keep", abstract: "Keep a disk in a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Osd id.") var osd: Int
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.keepSiteCephClusterDisk(path: .init(siteId: site, osdId: osd)).accepted.body.json
        }
    }

    struct Replicas: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "replicas", abstract: "Have a site's Ceph cluster keep more copies.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(name: .long, help: "UpdateCephReplicaCountRequest JSON file. Required fields include replicaCount.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateSiteCephReplicaCount(path: .init(siteId: site), body: .json(requestDocument(file)))
                .accepted.body.json
        }
    }

    struct Upgrade: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "upgrade", abstract: "Upgrade a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(name: .long, help: "UpgradeCephClusterRequest JSON file. Required fields include containerImage.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.upgradeSiteCephCluster(path: .init(siteId: site), body: .json(requestDocument(file)))
                .accepted.body.json
        }
    }

    struct StopUpgrade: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "stop-upgrade", abstract: "Stop the upgrade of a site's Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.stopSiteCephClusterUpgrade(path: .init(siteId: site)).accepted.body.json
        }
    }

    struct ProjectGrant: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-grant", abstract: "Give a project access to a managed Ceph cluster.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Project id.") var project: String
        @Option(name: .long, help: "GrantManagedCephAccessRequest JSON file. Optional fields include storagePoolName.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.grantManagedCephProjectAccess(
                path: .init(siteId: site, projectID: project), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct ProjectGet: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-get", abstract: "Get a project's scoped Ceph access for a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Project id.") var project: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSiteCephProjectAccess(path: .init(siteId: site, projectID: project)).ok.body.json
        }
    }

    struct ProjectSet: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-set", abstract: "Configure a project's scoped Ceph access for a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Project id.") var project: String
        @Option(
            name: .long,
            help:
                "UpsertCephProjectAccessRequest JSON file. Required fields include clientName, storagePoolName, cephPoolName, namespace. Optional fields include keyring, cephxRevoked."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.upsertSiteCephProjectAccess(
                path: .init(siteId: site, projectID: project), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct ProjectDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-delete", abstract: "Remove a project's scoped Ceph access for a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Project id.") var project: String
        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Confirm that the external CephX access has already been revoked.") var cephxRevoked: Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteSiteCephProjectAccess(
                path: .init(siteId: site, projectID: project), query: .init(cephxRevoked: cephxRevoked)
            ).noContent
            return ["status": "completed", "siteId": site, "projectID": project]
        }
    }
}
