import Fluent
import StratoShared
import SQLKit
import Synchronization
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for the VM/sandbox guest-exec surface: HTTP validation and gating,
/// the `GuestExecSessionManager` pending/attach lifecycle, agent-ownership
/// anti-spoofing, and the sandbox logs endpoint's Loki gating. The
/// browser-attach relay has a separate live-WebSocket integration suite.
@Suite("Guest Exec and Sandbox Log Tests", .serialized, .postgresFixture)
final class GuestExecTests {

    /// Same harness shape as `SandboxTests`: full middleware stack,
    /// role-binding-backed authorization, API-key auth, one org/project and
    /// one pre-created sandbox.
    private func withSandboxTestApp(
        _ test: (Application, User, Project, Sandbox, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "execuser",
                email: "exec@example.com",
                displayName: "Exec User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Exec Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Exec Project",
                description: "Project for sandbox exec tests",
                organization: org
            )
            let sandbox = try await builder.createSandbox(name: "exec-sandbox", project: project)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, project, sandbox, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// Registers an in-memory agent (current wire protocol) and optionally
    /// maps a workload to it. VM guest exec is opt-in so tests cannot
    /// accidentally model today's bridge-less production agent as capable.
    private func registerAgent(
        app: Application,
        sandbox: Sandbox? = nil,
        vm: VM? = nil,
        named agentName: String = "exec-agent",
        supportsVMGuestExec: Bool? = nil
    ) async throws -> String {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app,
            named: agentName,
            hostname: "test-host",
            hypervisors: [
                HypervisorSupport(
                    type: .qemu,
                    available: true,
                    accelerated: true,
                    supportsVsock: true,
                    supportsGuestExec: supportsVMGuestExec)
            ],
            sandboxCapable: true)
        if let sandbox {
            sandbox.hypervisorId = agentID
            try await sandbox.save(on: app.db)
        }
        if let vm {
            vm.hypervisorId = agentID
            try await vm.save(on: app.db)
        }
        return agentID
    }

    private struct ExecBody: Content {
        var command: [String]?
        var env: [String: String]?
        var workingDir: String?
        var tty: Bool?
        var rows: Int?
        var cols: Int?
    }

    enum AuditedVMGuestExecutionRoute: CaseIterable, Sendable {
        case exec
        case run

        var suffix: String {
            switch self {
            case .exec: "exec"
            case .run: "actions/run"
            }
        }

        var domainRequestEvent: String {
            switch self {
            case .exec: "vm.exec.requested"
            case .run: "vm.command.requested"
            }
        }
    }

    // MARK: - POST /api/sandboxes/:id/exec validation

    @Test("POST exec rejects an empty command array")
    func execRejectsEmptyCommand() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: []))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("POST exec rejects a body without a command")
    func execRejectsMissingCommand() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody())
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("POST exec is rejected (400) while the sandbox is not running")
    func execRejectedWhenNotRunning() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("POST exec is rejected (409) for a running sandbox with no placement")
    func execRejectedWhenUnplaced() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            sandbox.setStatus(.running)
            try await sandbox.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("POST exec is rejected (503) when this replica does not hold the agent socket")
    func execUnavailableWithoutLocalSocket() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            // Registered in the database (current protocol) but with no
            // WebSocket in this process's websocketManager — the same shape
            // as the socket living on another replica.
            _ = try await self.registerAgent(app: app, sandbox: sandbox)
            sandbox.setStatus(.running)
            try await sandbox.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
            }
        }
    }

    @Test("POST exec is denied (403) for a viewer (sandbox:exec is operator and above)")
    func execDeniedWithoutPermission() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let viewer = try await TestDataBuilder(db: app.db).createUser(
                username: "exec-viewer", email: "exec-viewer@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: viewer.id!, role: .viewer,
                nodeType: .project, nodeID: project.id!, createdBy: nil, on: app.db)
            let viewerToken = try await viewer.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: viewerToken)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - POST /api/vms/:id/exec validation

    @Test("VM exec is denied (403) without a deliberate vm:exec grant")
    func vmExecDeniedWithoutPermission() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)
            let path = "/api/vms/\(vm.id!.uuidString.lowercased())/exec"

            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            let apiRequests = try await self.auditEvents(ofType: "api.request", on: app)
            #expect(apiRequests.count == 1)
            let apiRequest = try #require(apiRequests.first)
            #expect(apiRequest.path == path)
            #expect(apiRequest.status == 403)
            #expect(apiRequest.resourceType == "vms")
            #expect(apiRequest.resourceID == vm.id?.uuidString)
            #expect(apiRequest.action == "exec")
            #expect(try await self.auditEvents(ofType: "vm.exec.requested", on: app).isEmpty)
        }
    }

    @Test("VM exec rejects an empty command array")
    func vmExecRejectsEmptyCommand() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)

            try await app.test(.POST, "/api/vms/\(vm.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: []))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("VM exec rejects an oversized command argument before acceptance")
    func vmExecRejectsOversizedCommandArgument() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(
                name: "oversized-exec-vm", project: project)
            let path = "/api/vms/\(vm.id!.uuidString.lowercased())/exec"
            let oversizedArgument = String(repeating: "x", count: Validate.textLength + 1)

            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: [oversizedArgument]))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            let requests = try await self.auditEvents(ofType: "api.request", on: app)
            #expect(requests.count == 1)
            #expect(requests.first?.status == 400)
            #expect(requests.first?.metadata == nil)
            #expect(try await self.auditEvents(ofType: "vm.exec.requested", on: app).isEmpty)
        }
    }

    @Test(
        "Invalid VM guest-execution environment is status-only in generic audit",
        arguments: AuditedVMGuestExecutionRoute.allCases)
    func invalidGuestExecutionEnvironmentIsRedacted(
        route: AuditedVMGuestExecutionRoute
    ) async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(
                name: "redacted-exec-vm", project: project)
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(
                app: app, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            let keySentinel = "STR84_ENV_KEY_MUST_NOT_REACH_AUDIT"
            let valueSentinel = "STR84_ENV_VALUE_MUST_NOT_REACH_AUDIT"
            let overlongValue =
                valueSentinel + String(repeating: "x", count: Validate.textLength + 1)
            let path = "/api/vms/\(vm.id!.uuidString.lowercased())/\(route.suffix)"

            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    ExecBody(
                        command: ["/usr/bin/id"],
                        env: [keySentinel: overlongValue]))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            let requests = try await self.auditEvents(ofType: "api.request", on: app)
            #expect(requests.count == 1)
            let request = try #require(requests.first)
            #expect(request.path == path)
            #expect(request.status == 400)
            #expect(request.resourceType == "vms")
            #expect(request.resourceID == vm.id?.uuidString)
            #expect(request.action == route.suffix)
            #expect(request.metadata == nil)
            let persistedMetadata = request.metadataJSON ?? ""
            #expect(!persistedMetadata.contains(keySentinel))
            #expect(!persistedMetadata.contains(valueSentinel))
            #expect(
                try await self.auditEvents(ofType: route.domainRequestEvent, on: app).isEmpty)
        }
    }

    @Test("VM exec is rejected (400) while the VM is not running")
    func vmExecRejectedWhenNotRunning() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)

            try await app.test(.POST, "/api/vms/\(vm.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("VM exec is rejected (409) for a running VM with no placement")
    func vmExecRejectedWhenUnplaced() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)
            vm.guestAgentEnabled = true
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            try await app.test(.POST, "/api/vms/\(vm.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("VM exec is rejected (400) when the VM guest agent was not enabled")
    func vmExecRejectedWithoutGuestAgent() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            try await app.test(.POST, "/api/vms/\(vm.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("guest agent enabled"))
            }
        }
    }

    @Test("VM exec is rejected (503) when the assigned agent does not advertise its bridge")
    func vmExecUnavailableWithoutAdvertisedBridge() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(app: app, vm: vm)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            try await app.test(.POST, "/api/vms/\(vm.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
                #expect(res.body.string.contains("does not support VM guest exec"))
            }
        }
    }

    @Test("VM exec is rejected (503) when no replica holds the agent socket")
    func vmExecUnavailableWithoutLocalSocket() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "exec-vm", project: project)
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(app: app, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            try await app.test(.POST, "/api/vms/\(vm.id!)/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/bin/sh"]))
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
                #expect(res.body.string.contains("is not connected to the control plane"))
            }
        }
    }

    // MARK: - STR-381: guest frame admission

    /// Edges of the guest's `u16` decoder. Zero decodes but is refused too:
    /// a zero-sized PTY is unusable, and omitting a dimension already asks for
    /// the guest default.
    private static let geometryCases: [(rows: Int?, cols: Int?, admitted: Bool)] = [
        (-1, 80, false), (0, 80, false), (65536, 80, false),
        (24, -1, false), (24, 0, false), (24, 65536, false),
        (1, 1, true), (65535, 65535, true), (nil, nil, true),
    ]

    @Test("VM and sandbox exec refuse terminal sizes the guest cannot decode before admission")
    func execGeometryIsCheckedBeforeAdmission() async throws {
        try await withSandboxTestApp { app, user, project, sandbox, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "geometry-vm", project: project)
            vm.guestAgentEnabled = true
            // Registered but with no socket in this replica: a request that
            // passes validation stops at the 503 socket check, before any
            // session capacity is reserved.
            _ = try await self.registerAgent(app: app, sandbox: sandbox, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)
            sandbox.setStatus(.running)
            try await sandbox.save(on: app.db)

            for path in ["/api/vms/\(vm.id!)/exec", "/api/sandboxes/\(sandbox.id!)/exec"] {
                for geometry in Self.geometryCases {
                    try await app.test(.POST, path) { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        try req.content.encode(
                            ExecBody(command: ["/bin/sh"], tty: true, rows: geometry.rows, cols: geometry.cols))
                    } afterResponse: { res in
                        let label =
                            "\(path) rows=\(String(describing: geometry.rows)) cols=\(String(describing: geometry.cols))"
                        if geometry.admitted {
                            #expect(res.status == .serviceUnavailable, "\(label)")
                        } else {
                            #expect(res.status == .badRequest, "\(label)")
                            #expect(res.body.string.contains("between 1 and 65535"), "\(label)")
                        }
                    }
                }
            }
            #expect(try await VMExecSessionLimits.list(vmID: vm.requireID(), on: app.db).isEmpty)
            #expect(try await self.auditEvents(ofType: "vm.exec.requested", on: app).isEmpty)
        }
    }

    @Test(
        "A compact exec body that escapes past the guest frame is refused before admission",
        arguments: AuditedVMGuestExecutionRoute.allCases)
    func escapedExecFrameIsRefused(route: AuditedVMGuestExecutionRoute) async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "frame-vm", project: project)
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(app: app, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            // The issue's counterexample: about 657 KiB of compact JSON, which
            // the agent's escaping encoder turns into a 1.28 MiB guest line.
            let slashes = String(repeating: "/", count: 4096)
            let command = ["/bin/true"] + Array(repeating: slashes, count: 100)
            let env = Dictionary(uniqueKeysWithValues: (0..<64).map { ("K\($0)", slashes) })

            try await app.test(.POST, "/api/vms/\(vm.id!)/\(route.suffix)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                // Compact, as a client would send it: Vapor's own encoder
                // escapes slashes, which would double the body.
                let encoder = JSONEncoder()
                encoder.outputFormatting = .withoutEscapingSlashes
                let body = try encoder.encode(ExecBody(command: command, env: env))
                #expect(body.count < 1 << 20)
                req.headers.contentType = .json
                req.body = ByteBuffer(data: body)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("encode to"))
            }
            #expect(try await VMExecSessionLimits.list(vmID: vm.requireID(), on: app.db).isEmpty)
            #expect(try await self.auditEvents(ofType: route.domainRequestEvent, on: app).isEmpty)
        }
    }

    @Test("Fleet confirmation skips unauthorized VMs, binds targets, and is repeatable")
    func fleetConfirmationContract() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "fleet-vm", project: project)
            var preview: VMFleetRunResponse?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    VMFleetPrepareRequest(selector: "project=\(project.id!)", command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                preview = try res.content.decode(VMFleetRunResponse.self)
                #expect(preview?.entries.first?.state == "skipped")
                #expect(preview?.entries.first?.vmID == vm.id)
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)
            let id = try #require(preview?.id)
            try await app.test(.POST, "/api/vm-fleet-runs/\(id)/confirm") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetConfirmRequest(vmIDs: [UUID()]))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            for _ in 0..<2 {
                try await app.test(.POST, "/api/vm-fleet-runs/\(id)/confirm") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(VMFleetConfirmRequest(vmIDs: [vm.id!]))
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                    let fleet = try res.content.decode(VMFleetRunResponse.self)
                    #expect(fleet.complete)
                    #expect(fleet.operations.isEmpty)
                }
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)
            let otherToken = try await user.generateAPIKey(on: app.db)
            try await app.test(.GET, "/api/vm-fleet-runs/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: otherToken)
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("Fleet rechecks authorization after preview and never widens a saved list")
    func fleetRevocationAndFrozenList() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "fleet-original", project: project)
            var id: UUID?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    VMFleetPrepareRequest(selector: "project=\(project.id!)", command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let preview = try res.content.decode(VMFleetRunResponse.self)
                #expect(preview.entries.first?.state == "ready")
                id = preview.id
            }
            _ = try await TestDataBuilder(db: app.db).createVM(name: "fleet-added-later", project: project)
            user.isSystemAdmin = false
            try await user.save(on: app.db)
            try await app.test(.POST, "/api/vm-fleet-runs/\(id!)/confirm") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetConfirmRequest(vmIDs: [vm.id!]))
            } afterResponse: { res in
                #expect(res.status == .accepted)
                let fleet = try res.content.decode(VMFleetRunResponse.self)
                #expect(fleet.entries.count == 1)
                #expect(fleet.entries.first?.state == "skipped")
                #expect(fleet.operations.isEmpty)
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)
        }
    }

    @Test("Fleet tag resolution, eligibility failures and repeated confirmation collect one child")
    func fleetEligiblePartialRun() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let builder = TestDataBuilder(db: app.db)
            let vm = try await builder.createVM(name: "fleet-running", project: project)
            vm.annotations = ["role": "worker"]
            vm.environment = "production"
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(app: app, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)
            let stopped = try await builder.createVM(name: "fleet-stopped", project: project)
            stopped.annotations = ["role": "worker"]
            stopped.environment = "production"
            try await stopped.save(on: app.db)
            _ = try await builder.createVM(name: "fleet-unmatched", project: project)
            var preview: VMFleetRunResponse?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    VMFleetPrepareRequest(
                        selector: "project=\(project.id!),environment=production,tag:role=worker",
                        command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                preview = try res.content.decode(VMFleetRunResponse.self)
                #expect(preview?.entries.count == 2)
            }
            let fleet = try #require(preview)
            var operationIDs: [UUID] = []
            for _ in 0..<2 {
                try await app.test(.POST, "/api/vm-fleet-runs/\(fleet.id)/confirm") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(VMFleetConfirmRequest(vmIDs: fleet.entries.map(\.vmID)))
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                    let result = try res.content.decode(VMFleetRunResponse.self)
                    #expect(result.entries.filter { $0.state == "skipped" }.count == 1)
                    #expect(result.operations.count == 1)
                    #expect(result.operations.first?.status == .failed)
                    operationIDs.append(try #require(result.operations.first?.id))
                }
            }
            #expect(operationIDs[0] == operationIDs[1])
            let executions = try await VMCommandExecution.query(on: app.db).all()
            #expect(executions.map(\.projectID) == [project.id])
        }
    }

    @Test("VMs that the caller can't read don't count toward a fleet run's limit")
    func fleetLimitIgnoresHiddenVMs() async throws {
        try await withSandboxTestApp { app, _, project, _, _ in
            let builder = TestDataBuilder(db: app.db)
            let person = try await builder.createUser(username: "fleet-narrow", email: "fleet-narrow@example.com")
            let role = IAMRoleDefinition(
                id: UUID(), name: "project-reader", ownerType: .project, ownerID: try project.requireID(),
                cedarText: "", actions: ["project:read"], managed: false)
            let roleID = try role.requireID()
            role.cedarText = RoleDescriptor.canonicalPermitText(id: roleID, actions: ["project:read"])
            try await role.save(on: app.db)
            try await PolicySetVersionService.bump(reason: "test project reader role", on: app.db)
            await app.announcePolicySetChange()
            try await RoleBindingService.grant(
                principalType: .user, principalID: person.requireID(), roleID: roleID,
                nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: app.db)
            for index in 0...VMFleetRunController.maxTargets {
                _ = try await builder.createVM(name: "hidden-\(index)", project: project)
            }
            // Sorts behind the hidden ones, so it isn't on the first page.
            let vm = VM(
                name: "shared", description: "", image: "test-image", projectID: try project.requireID(),
                environment: "development", cpu: 1, memory: 1 << 30, disk: 1 << 30)
            vm.id = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")
            try await vm.create(on: app.db)
            let token = try await person.generateAPIKey(on: app.db)

            func prepare() async throws -> (HTTPStatus, String) {
                var result = (HTTPStatus.internalServerError, "")
                try await app.test(.POST, "/api/vm-fleet-runs") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        VMFleetPrepareRequest(selector: "project=\(project.requireID())", command: ["/usr/bin/id"]))
                } afterResponse: {
                    result = ($0.status, $0.body.string)
                }
                return result
            }
            let hidden = try await prepare()
            #expect(hidden.0 == .badRequest)
            #expect(hidden.1.contains("matched no visible VMs"))

            try await RoleBindingService.grant(
                principalType: .user, principalID: person.requireID(), role: .viewer,
                nodeType: .virtualMachine, nodeID: vm.requireID(), createdBy: nil, on: app.db)
            let shared = try await prepare()
            #expect(shared.0 == .ok, "\(shared.1)")
            let preview = try JSONDecoder().decode(Targets.self, from: Data(shared.1.utf8))
            #expect(preview.entries.map(\.vmID) == [vm.id])
        }
    }

    private struct Targets: Decodable {
        struct Entry: Decodable { let vmID: UUID }
        let entries: [Entry]
    }

    @Test("Expired fleet preview and inaccessible explicit IDs never create commands")
    func fleetExpiredAndOpaqueTargets() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let unknown = UUID()
            var preview: VMFleetRunResponse?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetPrepareRequest(selector: "ids=\(unknown)", command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                preview = try res.content.decode(VMFleetRunResponse.self)
                #expect(preview?.entries.first?.name == nil)
                #expect(preview?.entries.first?.reason == "VM is missing or inaccessible")
            }
            let fleet = try #require(try await VMFleetRun.find(preview!.id, on: app.db))
            fleet.deadline = Date.distantPast
            try await fleet.save(on: app.db)
            try await app.test(.POST, "/api/vm-fleet-runs/\(fleet.id!)/confirm") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetConfirmRequest(vmIDs: [unknown]))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    VMFleetPrepareRequest(selector: "project=\(project.id!),bad=true", command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)
        }
    }

    @Test("Opposite cross-project fleet lock inputs serialize without double charging")
    func crossProjectFleetBudgetsHaveStableLockOrder() async throws {
        try await withSandboxTestApp { app, _, project, _, _ in
            let organizationID = try #require(project.$organization.id)
            let organization = try #require(try await Organization.find(organizationID, on: app.db))
            let other = try await TestDataBuilder(db: app.db).createProject(
                name: "other-fleet-project", description: "Cross-project fleet lock fixture", organization: organization
            )
            let firstID = try project.requireID()
            let secondID = try other.requireID()
            let firstVM = try await TestDataBuilder(db: app.db).createVM(name: "first-fleet-vm", project: project)
            let secondVM = try await TestDataBuilder(db: app.db).createVM(name: "second-fleet-vm", project: other)
            let firstVMID = try firstVM.requireID()
            let secondVMID = try secondVM.requireID()
            async let forward: Void = app.db.transaction { db in
                try await VMExecSessionLimits.lockProjectBudgets(projectIDs: [firstID, secondID], on: db)
                try await VMExecSessionLimits.admitRun(projectID: firstID, vmID: firstVMID, on: db)
                try await VMExecSessionLimits.admitRun(projectID: secondID, vmID: secondVMID, on: db)
            }
            async let reverse: Void = app.db.transaction { db in
                try await VMExecSessionLimits.lockProjectBudgets(projectIDs: [secondID, firstID], on: db)
                try await VMExecSessionLimits.admitRun(projectID: secondID, vmID: secondVMID, on: db)
                try await VMExecSessionLimits.admitRun(projectID: firstID, vmID: firstVMID, on: db)
            }
            _ = try await (forward, reverse)
            let sql = try #require(app.db as? any SQLDatabase)
            struct Count: Decodable { let count: Int }
            let counts = try await sql.raw("SELECT cardinality(accepted_at) AS count FROM vm_run_rate_limits")
                .all(decoding: Count.self)
            #expect(counts.count == 2)
            #expect(counts.allSatisfy { $0.count == 2 })
        }
    }

    @Test("Fleet acceptance shares VM and project limits without charging refused or repeated children")
    func fleetSharesAdmissionLimits() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let builder = TestDataBuilder(db: app.db)
            let busy = try await builder.createVM(name: "fleet-full", project: project)
            let available = try await builder.createVM(name: "fleet-one-slot", project: project)
            for (index, vm) in [busy, available].enumerated() {
                vm.guestAgentEnabled = true
                _ = try await self.registerAgent(
                    app: app, vm: vm, named: "fleet-limits-\(index)", supportsVMGuestExec: true)
                vm.setStatus(.running)
                try await vm.save(on: app.db)
            }
            let projectID = try project.requireID()
            let availableID = try available.requireID()
            for _ in 0..<(GuestExecLimits.runsPerProjectPerMinute - 2) {
                try await app.db.transaction { db in
                    try await VMExecSessionLimits.admitRun(projectID: projectID, vmID: availableID, on: db)
                }
            }
            for vm in [busy, available] {
                let slots = vm.id == busy.id ? GuestExecLimits.maxSessionsPerVM : GuestExecLimits.maxSessionsPerVM - 1
                for _ in 0..<slots {
                    try await VMExecSessionLimits.reserve(
                        id: UUID(), vmID: vm.requireID(), caller: .user(user.requireID()), username: user.username,
                        on: app.db)
                }
            }
            var fleetID: UUID?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    VMFleetPrepareRequest(selector: "ids=\(busy.id!);\(availableID)", command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                fleetID = try res.content.decode(VMFleetRunResponse.self).id
            }
            let id = try #require(fleetID)
            for _ in 0..<2 {
                try await app.test(.POST, "/api/vm-fleet-runs/\(id)/confirm") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(VMFleetConfirmRequest(vmIDs: [busy.id!, availableID]))
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                    let result = try res.content.decode(VMFleetRunResponse.self)
                    #expect(result.entries.first { $0.vmID == busy.id }?.state == "skipped")
                    #expect(result.entries.first { $0.vmID == busy.id }?.reason?.contains("concurrent") == true)
                    #expect(result.operations.count == 1)
                    #expect(result.operations.first?.error?.contains("Could not dispatch fleet command") == true)
                }
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 1)
            let sql = try #require(app.db as? any SQLDatabase)
            struct RateCount: Decodable { let count: Int }
            let rate = try #require(
                try await sql.raw(
                    "SELECT cardinality(accepted_at) AS count FROM vm_run_rate_limits WHERE project_id = \(bind: projectID)"
                )
                .first(decoding: RateCount.self))
            #expect(rate.count == GuestExecLimits.runsPerProjectPerMinute - 1)
            for expected in [HTTPResponseStatus.accepted, .tooManyRequests] {
                try await app.test(.POST, "/api/vms/\(availableID)/actions/run") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(ExecBody(command: ["/usr/bin/id"]))
                } afterResponse: { res in
                    #expect(res.status == expected)
                }
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 2)
        }
    }

    // MARK: - POST /api/vms/:id/actions/run

    @Test("Fleet confirmations reject empty and oversized lists before mutation, including repeated confirmations")
    func fleetConfirmationBounds() async throws {
        try await withSandboxTestApp { app, _, _, _, token in
            let unknown = UUID()
            var preview: VMFleetRunResponse?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetPrepareRequest(selector: "ids=\(unknown)", command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                preview = try res.content.decode(VMFleetRunResponse.self)
            }
            let id = try #require(preview?.id)
            for ids in [[], Array(repeating: unknown, count: VMFleetRunController.maxTargets + 1)] {
                try await app.test(.POST, "/api/vm-fleet-runs/\(id)/confirm") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(VMFleetConfirmRequest(vmIDs: ids))
                } afterResponse: { res in
                    #expect(res.status == .badRequest)
                }
            }
            #expect(try await VMFleetRun.find(id, on: app.db)?.confirmed == false)
            for _ in 0..<2 {
                try await app.test(.POST, "/api/vm-fleet-runs/\(id)/confirm") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(VMFleetConfirmRequest(vmIDs: [unknown]))
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                }
            }
            try await app.test(.POST, "/api/vm-fleet-runs/\(id)/confirm") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetConfirmRequest(vmIDs: Array(repeating: unknown, count: 101)))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
            #expect(try await VMFleetRun.find(id, on: app.db)?.confirmed == true)
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)
        }
    }

    @Test("A fleet confirmation accepts the documented maximum of 100 IDs")
    func fleetConfirmationMaximumAccepted() async throws {
        try await withSandboxTestApp { app, _, _, _, token in
            let ids = (0..<VMFleetRunController.maxTargets).map { _ in UUID() }
            var preview: VMFleetRunResponse?
            try await app.test(.POST, "/api/vm-fleet-runs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    VMFleetPrepareRequest(
                        selector: "ids=" + ids.map(\.uuidString).joined(separator: ";"), command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                preview = try res.content.decode(VMFleetRunResponse.self)
                #expect(preview?.entries.count == VMFleetRunController.maxTargets)
            }
            try await app.test(.POST, "/api/vm-fleet-runs/\(try #require(preview?.id))/confirm") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(VMFleetConfirmRequest(vmIDs: ids))
            } afterResponse: { res in
                #expect(res.status == .accepted)
                let result = try res.content.decode(VMFleetRunResponse.self)
                #expect(result.complete)
                #expect(result.entries.count == VMFleetRunController.maxTargets)
                #expect(result.operations.isEmpty)
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)
        }
    }

    @Test("VM command run is denied without the separate vm:runCommand grant")
    func vmRunDeniedWithoutPermission() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "run-vm", project: project)
            let path = "/api/vms/\(vm.id!.uuidString.lowercased())/actions/run"
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(ExecBody(command: ["/usr/bin/id"]))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await VMCommandExecution.query(on: app.db).count() == 0)

            let apiRequests = try await self.auditEvents(ofType: "api.request", on: app)
            #expect(apiRequests.count == 1)
            let apiRequest = try #require(apiRequests.first)
            #expect(apiRequest.path == path)
            #expect(apiRequest.status == 403)
            #expect(apiRequest.resourceType == "vms")
            #expect(apiRequest.resourceID == vm.id?.uuidString)
            #expect(apiRequest.action == "actions/run")
            #expect(
                try await self.auditEvents(ofType: "vm.command.requested", on: app).isEmpty)
        }
    }

    @Test("VM command run returns a pollable failed operation when socket delivery fails")
    func vmRunReturnsPollableOperation() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "run-vm", project: project)
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(app: app, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            let environmentSentinel = "STR84_ENVIRONMENT_MUST_NOT_BE_AUDITED"
            let workingDirectorySentinel = "/STR84/WORKING_DIRECTORY_MUST_NOT_BE_AUDITED"
            var accepted: OperationResponse?
            try await app.test(.POST, "/api/vms/\(vm.id!)/actions/run") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    ExecBody(
                        command: ["/usr/bin/id"],
                        env: ["STR84_SECRET": environmentSentinel],
                        workingDir: workingDirectorySentinel))
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(OperationResponse.self)
                #expect(accepted?.kind == .run)
                #expect(accepted?.status == .failed)
                #expect(accepted?.result?.exitCode == nil)
            }

            let operationID = try #require(accepted?.id)
            let payload = try #require(try await VMCommandPayload.find(operationID, on: app.db))
            #expect(payload.command == ["/usr/bin/id"])

            let requested = try #require(
                try await self.auditEvents(ofType: "vm.command.requested", on: app).first)
            #expect(requested.resourceType == "vms")
            #expect(requested.resourceID == vm.id?.uuidString)
            #expect(requested.userID == user.id)
            #expect(requested.metadata?["correlationID"] == operationID.uuidString)
            #expect(requested.metadata?["argv"] == "[\"/usr/bin/id\"]")
            #expect(requested.metadata?["outcome"] == "accepted")
            #expect(!requested.metadata!.values.contains(environmentSentinel))
            #expect(!requested.metadata!.values.contains(workingDirectorySentinel))

            let completed = try #require(
                try await self.auditEvents(ofType: "vm.command.completed", on: app).first)
            #expect(completed.metadata?["correlationID"] == operationID.uuidString)
            #expect(completed.metadata?["outcome"] == "failed")
            #expect(completed.metadata?["reason"]?.contains("Could not dispatch command") == true)
            #expect(!completed.metadata!.values.contains(environmentSentinel))
            #expect(!completed.metadata!.values.contains(workingDirectorySentinel))

            try await app.test(.GET, "/api/operations/\(operationID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let operation = try res.content.decode(OperationResponse.self)
                #expect(operation.id == operationID)
                #expect(operation.status == .failed)
                #expect(operation.error?.contains("Could not dispatch command") == true)
            }
        }
    }

    @Test("A repeated Idempotency-Key runs a VM command once and never stores its output with the key")
    func vmRunReplay() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "run-vm", project: project)
            vm.guestAgentEnabled = true
            _ = try await self.registerAgent(app: app, vm: vm, supportsVMGuestExec: true)
            vm.setStatus(.running)
            try await vm.save(on: app.db)

            func run(_ command: String) async throws -> (HTTPStatus, OperationResponse?) {
                var result: (HTTPStatus, OperationResponse?) = (.internalServerError, nil)
                try await app.test(.POST, "/api/vms/\(vm.id!)/actions/run") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    req.headers.replaceOrAdd(name: "Idempotency-Key", value: "run-once")
                    try req.content.encode(ExecBody(command: [command]))
                } afterResponse: { res in
                    result = (res.status, try? res.content.decode(OperationResponse.self))
                }
                return result
            }

            let first = try await run("/usr/bin/id")
            #expect(first.0 == .accepted)
            let id = try #require(first.1?.id)

            // The command has finished with output by the time the client retries.
            let execution = try #require(try await VMCommandExecution.find(id, on: app.db))
            execution.status = .succeeded
            execution.error = nil
            try await execution.save(on: app.db)
            let payload = try #require(try await VMCommandPayload.find(id, on: app.db))
            payload.stdout = Data("SECRET_OUTPUT".utf8)
            payload.stderr = Data()
            payload.exitCode = 0
            payload.truncated = false
            try await payload.save(on: app.db)

            let retry = try await run("/usr/bin/id")
            #expect(retry.0 == .accepted)
            #expect(retry.1?.id == id)
            #expect(retry.1?.status == .succeeded)
            #expect(retry.1?.result?.stdout == "SECRET_OUTPUT")
            #expect(try await VMCommandExecution.query(on: app.db).count() == 1)
            #expect(try await self.auditEvents(ofType: "vm.command.requested", on: app).count == 1)

            #expect(try await run("/usr/bin/whoami").0 == .unprocessableEntity)
            #expect(try await VMCommandExecution.query(on: app.db).count() == 1)

            let claim = try #require(try await IdempotencyKey.query(on: app.db).first())
            let stored = String(decoding: try #require(claim.responseBody), as: UTF8.self)
            #expect(stored.contains(id.uuidString))
            #expect(!stored.contains("SECRET_OUTPUT"))

            // Without its own record, the command answers as it was accepted.
            try await execution.delete(on: app.db)
            let later = try await run("/usr/bin/id")
            #expect(later.0 == .accepted)
            #expect(later.1?.id == id)
            #expect(later.1?.result == nil)
        }
    }

    // MARK: - Session manager lifecycle

    private func mintPendingSession(
        _ manager: GuestExecSessionManager,
        sessionId: String = UUID().uuidString,
        resourceKind: GuestResourceKind = .sandbox,
        resourceId: String = UUID().uuidString,
        ownerID: UUID = UUID(),
        auditContext: GuestExecutionAuditContext? = nil,
        now: Date = Date()
    ) -> GuestExecSessionManager.PendingExecSession {
        manager.createPendingSession(
            sessionId: sessionId,
            resourceKind: resourceKind,
            resourceId: resourceId,
            agentKey: agentKey("exec-agent"),
            ownerID: ownerID,
            command: ["/bin/sh", "-c", "echo hi"],
            env: ["FOO": "bar"],
            workingDir: "/app",
            tty: true,
            rows: 24,
            cols: 80,
            auditContext: auditContext,
            now: now
        )
    }

    private func vmAuditContext(
        vmID: UUID,
        sessionId: String,
        userID: UUID = UUID()
    ) -> GuestExecutionAuditContext {
        GuestExecutionAuditContext(
            resourceID: vmID,
            organizationID: UUID(),
            userID: userID,
            username: "exec-auditor",
            apiKeyID: UUID(),
            sourceIP: "192.0.2.84",
            adminBypass: false,
            correlationID: sessionId,
            argv: ["/bin/sh", "-c", "echo hi"])
    }

    private func auditEvents(
        ofType type: String,
        on app: Application
    ) async throws -> [AuditEvent] {
        await app.audit.flush()
        return try await AuditEvent.query(on: app.db)
            .filter(\.$eventType == type)
            .sort(\.$createdAt)
            .all()
    }

    @Test("A pending session carries the exec request and a 60s expiry")
    func pendingSessionShape() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let now = Date()
            let session = self.mintPendingSession(manager, now: now)

            #expect(session.command == ["/bin/sh", "-c", "echo hi"])
            #expect(session.tty == true)
            #expect(session.rows == 24)
            #expect(session.cols == 80)
            let expectedExpiry = now.addingTimeInterval(GuestExecSessionManager.pendingSessionTTL)
            #expect(session.expiresAt == expectedExpiry)
            let exists = manager.hasPendingSession(sessionId: session.sessionId, now: now)
            #expect(exists == true)
        }
    }

    @Test("Pending sessions expire after the TTL and are swept on access")
    func pendingSessionExpires() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let now = Date()
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId),
                now: now)
            let later = now.addingTimeInterval(GuestExecSessionManager.pendingSessionTTL + 1)

            // Attaching after the TTL reports expiry...
            do {
                _ = try manager.attachSession(
                    sessionId: session.sessionId,
                    resourceKind: session.resourceKind,
                    resourceId: session.resourceId,
                    ownerID: session.ownerID,
                    websocket: nil,
                    now: later
                )
                Issue.record("Expected sessionExpired to be thrown")
            } catch let error as GuestExecSessionError {
                #expect(error == .sessionExpired(session.sessionId))
            }

            // ...and the entry is gone afterwards.
            let stillThere = manager.hasPendingSession(sessionId: session.sessionId, now: later)
            #expect(stillThere == false)
            #expect(try await self.auditEvents(ofType: "vm.exec.started", on: app).isEmpty)
            #expect(try await self.auditEvents(ofType: "vm.exec.ended", on: app).isEmpty)
        }
    }

    @Test("Attach validates the resource kind, resource id, and user the session was minted for")
    func attachValidatesResourceAndUser() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let session = self.mintPendingSession(manager)

            do {
                _ = try manager.attachSession(
                    sessionId: session.sessionId,
                    resourceKind: session.resourceKind,
                    resourceId: UUID().uuidString,
                    ownerID: session.ownerID,
                    websocket: nil
                )
                Issue.record("Expected sessionMismatch for a foreign sandbox")
            } catch let error as GuestExecSessionError {
                #expect(error == .sessionMismatch(session.sessionId))
            }

            do {
                _ = try manager.attachSession(
                    sessionId: session.sessionId,
                    resourceKind: .virtualMachine,
                    resourceId: session.resourceId,
                    ownerID: session.ownerID,
                    websocket: nil
                )
                Issue.record("Expected sessionMismatch for a different resource kind")
            } catch let error as GuestExecSessionError {
                #expect(error == .sessionMismatch(session.sessionId))
            }

            do {
                _ = try manager.attachSession(
                    sessionId: session.sessionId,
                    resourceKind: session.resourceKind,
                    resourceId: session.resourceId,
                    ownerID: UUID(),
                    websocket: nil
                )
                Issue.record("Expected sessionMismatch for a foreign user")
            } catch let error as GuestExecSessionError {
                #expect(error == .sessionMismatch(session.sessionId))
            }

            // A failed attach must not consume the pending session.
            let stillPending = manager.hasPendingSession(sessionId: session.sessionId)
            #expect(stillPending == true)
        }
    }

    @Test("Attach of an unknown session throws sessionNotFound")
    func attachUnknownSession() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let bogus = UUID().uuidString

            do {
                _ = try manager.attachSession(
                    sessionId: bogus,
                    resourceKind: .sandbox,
                    resourceId: UUID().uuidString,
                    ownerID: UUID(),
                    websocket: nil
                )
                Issue.record("Expected sessionNotFound")
            } catch let error as GuestExecSessionError {
                #expect(error == .sessionNotFound(bogus))
            }
        }
    }

    @Test("Attach consumes the pending session; a second attach is rejected")
    func duplicateAttachRejected() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let session = self.mintPendingSession(manager)

            let attached = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil
            )
            #expect(attached.command == session.command)
            let pendingAfterAttach = manager.hasPendingSession(sessionId: session.sessionId)
            #expect(pendingAfterAttach == false)
            let info = manager.getSession(sessionId: session.sessionId)
            #expect(info?.resourceKind == session.resourceKind)
            #expect(info?.resourceId == session.resourceId)
            #expect(info?.agentKey == agentKey("exec-agent"))

            do {
                _ = try manager.attachSession(
                    sessionId: session.sessionId,
                    resourceKind: session.resourceKind,
                    resourceId: session.resourceId,
                    ownerID: session.ownerID,
                    websocket: nil
                )
                Issue.record("Expected alreadyAttached")
            } catch let error as GuestExecSessionError {
                #expect(error == .alreadyAttached(session.sessionId))
            }

            await manager.endSession(
                sessionId: session.sessionId,
                outcome: .terminated,
                reason: "test cleanup")
            #expect(manager.getSession(sessionId: session.sessionId) == nil)
        }
    }

    @Test("Only the first owning-agent start is audited")
    func firstOwningAgentStartIsAuditedOnce() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId))
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil)

            try await manager.agentStarted(session.sessionId, from: agentKey("impostor"))
            #expect(try await self.auditEvents(ofType: "vm.exec.started", on: app).isEmpty)

            try await manager.agentStarted(session.sessionId, from: agentKey("exec-agent"))
            try await manager.agentStarted(session.sessionId, from: agentKey("exec-agent"))

            let events = try await self.auditEvents(ofType: "vm.exec.started", on: app)
            #expect(events.count == 1)
            #expect(events.first?.resourceType == "vms")
            #expect(events.first?.resourceID == vmID.uuidString)
            #expect(events.first?.metadata?["correlationID"] == sessionId)
            #expect(events.first?.metadata?["outcome"] == "started")
        }
    }

    @Test("Concurrent start and end transitions retain lifecycle timestamp order")
    func concurrentStartAndEndTimestampsAreOrdered() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId))
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil)

            // Give both concurrent transitions the same observed wall-clock
            // value. The terminal claim waits only for the locked start state,
            // not its asynchronous audit enqueue, reproducing the ordering
            // race while making the expected one-microsecond floor exact.
            let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await manager.agentStarted(
                        session.sessionId, from: agentKey("exec-agent"),
                        at: observedAt)
                }
                group.addTask {
                    while manager.getSession(sessionId: session.sessionId)?
                        .agentConfirmedStartedAt == nil
                    {
                        await Task.yield()
                    }
                    try await manager.agentExited(
                        session.sessionId, from: agentKey("exec-agent"),
                        exitCode: 0,
                        at: observedAt)
                }
                try await group.waitForAll()
            }

            let started = try #require(
                try await self.auditEvents(ofType: "vm.exec.started", on: app).first)
            let ended = try #require(
                try await self.auditEvents(ofType: "vm.exec.ended", on: app).first)
            let startedAt = try #require(started.createdAt)
            let endedAt = try #require(ended.createdAt)
            #expect(started.metadata?["correlationID"] == sessionId)
            #expect(ended.metadata?["correlationID"] == sessionId)
            #expect(startedAt == observedAt)
            #expect(endedAt > startedAt)
        }
    }

    @Test("Terminal agent events only tear down sessions owned by the reporting agent")
    func terminalEventsRequireOwningAgent() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId))
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil
            )

            // A spoofed exit from a different agent must not remove the session.
            try await manager.agentExited(
                session.sessionId, from: agentKey("impostor"),
                exitCode: 0)
            #expect(manager.getSession(sessionId: session.sessionId) != nil)

            // The owning agent's exit does.
            try await manager.agentExited(
                session.sessionId, from: agentKey("exec-agent"),
                exitCode: 17)
            #expect(manager.getSession(sessionId: session.sessionId) == nil)

            // A duplicate terminal frame arrives after the atomic removal and
            // cannot append a second end fact.
            try await manager.agentExited(
                session.sessionId, from: agentKey("exec-agent"),
                exitCode: 17)

            let events = try await self.auditEvents(ofType: "vm.exec.ended", on: app)
            #expect(events.count == 1)
            #expect(events.first?.resourceID == vmID.uuidString)
            #expect(events.first?.metadata?["correlationID"] == sessionId)
            #expect(events.first?.metadata?["outcome"] == "exited")
            #expect(events.first?.metadata?["exitCode"] == "17")
        }
    }

    @Test("Agent closure is refused before start and disconnected after start")
    func agentClosureUsesConfirmedStartPhase() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()

            let refusedSessionId = UUID().uuidString
            let refused = self.mintPendingSession(
                manager,
                sessionId: refusedSessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: refusedSessionId))
            _ = try manager.attachSession(
                sessionId: refused.sessionId,
                resourceKind: refused.resourceKind,
                resourceId: refused.resourceId,
                ownerID: refused.ownerID,
                websocket: nil)

            let disconnectedSessionId = UUID().uuidString
            let disconnected = self.mintPendingSession(
                manager,
                sessionId: disconnectedSessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: disconnectedSessionId))
            _ = try manager.attachSession(
                sessionId: disconnected.sessionId,
                resourceKind: disconnected.resourceKind,
                resourceId: disconnected.resourceId,
                ownerID: disconnected.ownerID,
                websocket: nil)
            try await manager.agentStarted(disconnected.sessionId, from: agentKey("exec-agent"))

            try await manager.agentClosed(
                refused.sessionId, from: agentKey("exec-agent"),
                reason: "guest refused the process")
            try await manager.agentClosed(
                disconnected.sessionId, from: agentKey("exec-agent"),
                reason: "guest channel closed")

            let events = try await self.auditEvents(ofType: "vm.exec.ended", on: app)
            let outcomes: [String: String] = Dictionary(
                uniqueKeysWithValues: events.compactMap { event in
                    guard let correlationID = event.metadata?["correlationID"],
                        let outcome = event.metadata?["outcome"]
                    else { return nil }
                    return (correlationID, outcome)
                })
            #expect(outcomes[refusedSessionId] == "refused")
            #expect(outcomes[disconnectedSessionId] == "disconnected")
        }
    }

    @Test("Browser termination and agent disconnect append one typed end fact each")
    func controlPlaneTerminalPathsAreAudited() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()

            let terminatedSessionId = UUID().uuidString
            let terminated = self.mintPendingSession(
                manager,
                sessionId: terminatedSessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: terminatedSessionId))
            _ = try manager.attachSession(
                sessionId: terminated.sessionId,
                resourceKind: terminated.resourceKind,
                resourceId: terminated.resourceId,
                ownerID: terminated.ownerID,
                websocket: nil)

            let disconnectedSessionId = UUID().uuidString
            let disconnected = self.mintPendingSession(
                manager,
                sessionId: disconnectedSessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: disconnectedSessionId))
            _ = try manager.attachSession(
                sessionId: disconnected.sessionId,
                resourceKind: disconnected.resourceKind,
                resourceId: disconnected.resourceId,
                ownerID: disconnected.ownerID,
                websocket: nil)

            await manager.endSession(
                sessionId: terminated.sessionId,
                outcome: .terminated,
                reason: "browser disconnected")
            await manager.closeAllSessions(
                forAgent: agentKey("exec-agent"), reason: "agent disconnected")

            let events = try await self.auditEvents(ofType: "vm.exec.ended", on: app)
            let outcomes: [String: String] = Dictionary(
                uniqueKeysWithValues: events.compactMap { event in
                    guard let correlationID = event.metadata?["correlationID"],
                        let outcome = event.metadata?["outcome"]
                    else { return nil }
                    return (correlationID, outcome)
                })
            #expect(outcomes[terminatedSessionId] == "terminated")
            #expect(outcomes[disconnectedSessionId] == "disconnected")
        }
    }

    @Test("Racing terminal paths append exactly one end fact")
    func racingTerminalPathsAreAuditedOnce() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId))
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil)

            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await manager.agentExited(
                        session.sessionId, from: agentKey("exec-agent"),
                        exitCode: 0)
                }
                group.addTask {
                    await manager.endSession(
                        sessionId: session.sessionId,
                        outcome: .terminated,
                        reason: "browser disconnected")
                }
                try await group.waitForAll()
            }

            let events = try await self.auditEvents(ofType: "vm.exec.ended", on: app)
            #expect(events.count == 1)
            #expect(events.first?.metadata?["correlationID"] == sessionId)
            #expect(["exited", "terminated"].contains(events.first?.metadata?["outcome"] ?? ""))
        }
    }

    @Test("A typed control-plane timeout appends one timed-out end fact")
    func typedTimeoutIsAuditedOnce() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId))
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil)

            await manager.endSession(
                sessionId: session.sessionId,
                outcome: .timedOut,
                reason: "typed exec timeout")
            await manager.endSession(
                sessionId: session.sessionId,
                outcome: .timedOut,
                reason: "duplicate timeout")

            let events = try await self.auditEvents(ofType: "vm.exec.ended", on: app)
            #expect(events.count == 1)
            #expect(events.first?.resourceType == "vms")
            #expect(events.first?.resourceID == vmID.uuidString)
            #expect(events.first?.metadata?["correlationID"] == sessionId)
            #expect(events.first?.metadata?["outcome"] == "timed_out")
            #expect(events.first?.metadata?["phase"] == "ended")
        }
    }

    @Test("Sandbox exec lifecycle does not emit VM audit events")
    func sandboxExecDoesNotEmitVMAuditEvents() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let session = self.mintPendingSession(manager)
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil)

            try await manager.agentStarted(session.sessionId, from: agentKey("exec-agent"))
            try await manager.agentExited(
                session.sessionId, from: agentKey("exec-agent"),
                exitCode: 0)

            #expect(try await self.auditEvents(ofType: "vm.exec.started", on: app).isEmpty)
            #expect(try await self.auditEvents(ofType: "vm.exec.ended", on: app).isEmpty)
        }
    }

    @Test("Audit persistence failure cannot interrupt an interactive exec lifecycle")
    func execAuditPersistenceFailureIsFailOpen() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let vmID = UUID()
            let sessionId = UUID().uuidString
            let session = self.mintPendingSession(
                manager,
                sessionId: sessionId,
                resourceKind: .virtualMachine,
                resourceId: vmID.uuidString,
                auditContext: self.vmAuditContext(vmID: vmID, sessionId: sessionId))
            _ = try manager.attachSession(
                sessionId: session.sessionId,
                resourceKind: session.resourceKind,
                resourceId: session.resourceId,
                ownerID: session.ownerID,
                websocket: nil)

            // Remove the backing table before the lifecycle facts are queued.
            // `flush` below forces the fail-open backend through the actual
            // persistence error rather than merely proving that queueing is
            // asynchronous.
            try await app.db.schema(AuditEvent.schema).delete()
            try await manager.agentStarted(session.sessionId, from: agentKey("exec-agent"))
            #expect(manager.getSession(sessionId: session.sessionId)?.agentConfirmedStarted == true)

            try await manager.agentExited(
                session.sessionId, from: agentKey("exec-agent"),
                exitCode: 0)
            #expect(manager.getSession(sessionId: session.sessionId) == nil)

            await app.audit.flush()
            #expect(manager.getSession(sessionId: session.sessionId) == nil)
        }
    }

    @Test("Agent disconnect tears down that agent's attached and pending sessions")
    func agentDisconnectClosesSessions() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager

            // One attached and one still-pending session for the
            // disconnecting agent...
            let attached = self.mintPendingSession(manager)
            _ = try manager.attachSession(
                sessionId: attached.sessionId,
                resourceKind: attached.resourceKind,
                resourceId: attached.resourceId,
                ownerID: attached.ownerID,
                websocket: nil
            )
            let pending = self.mintPendingSession(manager)

            // ...and an attached session on a different agent that must
            // survive the teardown.
            let otherSandboxId = UUID().uuidString
            let otherUserId = UUID()
            let other = manager.createPendingSession(
                resourceKind: .sandbox,
                resourceId: otherSandboxId,
                agentKey: agentKey("other-agent"),
                ownerID: otherUserId,
                command: ["/bin/sh"],
                env: nil,
                workingDir: nil,
                tty: false,
                rows: nil,
                cols: nil
            )
            _ = try manager.attachSession(
                sessionId: other.sessionId,
                resourceKind: other.resourceKind,
                resourceId: other.resourceId,
                ownerID: otherUserId,
                websocket: nil
            )

            await manager.closeAllSessions(
                forAgent: agentKey("exec-agent"), reason: "agent disconnected")

            #expect(manager.getSession(sessionId: attached.sessionId) == nil)
            let pendingSurvives = manager.hasPendingSession(sessionId: pending.sessionId)
            #expect(pendingSurvives == false)

            // The other agent's session is untouched.
            #expect(manager.getSession(sessionId: other.sessionId) != nil)
        }
    }

    @Test("Input routing for an unattached session throws sessionNotFound")
    func inputRequiresAttachedSession() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let bogus = UUID().uuidString

            do {
                try await manager.routeInput(sessionId: bogus, data: Data([0x6C, 0x73]))
                Issue.record("Expected sessionNotFound")
            } catch let error as GuestExecSessionError {
                #expect(error == .sessionNotFound(bogus))
            }
        }
    }

    // MARK: - Agent ownership (anti-spoofing for sandbox_log)

    @Test("sandboxIsOwnedByAgent accepts the owning agent and rejects others")
    func sandboxOwnershipCheck() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            _ = try await self.registerAgent(app: app, sandbox: sandbox, named: "owner-agent")
            _ = try await self.registerAgent(app: app, named: "other-agent")

            let sandboxId = sandbox.id!.uuidString
            let owned = await app.agentService.sandboxIsOwnedByAgent(
                sandboxId: sandboxId, agentKey: agentKey("owner-agent"))
            #expect(owned == true)

            let foreign = await app.agentService.sandboxIsOwnedByAgent(
                sandboxId: sandboxId, agentKey: agentKey("other-agent"))
            #expect(foreign == false)

            let unknown = await app.agentService.sandboxIsOwnedByAgent(
                sandboxId: UUID().uuidString, agentKey: agentKey("owner-agent"))
            #expect(unknown == false)
        }
    }

    // MARK: - Sandbox logs endpoint

    @Test("GET /api/sandboxes/:id/logs returns [] when Loki is not configured")
    func logsEmptyWithoutLoki() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!)/logs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let entries = try res.content.decode([LogEntry].self)
                #expect(entries.isEmpty)
            }
        }
    }

    @Test("GET /api/sandboxes/:id/logs is denied (403) when no binding grants read")
    func logsDeniedWithoutPermission() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let outsider = try await TestDataBuilder(db: app.db).createUser(
                username: "logs-outsider", email: "logs-outsider@example.com")
            let outsiderToken = try await outsider.generateAPIKey(on: app.db)

            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!)/logs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: outsiderToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test("GET /api/sandboxes/:id/logs rejects an invalid sandbox id")
    func logsRejectsInvalidId() async throws {
        try await withSandboxTestApp { app, _, _, _, token in
            try await app.test(.GET, "/api/sandboxes/not-a-uuid/logs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }
    @Test("Repeated revocation releases interactive leases without an agent row and preserves recorded commands")
    func agentDisconnectReleasesAllVMLeases() async throws {
        try await withSandboxTestApp { app, user, project, _, _ in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "disconnect-vm", project: project)
            let vmID = try vm.requireID()
            let userID = try user.requireID()
            let manager = app.guestExecSessionManager
            let key = agentKey("missing-revoked-agent")
            let identity = try #require(AgentIdentity(key: key))
            let recorded = VMCommandExecution(
                vmID: vmID, actor: .user(userID), agentKey: key, deadline: Date().addingTimeInterval(300))
            try await recorded.create(command: ["true"], on: app.db)
            let recordedID = try recorded.requireID()
            let originalDeadline = try #require(try await VMCommandExecution.find(recordedID, on: app.db)).deadline
            var ids: [UUID] = []
            for index in 0..<GuestExecLimits.maxSessionsPerVM - 1 {
                let id = UUID()
                ids.append(id)
                try await VMExecSessionLimits.reserve(
                    id: id, vmID: vmID, caller: .user(userID), username: user.username, on: app.db)
                let pending = manager.createPendingSession(
                    sessionId: id.uuidString, resourceKind: .virtualMachine, resourceId: vmID.uuidString,
                    agentKey: key, ownerID: userID, command: ["/bin/sh"], env: nil,
                    workingDir: nil, tty: false, rows: nil, cols: nil)
                if index.isMultiple(of: 2) {
                    _ = try manager.attachSession(
                        sessionId: pending.sessionId, resourceKind: pending.resourceKind,
                        resourceId: pending.resourceId, ownerID: pending.ownerID, websocket: nil)
                    try await VMExecSessionLimits.attach(id: id, on: app.db)
                }
            }
            #expect(try await Agent.query(on: app.db).count() == 0)
            await #expect(throws: Abort.self) {
                try await VMExecSessionLimits.reserve(
                    id: UUID(), vmID: vmID, caller: .user(userID), username: user.username, on: app.db)
            }
            for _ in 0..<2 {
                #expect(await app.agentService.forceUnregisterAgent(identity) == .unconfirmed)
            }
            for id in ids {
                #expect(!manager.hasPendingSession(sessionId: id.uuidString))
                #expect(manager.getSession(sessionId: id.uuidString) == nil)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            struct Count: Decodable { let count: Int }
            let remaining = try #require(
                try await sql.raw("SELECT count(*)::int AS count FROM vm_exec_sessions WHERE vm_id = \(bind: vmID)")
                    .first(decoding: Count.self))
            #expect(remaining.count == 0)
            let storedCommand = try #require(try await VMCommandExecution.find(recordedID, on: app.db))
            #expect(storedCommand.status == .pending)
            #expect(storedCommand.deadline == originalDeadline)
            try await VMExecSessionLimits.reserve(
                id: UUID(), vmID: vmID, caller: .user(userID), username: user.username, on: app.db)
        }
    }

    @Test("Shared VM admission includes pending interactive and recorded sessions and releases expired slots")
    func sharedSessionCap() async throws {
        try await withSandboxTestApp { app, user, project, _, _ in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "limited-vm", project: project)
            let vmID = try vm.requireID()
            let sql = try #require(app.db as? any SQLDatabase)
            let run = VMCommandExecution(
                vmID: vmID, actor: try .user(user.requireID()), agentKey: "test",
                deadline: Date().addingTimeInterval(300))
            try await run.create(command: ["true"], on: app.db)
            var ids: [UUID] = []
            for _ in 0..<GuestExecLimits.maxSessionsPerVM - 1 {
                let id = UUID()
                try await VMExecSessionLimits.reserve(
                    id: id, vmID: vmID, caller: .user(user.requireID()), username: user.username, on: app.db)
                ids.append(id)
            }
            await #expect(throws: Abort.self) {
                try await VMExecSessionLimits.reserve(
                    id: UUID(), vmID: vmID, caller: .user(user.requireID()), username: nil, on: app.db)
            }
            #expect(try await VMExecSessionLimits.list(vmID: vmID, on: app.db).isEmpty)
            try await VMExecSessionLimits.attach(id: ids[0], on: app.db)
            #expect(try await VMExecSessionLimits.list(vmID: vmID, on: app.db).count == 1)
            try await sql.raw(
                "UPDATE vm_exec_sessions SET expires_at = clock_timestamp() - interval '1 second' WHERE id = \(bind: ids[1])"
            ).run()
            #expect(
                try await VMExecSessionLimits.renew(
                    [.init(id: ids[1], vmID: vmID, ownerID: user.requireID(), lastActivity: Date())], on: sql
                ).isEmpty)
            try await VMExecSessionLimits.reserve(
                id: UUID(), vmID: vmID, caller: .user(user.requireID()), username: nil, on: app.db)
            try await VMExecSessionLimits.remove(id: ids[0], on: app.db)
            try await VMExecSessionLimits.reserve(
                id: UUID(), vmID: vmID, caller: .user(user.requireID()), username: nil, on: app.db)
        }
    }

    @Test("Concurrent replicas cannot reserve beyond the per-VM cap")
    func concurrentAdmission() async throws {
        try await withSandboxTestApp { app, user, project, _, _ in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "concurrent-vm", project: project)
            let vmID = try vm.requireID()
            let userID = try user.requireID()
            let admitted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for _ in 0..<12 {
                    group.addTask {
                        do {
                            try await VMExecSessionLimits.reserve(
                                id: UUID(), vmID: vmID, caller: .user(userID), username: nil, on: app.db)
                            return true
                        } catch { return false }
                    }
                }
                var count = 0
                for await accepted in group where accepted { count += 1 }
                return count
            }
            #expect(admitted == GuestExecLimits.maxSessionsPerVM)
        }
    }

    @Test("Project rolling rate is shared across VMs, expires, and rolls back refused acceptance")
    func projectRunRate() async throws {
        try await withSandboxTestApp { app, _, project, _, _ in
            let builder = TestDataBuilder(db: app.db)
            let first = try await builder.createVM(name: "rate-a", project: project)
            let second = try await builder.createVM(name: "rate-b", project: project)
            let sql = try #require(app.db as? any SQLDatabase)
            for index in 0..<GuestExecLimits.runsPerProjectPerMinute {
                try await app.db.transaction { db in
                    try await VMExecSessionLimits.admitRun(
                        projectID: project.requireID(),
                        vmID: index.isMultiple(of: 2) ? first.requireID() : second.requireID(), on: db)
                }
            }
            await #expect(throws: Abort.self) {
                try await app.db.transaction { db in
                    try await VMExecSessionLimits.admitRun(
                        projectID: project.requireID(), vmID: first.requireID(), on: db)
                }
            }
            try await sql.raw(
                "UPDATE vm_run_rate_limits SET accepted_at = ARRAY[clock_timestamp() - interval '61 seconds'] WHERE project_id = \(bind: project.requireID())"
            ).run()
            try await app.db.transaction { db in
                try await VMExecSessionLimits.admitRun(projectID: project.requireID(), vmID: first.requireID(), on: db)
            }
            struct Count: Decodable { let count: Int }
            let count = try await sql.raw(
                "SELECT cardinality(accepted_at) AS count FROM vm_run_rate_limits WHERE project_id = \(bind: project.requireID())"
            ).first(decoding: Count.self)
            #expect(count?.count == 1)
        }
    }

    @Test("Live session listing is readable, termination requires exec and cannot target another VM")
    func liveSessionAuthorizationAndTermination() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            let builder = TestDataBuilder(db: app.db)
            let vm = try await builder.createVM(name: "presence-vm", project: project)
            let other = try await builder.createVM(name: "other-presence-vm", project: project)
            let id = UUID()
            try await VMExecSessionLimits.reserve(
                id: id, vmID: vm.requireID(), caller: .user(user.requireID()), username: user.username, on: app.db)
            try await VMExecSessionLimits.attach(id: id, on: app.db)
            try await app.test(.GET, "/api/vms/\(vm.id!)/exec-sessions") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let live = try res.content.decode([LiveVMExecSession].self)
                #expect(live.count == 1)
                #expect(live.first?.userId == user.id)
                #expect(live.first?.username == user.username)
            }
            let path = "/api/vms/\(vm.id!)/exec-sessions/\(id)/terminate"
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            user.isSystemAdmin = true
            try await user.save(on: app.db)
            try await app.test(.POST, "/api/vms/\(other.id!)/exec-sessions/\(id)/terminate") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }
            for _ in 0..<2 {
                try await app.test(.POST, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                }
            }
            #expect(
                try await VMExecSessionLimits.list(vmID: vm.requireID(), on: app.db).first?.terminationRequested == true
            )
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(
                try await VMExecSessionLimits.renew(
                    [.init(id: id, vmID: vm.requireID(), ownerID: user.requireID(), lastActivity: Date())], on: sql
                ).isEmpty)
            try await VMExecSessionLimits.remove(id: id, on: app.db)
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("Idle termination waits for the serial pump and repeated requests enqueue one close")
    func idleTerminationIsSerialized() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let manager = app.guestExecSessionManager
            let now = Date()
            let session = self.mintPendingSession(manager, resourceKind: .virtualMachine, now: now)
            _ = try manager.attachSession(
                sessionId: session.sessionId, resourceKind: session.resourceKind, resourceId: session.resourceId,
                ownerID: session.ownerID, websocket: nil, now: now)
            let reasons = Mutex<[String]>([])
            manager.noteActivity(sessionId: session.sessionId, now: now.addingTimeInterval(100))
            // A termination requested before handler setup is retained.
            manager.requestTermination(sessionId: session.sessionId, reason: "operator")
            manager.setTerminationHandler(sessionId: session.sessionId) { reason in
                reasons.withLock { $0.append(reason) }
            }
            manager.requestTermination(sessionId: session.sessionId, reason: "repeat")
            #expect(reasons.withLock { $0 } == ["operator"])
            #expect(manager.getSession(sessionId: session.sessionId) != nil)
            await manager.endSession(sessionId: session.sessionId, outcome: .terminated, reason: "operator")
            #expect(manager.getSession(sessionId: session.sessionId) == nil)
        }
    }

    @Test("Input refreshes idle deadline; exact idle boundary enqueues termination and output does not extend it")
    func idleDeadlineUsesClientActivity() async throws {
        try await withSandboxTestApp { app, user, project, _, _ in
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "idle-vm", project: project)
            let manager = app.guestExecSessionManager
            let now = Date()
            let id = UUID()
            try await VMExecSessionLimits.reserve(
                id: id, vmID: vm.requireID(), caller: .user(user.requireID()), username: nil, on: app.db)
            try await VMExecSessionLimits.attach(id: id, on: app.db)
            let session = self.mintPendingSession(
                manager, sessionId: id.uuidString, resourceKind: .virtualMachine, resourceId: vm.id!.uuidString,
                ownerID: user.id!, now: now)
            _ = try manager.attachSession(
                sessionId: session.sessionId, resourceKind: session.resourceKind, resourceId: session.resourceId,
                ownerID: session.ownerID, websocket: nil, now: now)
            let reasons = Mutex<[String]>([])
            manager.setTerminationHandler(sessionId: session.sessionId) { reason in
                reasons.withLock { $0.append(reason) }
            }
            manager.noteActivity(sessionId: session.sessionId, now: now.addingTimeInterval(100))
            await manager.maintainSessions(now: now.addingTimeInterval(999))
            #expect(reasons.withLock { $0.isEmpty })
            await manager.maintainSessions(now: now.addingTimeInterval(1000))
            await manager.maintainSessions(now: now.addingTimeInterval(1001))
            #expect(reasons.withLock { $0 } == ["Exec session idle timeout"])
            await manager.endSession(sessionId: session.sessionId, outcome: .terminated, reason: "idle")
            #expect(try await VMExecSessionLimits.list(vmID: vm.requireID(), on: app.db).isEmpty)
        }
    }

}

/// The admission checks themselves, at their exact boundaries (STR-381).
@Suite("Guest exec frame admission")
struct GuestExecFrameAdmissionTests {
    private static func frame(_ command: [String], tty: Bool = false) throws {
        try Validate.guestExecFrame(command: command, env: nil, workingDir: nil, tty: tty, rows: nil, cols: nil)
    }

    @Test("a guest line of exactly the ceiling is admitted and one byte more is refused")
    func exactCeiling() throws {
        func bytes(_ padding: Int) -> Int {
            GuestExecFrame.admissionLineBytes(
                argv: ["/bin/true", String(repeating: "x", count: padding)], env: nil, cwd: nil, tty: false,
                rows: nil, cols: nil)
        }
        let padding = GuestExecFrame.maxLineBytes - bytes(0)
        #expect(bytes(padding) == GuestExecFrame.maxLineBytes)
        try Self.frame(["/bin/true", String(repeating: "x", count: padding)])
        #expect(throws: Abort.self) {
            try Self.frame(["/bin/true", String(repeating: "x", count: padding + 1)])
        }
    }

    @Test("escaping counts against the ceiling: a slash costs two bytes")
    func escapingCounts() throws {
        let base = GuestExecFrame.admissionLineBytes(
            argv: ["/bin/true", ""], env: nil, cwd: nil, tty: false, rows: nil, cols: nil)
        let slashes = (GuestExecFrame.maxLineBytes - base) / 2
        try Self.frame(["/bin/true", String(repeating: "/", count: slashes)])
        #expect(throws: Abort.self) {
            try Self.frame(["/bin/true", String(repeating: "/", count: slashes + 1)])
        }
    }

    @Test("terminal sizes outside the guest's representable range are refused", arguments: [-1, 0, 65536])
    func refusedDimension(value: Int) {
        #expect(throws: Abort.self) { try Validate.guestTerminalSize(rows: value, cols: 80) }
        #expect(throws: Abort.self) { try Validate.guestTerminalSize(rows: 24, cols: value) }
    }

    @Test("representable and omitted terminal sizes are admitted", arguments: [1, 24, 65535])
    func admittedDimension(value: Int) throws {
        try Validate.guestTerminalSize(rows: value, cols: value)
        try Validate.guestTerminalSize(rows: nil, cols: nil)
    }

    @Test("browser resize frames the guest cannot decode are dropped, not forwarded")
    func resizeFrames() {
        func decode(rows: Int, cols: Int) -> GuestExecWebSocketController.ClientControl? {
            GuestExecWebSocketController.decodeClientControlFrame(#"{"type":"resize","rows":\#(rows),"cols":\#(cols)}"#)
        }
        for (rows, cols) in [(-1, 80), (0, 80), (65536, 80), (24, -1), (24, 0), (24, 65536)] {
            #expect(decode(rows: rows, cols: cols) == nil, "rows=\(rows) cols=\(cols)")
        }
        for (rows, cols) in [(1, 1), (24, 80), (65535, 65535)] {
            #expect(decode(rows: rows, cols: cols) == .resize(rows: rows, cols: cols))
        }
    }
}
