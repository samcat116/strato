import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("The S3 gateway on a site's own Ceph cluster", .serialized, .postgresFixture)
struct ManagedObjectStorageGatewayTests {
    private struct ErrorBody: Content { let reason: String }
    private typealias Request = UpsertManagedObjectStorageGatewayRequest
    private typealias Response = ObjectStorageGatewayResponse

    private static let capabilities = [
        AgentProtocolCompatibility.cephCluster, AgentProtocolCompatibility.cephObjectGateway,
        AgentProtocolCompatibility.objectStorage,
    ]

    private struct Cluster {
        let fixture: ManagedCephFixture
        let hosts: [String: UUID]
        /// Host "a".
        let controller: UUID

        var path: String { get throws { "/api/sites/\(try fixture.site.requireID())/object-storage" } }

        func put(_ request: Request, token: String? = nil) async throws -> TestingHTTPResponse {
            try await fixture.send(.PUT, path + "/managed", body: request, token: token)
        }

        func current() async throws -> Response {
            try await fixture.send(.GET, path).content.decode(Response.self)
        }

        func managed() async throws -> ManagedObjectStorageGatewayResponse {
            try #require(try await current().managed)
        }

        /// What the storage controller is to run.
        func wanted() async throws -> DesiredCephObjectGateway? {
            try #require(try await fixture.desired(controller)).controller.optionalObjectGateway
        }

        func generation() async throws -> Int64 { try #require(try await fixture.desired(controller)).generation }

        /// Has the storage controller tell about the gateway that it is to run, or one
        /// with other settings.
        func report(
            isRunning: Bool, hostnames: [String] = [], lastError: String? = nil, revision: String? = nil
        ) async throws {
            var known = revision
            if known == nil { known = try await wanted()?.revision }
            let gateway = ObservedCephObjectGateway(
                revision: try #require(known), isRunning: isRunning, hostnames: hostnames, lastError: lastError)
            try await fixture.reportController(controller, name: "a", osds: osds) {
                $0.controller.optionalObjectGateway = gateway
            }
        }

        func reportWithoutGateway() async throws {
            try await fixture.reportController(controller, name: "a", osds: osds)
        }

        var osds: [ObservedCephOsd] {
            hosts.keys.sorted().enumerated().map { (index: Int, name: String) in
                ObservedCephOsd(
                    id: Int64(index), hostname: name, devicePath: "/dev/sdb", deviceId: "QEMU_disk-\(name)",
                    isUp: true, isIn: true, capacityBytes: 1000, usedBytes: 100)
            }
        }

        /// The agents that are told to manage the projects' space on the gateway.
        func managers() async throws -> [DesiredObjectStorage] {
            var result: [DesiredObjectStorage] = []
            for agent in hosts.values {
                let desired = try await DesiredStateAssembler(app: fixture.app).assemble(agentId: agent.uuidString)
                if let storage = desired.optionalObjectStorage { result.append(storage) }
            }
            return result
        }
    }

    private func withCluster(
        _ names: [String] = ["a", "b", "c"], capabilities: [String] = Self.capabilities, copies: Int? = nil,
        hasDisks: Bool = true, tooOld: Set<String> = [], _ test: (Cluster) async throws -> Void
    ) async throws {
        try await withManagedCephFixture { fixture in
            var hosts: [String: UUID] = [:]
            for name in names {
                hosts[name] = try await fixture.addAgent(
                    name, capabilities: tooOld.contains(name) ? [AgentProtocolCompatibility.cephCluster] : capabilities)
            }
            let controller = try await fixture.createWithMembers(hosts, copies: copies)
            let cluster = Cluster(fixture: fixture, hosts: hosts, controller: controller)
            if hasDisks {
                for (name, agent) in hosts { try await fixture.addDisk("disk-\(name)", to: agent) }
                try await cluster.reportWithoutGateway()
            }
            try await test(cluster)
        }
    }

    private func request(
        _ certificate: TestCertificate?, hostname: String = "s3.example.com", port: Int? = nil,
        address: String = "10.0.0.50", layout: ObjectStorageDataLayout? = nil
    ) -> Request {
        Request(
            hostname: hostname, port: port, virtualAddress: address, certificate: certificate?.chain,
            privateKey: certificate?.privateKey, caCertificates: certificate?.authority, dataLayout: layout)
    }

    private func reason(_ response: TestingHTTPResponse, _ status: HTTPStatus = .conflict) throws -> String {
        #expect(response.status == status)
        return try response.content.decode(ErrorBody.self).reason
    }

    @Test("The storage controller runs the gateway, and only then an agent manages it with a key nobody saw")
    func setUp() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withCluster { cluster in
            #expect(try await cluster.wanted() == nil)
            let before = try await cluster.generation()
            let response = try await cluster.put(request(certificate, hostname: "S3.example.com"))
            #expect(response.status == .accepted)
            #expect(!response.body.string.contains("PRIVATE KEY"))
            let gateway = try response.content.decode(Response.self)
            #expect((gateway.endpoint, gateway.adminEndpoint) == ("https://s3.example.com", "https://s3.example.com"))
            let managed = try #require(gateway.managed)
            #expect((managed.hostname, managed.port, managed.virtualAddress) == ("s3.example.com", 443, "10.0.0.50"))
            #expect((managed.dataLayout, managed.isRunning, managed.deployedAt) == (.replicated, false, nil))
            #expect(try #require(managed.certificateExpiresAt) > Date())
            #expect(managed.issue == nil)

            #expect(try await cluster.generation() == before + 1)
            let wanted = try #require(try await cluster.wanted())
            #expect((wanted.hostname, wanted.port) == ("s3.example.com", 443))
            #expect(wanted.virtualAddress == "10.0.0.50/24")
            #expect(!wanted.hasErasureCode)
            #expect(wanted.accessKey == gateway.accessKey)
            #expect(wanted.secretKey.count == 40)
            #expect(!response.body.string.contains(wanted.secretKey))
            #expect(wanted.certificateAndKey.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
            #expect(wanted.certificateAndKey.contains("-----END CERTIFICATE-----\n-----BEGIN PRIVATE KEY-----\n"))
            // Everybody else in the cluster only lets the orchestrator in.
            let other = try #require(try await cluster.fixture.desired(cluster.hosts["b"]!))
            #expect(!other.hasController)
            for secret in try await StoredSecret.query(on: cluster.fixture.app.db).all() {
                #expect(!secret.encryptedValue.contains("PRIVATE") && secret.encryptedValue != wanted.secretKey)
            }

            #expect(try await cluster.managers().isEmpty)
            try await cluster.report(isRunning: false)
            #expect(try await cluster.managers().isEmpty)
            try await cluster.report(isRunning: true, hostnames: ["a", "b"])
            let managers = try await cluster.managers()
            #expect(managers.count == 1)
            #expect(managers.first?.secretKey == wanted.secretKey)
            #expect(managers.first?.caCertificates == gateway.caCertificates)
            let now = try await cluster.managed()
            #expect((now.isRunning, now.hostnames) == (true, ["a", "b"]))
            #expect(now.deployedAt != nil)
            // Nothing is new, so the cluster has nothing to do.
            #expect(try await cluster.generation() == before + 1)

            // One that stops for a while is still managed, and still is where it was.
            try await cluster.report(isRunning: false, lastError: "No image")
            #expect(try await cluster.managed().issue == "No image")
            #expect(try await cluster.managers().count == 1)
        }
    }

    @Test("New settings get to the cluster, and what is left out stays")
    func changes() async throws {
        let first = try TestCertificate(for: ["s3.example.com"])
        try await withCluster { cluster in
            _ = try await cluster.put(request(first))
            try await cluster.report(isRunning: true, hostnames: ["a"])
            let before = try #require(try await cluster.wanted())
            let generation = try await cluster.generation()

            let response = try await cluster.put(request(nil, port: 8443, address: "10.0.0.51"))
            #expect(response.status == .accepted)
            var gateway = try response.content.decode(Response.self)
            #expect(gateway.endpoint == "https://s3.example.com:8443")
            // The cluster hasn't said anything about these.
            #expect(gateway.managed?.isRunning == false)
            #expect(gateway.managed?.deployedAt != nil)
            var wanted = try #require(try await cluster.wanted())
            #expect((wanted.port, wanted.virtualAddress) == (8443, "10.0.0.51/24"))
            #expect(wanted.certificateAndKey == before.certificateAndKey)
            #expect((wanted.accessKey, wanted.secretKey) == (before.accessKey, before.secretKey))
            #expect(try await cluster.generation() == generation + 1)

            let second = try TestCertificate(for: ["*.example.org"])
            #expect(
                try reason(try await cluster.put(request(nil, hostname: "s3.example.org")), .badRequest).contains(
                    "It is for s3.example.com"))
            // A key without its certificate is no use.
            var half = request(nil)
            half.privateKey = second.privateKey
            #expect(try reason(try await cluster.put(half), .badRequest).contains("doesn't belong"))
            gateway = try await cluster.put(request(second, hostname: "s3.example.org")).content.decode(Response.self)
            #expect(gateway.managed?.hostname == "s3.example.org")
            wanted = try #require(try await cluster.wanted())
            #expect(wanted.certificateAndKey != before.certificateAndKey)
            // One for the gateway's administrator and one for the certificate.
            #expect(try await StoredSecret.query(on: cluster.fixture.app.db).count() == 2)
        }
    }

    @Test("A gateway that is removed stops, and its site can have another one")
    func removal() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withCluster { cluster in
            _ = try await cluster.put(request(certificate))
            try await cluster.report(isRunning: true, hostnames: ["a"])
            let external = UpsertObjectStorageGatewayRequest(
                endpoint: "https://other.example.com", accessKey: "admin", secretKey: "secret")
            #expect(
                try reason(try await cluster.fixture.send(.PUT, cluster.path, body: external)).contains("Remove it"))
            #expect(
                try await cluster.fixture.send(.DELETE, cluster.path + "?abandonAccounts=true").status == .conflict)

            let generation = try await cluster.generation()
            #expect(try await cluster.fixture.send(.DELETE, cluster.path).status == .noContent)
            #expect(try await cluster.wanted() == nil)
            #expect(try await cluster.generation() == generation + 1)
            #expect(try await cluster.managers().isEmpty)
            #expect(try await StoredSecret.query(on: cluster.fixture.app.db).count() == 0)

            #expect(try await cluster.fixture.send(.PUT, cluster.path, body: external).status == .ok)
            #expect(try await cluster.current().managed == nil)
            #expect(try reason(try await cluster.put(request(certificate))).contains("Somebody else's"))
        }
    }

    @Test("A late report about a removed gateway says nothing about the next one")
    func lateReport() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withCluster { cluster in
            _ = try await cluster.put(request(certificate))
            let removed = try #require(try await cluster.wanted()).revision
            try await cluster.report(isRunning: true, hostnames: ["a"])
            #expect(try await cluster.fixture.send(.DELETE, cluster.path).status == .noContent)

            _ = try await cluster.put(request(certificate))
            try await cluster.report(isRunning: true, hostnames: ["a"], revision: removed)
            #expect(try await !cluster.managed().isRunning)
            #expect(try await cluster.managed().deployedAt == nil)
            try await cluster.report(isRunning: true, hostnames: ["a"])
            #expect(try await cluster.managed().isRunning)
        }
    }

    @Test("Objects are split over hosts only where there are enough, and for good")
    func layouts() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withCluster(["a", "b", "c", "d"]) { cluster in
            #expect(try reason(try await cluster.put(request(certificate, layout: .erasure42))).contains("6 hosts"))
            #expect(try await cluster.put(request(certificate, layout: .erasure22)).status == .accepted)
            let code = try #require(try await cluster.wanted()).erasureCode
            #expect((code.dataParts, code.codingParts) == (2, 2))
            #expect(try reason(try await cluster.put(request(nil, layout: .replicated))).contains("can't change"))
            #expect(try await cluster.put(request(nil)).status == .accepted)
            #expect(try await cluster.managed().dataLayout == .erasure22)
            try await cluster.report(isRunning: true)

            // Three would be enough for the volumes.
            let host = try cluster.fixture.path("/hosts/\(cluster.hosts["d"]!)")
            #expect(try reason(try await cluster.fixture.send(.DELETE, host)).contains("at least 4 others"))

            // The pool stays, and so does the way it keeps objects.
            #expect(try await cluster.fixture.send(.DELETE, cluster.path).status == .noContent)
            #expect(try await cluster.fixture.current().management?.objectDataLayout == .erasure22)
            #expect(try reason(try await cluster.fixture.send(.DELETE, host)).contains("at least 4 others"))
            #expect(
                try reason(try await cluster.put(request(certificate, layout: .replicated))).contains("can't change"))
        }
        try await withCluster(["a", "b", "c", "d"], copies: 1) { (cluster: Cluster) async throws in
            #expect(try reason(try await cluster.put(request(certificate, layout: .erasure22))).contains("one copy"))
            #expect(try await cluster.put(request(certificate)).status == .accepted)
        }
    }

    @Test(
        "It needs a cluster that can hold data, a storage controller that knows how, and someone who manages the site")
    func requirements() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withManagedCephFixture { (fixture: ManagedCephFixture) async throws in
            let cluster = Cluster(fixture: fixture, hosts: [:], controller: UUID())
            #expect(try reason(try await cluster.put(request(certificate))).contains("no Ceph cluster"))
        }
        try await withCluster(hasDisks: false) { (cluster: Cluster) async throws in
            #expect(try reason(try await cluster.put(request(certificate))).contains("can't hold data yet"))
        }
        try await withCluster(capabilities: [AgentProtocolCompatibility.cephCluster]) {
            (cluster: Cluster) async throws in
            #expect(try reason(try await cluster.put(request(certificate))).contains("too old"))
        }
        try await withCluster { (cluster: Cluster) async throws in
            let token = cluster.fixture.memberToken
            #expect(try await cluster.put(request(certificate), token: token).status == .forbidden)
            #expect(try await ObjectStorageGateway.query(on: cluster.fixture.app.db).count() == 0)
            #expect(try await StoredSecret.query(on: cluster.fixture.app.db).count() == 0)
        }
    }

    @Test("A host that can't look after the gateway doesn't take over as storage controller")
    func takeOver() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withCluster(tooOld: ["b"]) { cluster in
            func move(to name: String) async throws -> TestingHTTPResponse {
                try await cluster.fixture.send(
                    .PUT, cluster.fixture.path("/storage-controller"),
                    body: UpdateStorageControllerRequest(storageControllerAgentId: cluster.hosts[name]!))
            }
            // Without a gateway, any of them does.
            #expect(try await move(to: "b").status == .ok)
            #expect(try await move(to: "a").status == .ok)

            _ = try await cluster.put(request(certificate))
            #expect(try reason(try await move(to: "b")).contains("too old"))
            // Its services may still have to go.
            #expect(try await cluster.fixture.send(.DELETE, cluster.path).status == .noContent)
            #expect(try reason(try await move(to: "b")).contains("too old"))
            #expect(try await move(to: "c").status == .ok)
        }
    }

    @Test("A cluster that Strato forgets leaves its gateway behind as somebody else's")
    func forgottenCluster() async throws {
        let certificate = try TestCertificate(for: ["s3.example.com"])
        try await withCluster { cluster in
            _ = try await cluster.put(request(certificate))
            let path = try cluster.fixture.path("?leaveRunning=true")
            #expect(try reason(try await cluster.fixture.send(.DELETE, path)).contains("still being set up"))
            try await cluster.report(isRunning: true, hostnames: ["a"])
            let key = try #require(try await cluster.wanted()).secretKey

            // The cluster gets the first of these changes, and not the second.
            _ = try await cluster.put(request(certificate, port: 8443))
            let revision = try #require(try await cluster.wanted()).revision
            try await cluster.report(isRunning: true, hostnames: ["a"])
            _ = try await cluster.put(request(certificate, port: 9443))
            try await cluster.report(isRunning: true, hostnames: ["a"], revision: revision)
            #expect(try await !cluster.managed().isRunning)
            #expect(try await cluster.fixture.send(.DELETE, path).status == .noContent)
            let gateway = try await cluster.current()
            #expect(gateway.managed == nil)
            #expect(gateway.endpoint == "https://s3.example.com:8443")
            #expect(gateway.adminEndpoint == gateway.endpoint)
            #expect(try await cluster.managers().map(\.secretKey) == [key])
            #expect(try await StoredSecret.query(on: cluster.fixture.app.db).count() == 1)
        }
    }

    @Test(
        "The address must be free and in the network of the hosts",
        arguments: [
            ("10.0.0.50", "10.0.0.0/24", "10.0.0.50/24"), ("10.0.1.50", "10.0.0.0/24", nil),
            ("10.0.0.0", "10.0.0.0/24", nil), ("10.0.0.255", "10.0.0.0/24", nil), ("10.0.0.1", "10.0.0.0/24", nil),
            ("fd00::50", "10.0.0.0/24", nil), ("fd00::50", "fd00::/64", "fd00::50/64"),
            ("fd01::50", "fd00::/64", nil), ("fd00:0::1", "fd00::/64", nil),
        ])
    func address(text: String, network: String, expected: String?) {
        let own = network.contains(":") ? "fd00::1" : "10.0.0.1"
        let host = CephClusterPlan.Host(
            agentID: UUID(), hostname: "a", address: own, network: network, runsMonitor: true, devicePaths: [])
        let result = try? ManagedObjectStorageGateway.virtualAddress(text, in: CephClusterPlan(hosts: [host]))
        #expect(result == expected)
        var other = host
        other.network = "192.168.0.0/24"
        #expect(throws: Abort.self) {
            try ManagedObjectStorageGateway.virtualAddress(text, in: CephClusterPlan(hosts: [host, other]))
        }
    }

    @Test("A certificate must be for the name, valid now, and come with its key")
    func certificates() throws {
        let good = try TestCertificate(for: ["s3.example.com", "*.s3.example.com"])
        let certificate = try GatewayCertificate(chain: good.chain, privateKey: good.privateKey)
        try certificate.validate(for: "s3.example.com", at: Date())
        #expect(throws: Abort.self) { try certificate.validate(for: "example.com", at: Date()) }
        #expect(GatewayCertificate.covers("*.example.com", "s3.example.com"))
        #expect(!GatewayCertificate.covers("*.example.com", "a.s3.example.com"))
        #expect(!GatewayCertificate.covers("*.example.com", "example.com"))

        #expect(throws: Abort.self) { try GatewayCertificate(chain: good.authority, privateKey: good.privateKey) }
        #expect(throws: Abort.self) { try GatewayCertificate(chain: good.chain, privateKey: good.chain) }
        #expect(throws: Abort.self) { try GatewayCertificate(chain: "", privateKey: good.privateKey) }
        for (names, lifetime) in [(["s3.example.com"], -60.0), ([], 60)] {
            let bad = try TestCertificate(for: names, lifetime: lifetime)
            let certificate = try GatewayCertificate(chain: bad.chain, privateKey: bad.privateKey)
            #expect(throws: Abort.self) { try certificate.validate(for: "s3.example.com", at: Date()) }
        }
    }

    @Test(
        "Values that can't work are refused",
        arguments: [
            ("10.0.0.1", 443, "10.0.0.50"), ("no name", 443, "10.0.0.50"), ("s3.example.com", 0, "10.0.0.50"),
            ("s3.example.com", 7480, "10.0.0.50"), ("s3.example.com", 443, "10.0.0.50/24"),
            ("s3.example.com", 443, "s3"),
        ])
    func validation(hostname: String, port: Int, address: String) {
        var request = request(nil, hostname: hostname, port: port, address: address)
        #expect(throws: Abort.self) { try request.validate() }
    }

    @Test("A plan from before there were gateways can still be read")
    func oldPlan() throws {
        let plan = try JSONDecoder().decode(
            CephClusterPlan.self, from: Data(#"{"replicaCount":3,"hosts":[],"hasPool":true,"clients":[]}"#.utf8))
        #expect((plan.objectGateway, plan.objectLayout, plan.hostCount) == (nil, nil, 3))
    }
}
