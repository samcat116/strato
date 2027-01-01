import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Choosing a VM's CPU type through the API (STR-413).
@Suite("VM CPU types over the API", .serialized, .postgresFixture)
final class VMCPUTypeTests {
    private struct Lab {
        let app: Application
        let builder: TestDataBuilder
        let fixture: ProjectFixture
        let image: Image
        let host: Agent

        /// The new VM as the database has it, or nil after a refusal.
        @discardableResult
        func create(
            _ cpuType: String?, hypervisor: String? = nil, maxMemory: Int64? = nil, tpm: Bool? = nil,
            _ assertions: (TestingHTTPResponse) throws -> Void = { #expect($0.status == .accepted) }
        ) async throws -> VM? {
            let name = "vm-\(UUID().uuidString.prefix(8).lowercased())"
            var body: [String: Any] = [
                "name": name, "imageId": try image.requireID().uuidString,
                "projectId": try fixture.project.requireID().uuidString, "networkName": "default",
                "cpu": 1, "memory": 1 << 30, "disk": 10 << 30,
            ]
            body["cpuType"] = cpuType
            body["hypervisorType"] = hypervisor
            body["maxMemory"] = maxMemory
            body["tpm"] = tpm
            try await send(.POST, "/api/vms", body, assertions)
            return try await VM.query(on: app.db).filter(\.$name == name).first()
        }

        func expectCreated(
            _ cpuType: String?, as expected: VMCPUType, sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let vm = try #require(try await create(cpuType), sourceLocation: sourceLocation)
            #expect(vm.cpuType == expected, sourceLocation: sourceLocation)
        }

        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: Any],
            _ assertions: (TestingHTTPResponse) throws -> Void
        ) async throws {
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                req.headers.contentType = .json
                req.body = ByteBuffer(data: try JSONSerialization.data(withJSONObject: body))
            } afterResponse: {
                try assertions($0)
            }
        }

        func list() async throws -> VMCPUTypesResponse {
            var response: VMCPUTypesResponse?
            try await send(.GET, "/api/vm-cpu-types?project_id=\(try fixture.project.requireID())", [:]) { res in
                #expect(res.status == .ok)
                response = try res.content.decode(VMCPUTypesResponse.self)
            }
            return try #require(response)
        }

        func offer(_ types: [String]?) async throws {
            host.hypervisors = [
                HypervisorSupport(type: .qemu, available: true, accelerated: true, cpuTypes: types)
            ]
            try await host.save(on: app.db)
        }

        func hosts() async throws -> VMCPUTypePolicy.PlacementHosts {
            try await VMCPUTypePolicy.placementHosts(for: fixture.project, on: app.db)
        }

        /// A stopped VM of type `host` on this lab's host.
        func stoppedVM() async throws -> VM {
            let vm = try await builder.createVM(name: "old", project: fixture.project)
            vm.hypervisorId = try host.requireID().uuidString
            vm.setStatus(.shutdown)
            vm.desiredStatus = .shutdown
            try await vm.save(on: app.db)
            return vm
        }

        func change(
            _ vm: VM, to type: String, _ assertions: (TestingHTTPResponse) throws -> Void
        ) async throws -> VM {
            try await send(.PUT, "/api/vms/\(try vm.requireID())", ["cpuType": type], assertions)
            return try #require(await VM.find(vm.id, on: app.db))
        }
    }

    private func withLab(_ test: (Lab) async throws -> Void) async throws {
        try await withProjectApp(prefix: "cpu") { app, builder, fixture in
            try await builder.createNetwork(name: "default", project: fixture.project)
            let image = try await builder.createImage(project: fixture.project, uploadedBy: fixture.user)
            let host = try await builder.createAgent(
                named: "host", architecture: .x86_64, networkCapability: .overlay, metadataServiceCapable: true,
                lastHeartbeat: Date(),
                siteID: try await builder.placementSite(for: fixture.project).requireID(),
                organizationScope: .organization(try fixture.organization.requireID()))
            let lab = Lab(app: app, builder: builder, fixture: fixture, image: image, host: host)
            try await lab.offer(["x86-64-v2", "x86-64-v3", "EPYC-Milan"])
            try await test(lab)
        }
    }

    @Test("A new VM gets the portable default, or the type it asks for")
    func create() async throws {
        try await withLab { lab in
            try await lab.expectCreated(nil, as: .portable(.v3))
            // The type is stored as plain text.
            let sql = try #require(lab.app.db as? any SQLDatabase)
            let stored = try await sql.raw("SELECT cpu_type FROM vms").all(decodingColumn: "cpu_type", as: String.self)
            #expect(stored == ["x86-64-v3"])
            try await lab.expectCreated("host", as: .host)
            try await lab.expectCreated("EPYC-Milan", as: .model("EPYC-Milan"))
            // No host has this one. The placement says so, not the request.
            try await lab.expectCreated("x86-64-v4", as: .portable(.v4))
        }
    }

    @Test("While no host offers the default, a new VM gets the host's CPU")
    func defaultNeedsAHost() async throws {
        try await withLab { lab in
            try await lab.offer(nil)
            try await lab.expectCreated(nil, as: .host)
            try await lab.offer(["x86-64-v2"])
            try await lab.expectCreated(nil, as: .host)

            // A lost connection says nothing about what a host can run.
            try await lab.offer(["x86-64-v3"])
            lab.host.status = .offline
            try await lab.host.save(on: lab.app.db)
            try await lab.expectCreated(nil, as: .portable(.v3))

            // An administrator who takes a host offline takes its offers along.
            lab.host.administrativelyOffline = true
            try await lab.host.save(on: lab.app.db)
            try await lab.expectCreated(nil, as: .host)
        }
    }

    @Test("Hosts where the VM can't be placed don't decide its default")
    func defaultIgnoresOtherHosts() async throws {
        try await withLab { lab in
            try await lab.offer(nil)
            let v3 = [HypervisorSupport(type: .qemu, available: true, accelerated: true, cpuTypes: ["x86-64-v3"])]
            let own = OrganizationScope.organization(try lab.fixture.organization.requireID())
            let foreign = OrganizationScope.organization(
                try await lab.builder.createOrganization(name: "Other tenant").requireID())
            for (name, scope) in [("other-tenant", foreign), ("other-site", own)] {
                let site = try await lab.builder.createSite(name: name, organizationScope: scope)
                _ = try await lab.builder.createAgent(
                    named: name, architecture: .x86_64, hypervisors: v3, networkCapability: .overlay,
                    metadataServiceCapable: true,
                    lastHeartbeat: Date(),
                    siteID: try site.requireID(), organizationScope: scope)
                try await lab.expectCreated(nil, as: .host)
                // The list covers the organization, and never another one.
                let types = try await lab.list()
                #expect(types.types == (name == "other-site" ? ["host", "x86-64-v3"] : ["host"]))
            }
        }
    }

    @Test("A host without the equipment a VM needs doesn't decide its default")
    func defaultNeedsAnEquippedHost() async throws {
        try await withLab { lab in
            let withoutTPM = try #require(try await lab.create(nil, tpm: true))
            #expect(withoutTPM.cpuType == .host)
            lab.host.tpmCapable = true
            try await lab.host.save(on: lab.app.db)
            let withTPM = try #require(try await lab.create(nil, tpm: true))
            #expect(withTPM.cpuType == .portable(.v3))
            lab.host.networkCapability = NetworkCapability.userMode.protocolValue
            try await lab.host.save(on: lab.app.db)
            try await lab.expectCreated(nil, as: .host)
        }
    }

    @Test("A host whose agent predates the identity daemon doesn't decide the default of a VM that has it")
    func defaultNeedsTheIdentityDaemon() async throws {
        try await withLab { lab in
            let requirements = VMPlacementRequirements(
                cpu: 1, memory: 1 << 30, disk: 10 << 30, architecture: .x86_64, requiresVMGuestIdentity: true)
            func defaultType() async throws -> VMCPUType {
                try await VMCPUTypePolicy.defaultType(
                    configured: .portable(.v3), for: requirements, hosts: lab.hosts(), on: lab.app.db)
            }
            #expect(try await defaultType() == .host)
            let sql = try #require(lab.app.db as? any SQLDatabase)
            let capabilities = "[\"\(AgentProtocolCompatibility.vmGuestIdentity)\"]"
            try await sql.raw(
                "UPDATE agents SET protocol_capabilities = \(bind: capabilities)::json WHERE id = \(bind: lab.host.requireID())"
            ).run()
            #expect(try await defaultType() == .portable(.v3))
        }
    }

    @Test("One suitable host among many older ones is enough for the default")
    func defaultLooksAtEveryHost() async throws {
        try await withLab { lab in
            try await lab.offer(nil)
            // More than are read at a time.
            for number in 1...40 {
                _ = try await lab.builder.copyAgent(lab.host.requireID(), named: "older-\(number)")
            }
            try await lab.expectCreated(nil, as: .host)
            let last = try #require(await Agent.query(on: lab.app.db).sort(\.$id, .descending).first())
            last.hypervisors = [
                HypervisorSupport(type: .qemu, available: true, accelerated: true, cpuTypes: ["x86-64-v3"])
            ]
            try await last.save(on: lab.app.db)
            try await lab.expectCreated(nil, as: .portable(.v3))
        }
    }

    @Test("A host that can't enforce burstable limits doesn't decide the default of a burstable VM")
    func defaultNeedsBurstableSupport() async throws {
        try await withLab { lab in
            let requirements = VMPlacementRequirements(
                cpu: 1, memory: 1 << 30, disk: 10 << 30, architecture: .x86_64,
                resourceClass: try WorkloadResourceClassSnapshot(
                    classID: WorkloadResourceClassSnapshot.burstableID, siteID: UUID(), revision: 1,
                    policy: .burstable))
            func defaultType() async throws -> VMCPUType {
                try await VMCPUTypePolicy.defaultType(
                    configured: .portable(.v3), for: requirements, hosts: lab.hosts(), on: lab.app.db)
            }
            #expect(try await defaultType() == .host)
            // Without any pressure report, which the scheduler waits for.
            lab.host.resourceClassEnforcement = [
                .init(
                    backend: .qemuVM, controllersDelegated: true, stableOwnership: true,
                    preExecutionEnforcement: true, effectiveReadback: true)
            ]
            try await lab.host.save(on: lab.app.db)
            #expect(try await defaultType() == .portable(.v3))
        }
    }

    @Test("Only someone who can read the project gets its CPU types")
    func listNeedsAProject() async throws {
        try await withLab { lab in
            try await lab.send(.GET, "/api/vm-cpu-types", [:]) { #expect($0.status == .badRequest) }
            let organization = try await lab.builder.createOrganization(name: "Other tenant")
            let project = try await lab.builder.createProject(
                name: "theirs", description: "", organization: organization)
            try await lab.send(.GET, "/api/vm-cpu-types?project_id=\(try project.requireID())", [:]) {
                #expect($0.status == .forbidden)
            }
        }
    }

    @Test("A type that can't work is refused at once")
    func refusals() async throws {
        try await withLab { lab in
            func refuse(
                _ type: String, hypervisor: String? = nil, maxMemory: Int64? = nil, reason: String
            ) async throws {
                let vm = try await lab.create(type, hypervisor: hypervisor, maxMemory: maxMemory) { res in
                    #expect(res.status == .badRequest)
                    #expect(res.body.string.contains(reason), "\(res.body.string)")
                }
                #expect(vm == nil)
            }
            try await refuse("x86-64-v9", reason: "cpuType")
            try await refuse("EPYC'/>", reason: "cpuType")
            try await refuse("x86-64-v3", maxMemory: 961 << 30, reason: "960 GiB")
        }
    }

    @Test("Only x86 QEMU VMs can have another CPU than their host's")
    func policy() throws {
        func validate(_ hypervisor: HypervisorType, _ architecture: CPUArchitecture?) throws {
            try VMCPUTypePolicy.validate(
                .portable(.v3), hypervisor: hypervisor, architecture: architecture, maxMemory: 1 << 30)
        }
        try validate(.qemu, .x86_64)
        try validate(.qemu, nil)
        #expect(throws: Abort.self) { try validate(.qemu, .arm64) }
        #expect(throws: Abort.self) { try validate(.firecracker, .x86_64) }
        #expect(throws: Abort.self) { try validate(.appleVirtualization, .arm64) }
        try VMCPUTypePolicy.validate(.host, hypervisor: .firecracker, architecture: .arm64, maxMemory: 1 << 45)
    }

    @Test("A stopped VM changes its CPU type, and its host hears of it")
    func change() async throws {
        try await withLab { lab in
            let vm = try await lab.stoppedVM()
            let changed = try await lab.change(vm, to: "x86-64-v3") { res in
                #expect(res.status == .ok)
                let cpuType = try res.content.get(String.self, at: "cpuType")
                #expect(cpuType == "x86-64-v3")
            }
            #expect(changed.cpuType == .portable(.v3))
            #expect(changed.generation == vm.generation + 1)

            // The same type again changes nothing.
            let repeated = try await lab.change(vm, to: "x86-64-v3") { #expect($0.status == .ok) }
            #expect(repeated.generation == changed.generation)
        }
    }

    @Test("A request for the type a VM had doesn't pass over a change that commits first")
    func concurrentChange() async throws {
        try await withLab { lab in
            let vm = try await lab.stoppedVM()
            let (locked, ready) = AsyncStream.makeStream(of: Void.self)
            async let first: Void = lab.app.db.transaction { tx in
                _ = try await vm.lockAndRefresh(on: tx)
                vm.cpuType = .portable(.v3)
                try await vm.save(on: tx)
                ready.yield()
                // The request below reads `host`, then waits for the row.
                try await Task.sleep(for: .milliseconds(500))
            }
            for await _ in locked { break }
            _ = try await lab.change(vm, to: "host") { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("just changed"), "\(res.body.string)")
            }
            try await first
        }
    }

    @Test("A running VM, a checkpoint and a host without the type each block the change")
    func blockedChanges() async throws {
        try await withLab { lab in
            func expectConflict(_ vm: VM, _ type: String, _ reason: String) async throws {
                let after = try await lab.change(vm, to: type) { res in
                    #expect(res.status == .conflict)
                    #expect(res.body.string.contains(reason), "\(res.body.string)")
                }
                #expect(after.cpuType == .host)
                #expect(after.generation == vm.generation)
            }
            let vm = try await lab.stoppedVM()
            try await expectConflict(vm, "x86-64-v4", "It offers: host, x86-64-v2, x86-64-v3, EPYC-Milan")
            try await lab.offer(nil)
            try await expectConflict(vm, "x86-64-v3", "Update its agent")
            try await lab.offer(["x86-64-v3"])

            vm.setStatus(.running)
            vm.setFixtureDesiredStatus(.running)
            try await vm.save(on: lab.app.db)
            try await expectConflict(vm, "x86-64-v3", "Stop the VM first")
        }
    }

    @Test("An agent that would ignore the change can't have a VM go back to `host`")
    func changeToHostNeedsACurrentAgent() async throws {
        try await withLab { lab in
            let vm = try await lab.stoppedVM()
            vm.cpuType = .portable(.v3)
            try await vm.save(on: lab.app.db)
            try await lab.offer(nil)
            let refused = try await lab.change(vm, to: "host") { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("Update its agent"), "\(res.body.string)")
            }
            #expect(refused.cpuType == .portable(.v3))
            // An empty list comes from a current agent on a host without any level.
            try await lab.offer([])
            let changed = try await lab.change(vm, to: "host") { #expect($0.status == .ok) }
            #expect(changed.cpuType == .host)
        }
    }

    @Test("A portable VM can't be given more memory than its CPU can address")
    func resizeBeyondAddressing() async throws {
        try await withLab { lab in
            lab.host.totalMemory = 4 << 40
            lab.host.availableMemory = 4 << 40
            try await lab.host.save(on: lab.app.db)
            let vm = try await lab.stoppedVM()
            vm.cpuType = .portable(.v3)
            try await vm.save(on: lab.app.db)
            try await lab.send(.PUT, "/api/vms/\(try vm.requireID())", ["memory": 961 << 30]) { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("960 GiB"), "\(res.body.string)")
            }
        }
    }

    @Test("The list has the default and every type some host offers")
    func list() async throws {
        try await withLab { lab in
            var types = try await lab.list()
            #expect(types.defaultType == "x86-64-v3")
            #expect(types.types == ["host", "x86-64-v2", "x86-64-v3", "EPYC-Milan"])

            try await lab.offer(nil)
            types = try await lab.list()
            #expect(types.defaultType == "host")
            #expect(types.types == ["host"])
        }
    }
}
