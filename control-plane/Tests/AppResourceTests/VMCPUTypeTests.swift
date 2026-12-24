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
            _ cpuType: String?, hypervisor: String? = nil, maxMemory: Int64? = nil,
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

        func offer(_ types: [String]?) async throws {
            host.hypervisors = [
                HypervisorSupport(type: .qemu, available: true, accelerated: true, cpuTypes: types)
            ]
            try await host.save(on: app.db)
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
                named: "host", architecture: .x86_64, lastHeartbeat: Date(),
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
            try await lab.expectCreated("host", as: .host)
            try await lab.expectCreated("EPYC-Milan", as: .model("EPYC-Milan"))
            // No host has this one. The placement says so, not the request.
            try await lab.expectCreated("x86-64-v4", as: .portable(.v4))
        }
    }

    @Test("The type is stored as plain text")
    func storage() async throws {
        try await withLab { lab in
            try await lab.create(nil)
            let sql = try #require(lab.app.db as? any SQLDatabase)
            let stored = try await sql.raw("SELECT cpu_type FROM vms").all(decodingColumn: "cpu_type", as: String.self)
            #expect(stored == ["x86-64-v3"])
        }
    }

    @Test("While no host offers the default, a new VM gets the host's CPU")
    func defaultNeedsAHost() async throws {
        try await withLab { lab in
            try await lab.offer(nil)
            try await lab.expectCreated(nil, as: .host)
            try await lab.offer(["x86-64-v2"])
            try await lab.expectCreated(nil, as: .host)

            // Being offline says nothing about what the fleet can run.
            try await lab.offer(["x86-64-v3"])
            lab.host.status = .offline
            try await lab.host.save(on: lab.app.db)
            try await lab.expectCreated(nil, as: .portable(.v3))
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
            func list() async throws -> VMCPUTypesResponse {
                var response: VMCPUTypesResponse?
                try await lab.send(.GET, "/api/vm-cpu-types", [:]) { res in
                    #expect(res.status == .ok)
                    response = try res.content.decode(VMCPUTypesResponse.self)
                }
                return try #require(response)
            }
            var types = try await list()
            #expect(types.defaultType == "x86-64-v3")
            #expect(types.types == ["host", "x86-64-v2", "x86-64-v3", "EPYC-Milan"])

            try await lab.offer(nil)
            types = try await list()
            #expect(types.defaultType == "host")
            #expect(types.types == ["host"])
        }
    }
}
