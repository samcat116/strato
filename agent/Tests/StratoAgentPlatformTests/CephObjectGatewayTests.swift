import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("The S3 gateway of a managed Ceph cluster")
struct CephObjectGatewayTests {
    private let host = FakeCephHost()
    private let clock = ManualClock()
    private let clusterID = UUID()
    private let fsid = UUID()
    private var ceph: FakeCeph { host.ceph }

    private var reconciler: CephClusterReconciler {
        host.clusters = [fsid.uuidString.lowercased()]
        return CephClusterReconciler(host: host, now: { [clock] in clock.now }, logger: Logger(label: "test"))
    }

    private static func gateway(
        hostname: String = "s3.example.com", certificate: String = "PEM", code: DesiredCephErasureCode? = nil
    ) -> DesiredCephObjectGateway {
        DesiredCephObjectGateway(
            revision: "7", hostname: hostname, port: 443, virtualAddress: "10.0.0.50/24",
            certificateAndKey: certificate,
            accessKey: "ACCESS", secretKey: "SECRET", erasureCode: code)
    }

    /// Hosts 1 to 3 run the monitors.
    private func apply(
        _ gateway: DesiredCephObjectGateway?, hosts: Int = 3, monitors: ClosedRange<Int> = 1...3, copies: Int64 = 3,
        departing: Int? = nil, passes: Int = 2, to reconciler: CephClusterReconciler
    ) async throws -> ObservedCephCluster {
        // Every change is a new generation, as from the control plane.
        clock.advance(by: .seconds(1000))
        let nodes = (1...hosts).filter { $0 != departing }.map {
            DesiredCephHost(
                hostname: "node-\($0)", address: "10.0.0.\($0)", network: "10.0.0.0/24",
                runsMonitor: monitors.contains($0), devicePaths: ["/dev/disk/by-id/wwn-\($0)"])
        }
        let desired = DesiredCephCluster(
            clusterId: clusterID, fsid: fsid, generation: 1, orchestratorKey: FakeCeph.key,
            controller: DesiredCephController(
                containerImage: "ceph:v20", needsBootstrap: false, hosts: nodes,
                pool: DesiredCephPool(name: "strato", replicaCount: copies),
                departures: departing.map { [DesiredCephDeparture(hostname: "node-\($0)", isLost: false)] } ?? [],
                objectGateway: gateway))
        for _ in 0..<passes {
            await reconciler.apply(desired)
            await reconciler.settle()
        }
        return try #require(await reconciler.observed)
    }

    @Test("The hosts with monitors run the gateway behind one address")
    func setUp() async throws {
        let reconciler = reconciler
        _ = try await apply(nil, hosts: 4, to: reconciler)
        ceph.changes = []
        let first = try await apply(Self.gateway(), hosts: 4, passes: 1, to: reconciler)
        #expect(first.phase == "starting the S3 gateway")
        #expect(first.controller.objectGateway == ObservedCephObjectGateway(revision: "7", isRunning: false))
        let nodes = "node-1,node-2,node-3"
        #expect(
            ceph.changes.dropLast() == [
                "osd pool create default.rgw.buckets.data --bulk --size 3",
                "osd pool application enable default.rgw.buckets.data rgw", "config assimilate-conf",
                "radosgw-admin user", "rgw.strato on \(nodes)", "ingress.strato on \(nodes)",
            ])
        #expect(ceph.changes.last?.hasPrefix("config-key set strato/object-gateway ") == true)
        // Neither is an argument, which every process on the host could read.
        #expect(!ceph.changes.joined().contains("SECRET") && !ceph.changes.joined().contains("PEM"))
        #expect(ceph.inputs["administrator"] == "--access-key ACCESS --secret SECRET\n")

        let settings = try #require(ceph.inputs["configuration"])
        #expect(settings.hasPrefix("[client.rgw.strato]\nrgw_dns_name = s3.example.com\n"))
        #expect(settings.contains("rgw_enable_apis = s3, iam, sts, admin\n"))
        #expect(settings.contains(/rgw_sts_key = [A-Za-z0-9_-]{16}\n/))
        let ingress = try #require(ceph.gatewaySettings["ingress.strato"])
        #expect(ingress["virtual_ip"] as? String == "10.0.0.50/24")
        #expect(ingress["backend_service"] as? String == "rgw.strato")
        #expect(ingress["frontend_port"] as? Int == 443)
        #expect(ceph.gatewaySettings["rgw.strato"]?["ssl"] as? Bool == true)

        ceph.changes = []
        let running = try await apply(Self.gateway(), hosts: 4, to: reconciler)
        #expect(ceph.changes.isEmpty)
        #expect(running.optionalPhase == nil && running.optionalLastError == nil)
        #expect(
            running.controller.objectGateway
                == ObservedCephObjectGateway(revision: "7", isRunning: true, hostnames: ["node-1", "node-2", "node-3"]))
    }

    @Test("It isn't done before the gateway runs, and stays up while a host is away")
    func availability() async throws {
        ceph.gatewayStartsLater = true
        let reconciler = reconciler
        let starting = try await apply(Self.gateway(), to: reconciler)
        #expect(starting.phase == "starting the S3 gateway" && starting.observedGeneration == 0)
        #expect(!starting.controller.objectGateway.isRunning)

        ceph.gatewayStartsLater = false
        #expect(try await apply(Self.gateway(), to: reconciler).controller.objectGateway.isRunning)
        ceph.offline = ["node-1"]
        let without = try await apply(Self.gateway(), to: reconciler).controller.objectGateway
        #expect(without == ObservedCephObjectGateway(revision: "7", isRunning: true, hostnames: ["node-2", "node-3"]))
    }

    @Test("Daemons that still use the earlier settings don't count as running with the new ones")
    func earlierSettings() async throws {
        let reconciler = reconciler
        #expect(try await apply(Self.gateway(), passes: 3, to: reconciler).controller.objectGateway.isRunning)
        host.gatewayProblem = "it has another certificate"
        let changing = try await apply(Self.gateway(certificate: "NEW"), to: reconciler)
        #expect(changing.phase == "waiting for the S3 gateway to use its settings: it has another certificate")
        #expect(!changing.controller.objectGateway.isRunning && changing.observedGeneration == 0)
        host.gatewayProblem = nil
        let done = try await apply(Self.gateway(certificate: "NEW"), to: reconciler)
        #expect(done.controller.objectGateway.isRunning && done.optionalPhase == nil)
    }

    @Test("Only another host name makes the gateways start again")
    func changes() async throws {
        let reconciler = reconciler
        _ = try await apply(Self.gateway(), to: reconciler)
        ceph.changes = []
        _ = try await apply(Self.gateway(certificate: "NEW"), to: reconciler)
        #expect(ceph.gatewaySettings["ingress.strato"]?["ssl_cert"] as? String == "NEW")
        #expect(!ceph.changes.contains { $0.hasPrefix("config assimilate") || $0.hasPrefix("orch restart") })

        ceph.changes = []
        _ = try await apply(Self.gateway(hostname: "objects.example.com", certificate: "NEW"), to: reconciler)
        #expect(ceph.changes.contains("orch restart rgw.strato"))
        #expect(ceph.gatewayOptions["rgw_dns_name"] == "objects.example.com" && ceph.gatewayOptions.count == 5)

        // Somebody moved or removed it by hand.
        ceph.changes = []
        ceph.gatewayServices["rgw.strato"] = ["node-1"]
        ceph.gatewayServices["ingress.strato"] = nil
        _ = try await apply(Self.gateway(hostname: "objects.example.com", certificate: "NEW"), to: reconciler)
        #expect(ceph.gatewayServices.values.allSatisfy { $0.count == 3 } && ceph.gatewayServices.count == 2)
        #expect(!ceph.changes.contains("radosgw-admin user"))
    }

    @Test("Objects are split over hosts once there are enough, and stay that way")
    func erasureCode() async throws {
        let reconciler = reconciler
        let split = Self.gateway(code: DesiredCephErasureCode(dataParts: 2, codingParts: 2))
        let waiting = try await apply(split, to: reconciler)
        #expect(waiting.phase == "waiting for disks on 4 hosts for the S3 gateway")
        #expect(ceph.gatewayServices.isEmpty)

        // First the host with its disk, then the gateway, and then it is seen running.
        #expect(try await apply(split, hosts: 4, passes: 3, to: reconciler).controller.objectGateway.isRunning)
        #expect(
            ceph.changes.contains("osd erasure-code-profile set strato-2-2 k=2 m=2 crush-failure-domain=host"))
        #expect(ceph.changes.contains("osd pool create default.rgw.buckets.data erasure strato-2-2 --bulk"))

        ceph.changes = []
        let refused = try await apply(Self.gateway(), hosts: 4, to: reconciler)
        #expect(refused.lastError.hasPrefix("The S3 gateway: The cluster already has a pool for objects"))
        #expect(refused.controller.objectGateway.lastError.hasPrefix("The cluster already"))
        #expect(ceph.changes.isEmpty)
    }

    @Test("Ceph makes more copies of objects along with those of volumes")
    func moreCopies() async throws {
        let reconciler = reconciler
        _ = try await apply(Self.gateway(), copies: 1, to: reconciler)
        // The gateway made this one when it started.
        ceph.pools["default.rgw.meta"] = false
        ceph.applications["default.rgw.meta"] = ["rgw"]
        ceph.sizes["default.rgw.meta"] = 1
        #expect(ceph.sizes["default.rgw.buckets.data"] == 1)
        _ = try await apply(Self.gateway(), copies: 3, passes: 5, to: reconciler)
        #expect(ceph.sizes["default.rgw.buckets.data"] == 3 && ceph.sizes["default.rgw.meta"] == 3)
    }

    @Test("It leaves a host that leaves, and ends without taking the objects along")
    func ends() async throws {
        let reconciler = reconciler
        _ = try await apply(Self.gateway(), hosts: 4, to: reconciler)
        _ = try await apply(Self.gateway(), hosts: 4, monitors: 2...4, departing: 1, to: reconciler)
        #expect(ceph.gatewayServices["ingress.strato"] == ["node-2", "node-3", "node-4"])

        ceph.changes = []
        let after = try await apply(nil, hosts: 4, monitors: 2...4, departing: 1, to: reconciler)
        #expect(!after.controller.hasObjectGateway)
        #expect(
            ceph.changes.filter { !$0.contains("osd") } == [
                "orch rm ingress.strato", "orch rm rgw.strato", "config-key rm strato/object-gateway",
            ])
        #expect(ceph.pools["default.rgw.buckets.data"] != nil)
    }
}
