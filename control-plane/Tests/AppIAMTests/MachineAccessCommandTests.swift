import AppTestSupport
import Fluent
import Testing
import Vapor

@testable import App

/// `machine-access` (#2001): what the roles machines hold allow once the whole
/// API is open to them.
@Suite("Machine Access Command", .serialized, .postgresFixture)
struct MachineAccessCommandTests {
    private func run(_ app: Application) async throws -> [String] {
        var input = CommandInput(arguments: ["machine-access"])
        let signature = try MachineAccessCommand.Signature(from: &input)
        let console = CaptureConsole()
        var context = CommandContext(console: console, input: input)
        context.application = app
        try await MachineAccessCommand().run(using: context, signature: signature)
        return console.lines
    }

    @Test("Lists each machine's role and what it newly allows, commands first")
    func listsMachines() async throws {
        try await withProjectApp(prefix: "machine-access") { app, builder, home in
            #expect(try await run(app) == ["No service account, VM or sandbox holds a role."])

            let projectID = try home.project.requireID()
            func grant(_ principal: IAMPrincipal, _ role: IAMRole, expiresAt: Date? = nil) async throws {
                let binding = RoleBinding(
                    principalType: principal.type, principalID: principal.id, role: role, nodeType: .project,
                    nodeID: projectID)
                binding.expiresAt = expiresAt
                try await binding.save(on: app.db)
            }
            let reader = ServiceAccount(name: "a-reader", projectID: projectID)
            let deployer = ServiceAccount(name: "deployer", projectID: projectID)
            for account in [reader, deployer] { try await account.save(on: app.db) }
            let vm = try await builder.createVM(name: "web-1", project: home.project)
            let onVM = WorkloadRegistration(
                spiffeID: "spiffe://strato.local/vm/web-1", kind: .workload,
                organizationID: try home.organization.requireID(), vmID: try vm.requireID())
            try await onVM.save(on: app.db)

            try await grant(.serviceAccount(reader.requireID()), .viewer)
            try await grant(.serviceAccount(deployer.requireID()), .editor)
            try await grant(.workload(onVM.requireID()), .operator)
            // Over already, so it allows nothing.
            try await grant(.serviceAccount(reader.requireID()), .admin, expiresAt: Date().addingTimeInterval(-60))

            let lines = try await run(app)
            try #require(lines.count == 4)
            #expect(lines[0].hasPrefix("RUNS COMMANDS\tservice_account\tdeployer\t"))
            #expect(lines[0].contains("role=editor\ton=project \(home.project.name)\t"))
            #expect(lines[0].contains("vm:delete"))
            #expect(!lines[0].contains("vm:read"))
            #expect(lines[1].hasPrefix("RUNS COMMANDS\tworkload\tweb-1\t"))
            #expect(lines[2].hasPrefix("-\tservice_account\ta-reader\t"))
            #expect(lines[2].contains("volume:read"))
            #expect(lines[3] == "3 role(s) held by 3 machine(s), 2 of them allowing commands in VMs or sandboxes.")
        }
    }
}
