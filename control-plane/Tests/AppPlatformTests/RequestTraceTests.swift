import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Tracing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// A request's trace outlives the request (STR-463): it is stored beside the
/// change, sent to the agent that has to carry the change out, and joined by
/// the outcome.
@Suite("Request traces", .serialized, .postgresFixture)
struct RequestTraceTests {
    private let tracer = TestTracer.shared

    /// A trace that a caller of the API started.
    private struct Caller {
        let traceID = UUID().uuidString.replacing("-", with: "").lowercased()
        var traceparent: String { "00-\(traceID)-00f067aa0ba902b7-01" }
    }

    private func place(_ vm: VM, onAgentNamed name: String, _ app: Application) async throws -> String {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: name, protocolCapabilities: [AgentProtocolCompatibility.requestTraces])
        vm.hypervisorId = agentID
        try await vm.save(on: app.db)
        // The assembler leaves out a VM that is to run without one.
        let owner = try #require(try await User.query(on: app.db).first())
        let project = try #require(try await Project.find(vm.$project.id, on: app.db))
        _ = try await TestDataBuilder(db: app.db).createVolume(
            name: "\(name)-boot", project: project, volumeType: .boot, status: .attached,
            vmID: try vm.requireID(), deviceName: VolumeDeviceName.disk(0).rawValue, bootOrder: 0, createdBy: owner)
        return agentID
    }

    private func start(_ vm: VM, as token: String, tracedBy caller: Caller, _ app: Application) async throws {
        try await app.test(.POST, "/api/vms/\(vm.requireID())/start") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            req.headers.replaceOrAdd(name: "traceparent", value: caller.traceparent)
        } afterResponse: { res in
            #expect(res.status == .accepted)
        }
    }

    @Test("A request's trace reaches the agent until it has converged, and gets the outcome")
    func requestTraceFollowsTheChange() async throws {
        try await withProjectApp(prefix: "trace") { app, builder, fixture in
            let vm = try await builder.createVM(name: "traced-vm", project: fixture.project)
            let agentID = try await place(vm, onAgentNamed: "trace-agent", app)
            let caller = Caller()
            try await start(vm, as: fixture.token, tracedBy: caller, app)

            // Recorded inside the transaction that accepts the change.
            let vmID = try vm.requireID()
            let event = try #require(
                try await ResourceEvent.latest(
                    .requested, resourceKind: .virtualMachine, resourceID: vmID, on: app.db))
            let traceparent = try #require(event.traceparent)
            #expect(traceparent.contains(caller.traceID))
            // Work below the request's own span, not beside it.
            let parentID = try #require(traceparent.split(separator: "-").dropFirst(2).first)
            #expect(tracer.spans(inTrace: caller.traceID).contains { $0.spanContext.spanID == parentID })

            let assembler = DesiredStateAssembler(app: app)
            let pending = try await assembler.assemble(agentId: agentID)
            let trace = try #require(pending.requestTraces.values.first)
            #expect(pending.requestTraces.values.count == 1)
            #expect(trace.kind == .vm)
            #expect(trace.workloadID == vmID.uuidString)
            #expect(trace.generation == pending.vms.values.first?.generation)
            #expect(trace.traceparent == traceparent)

            let started = try #require(try await VM.find(vmID, on: app.db))
            started.observedGeneration = started.generation
            started.setStatus(.running)
            _ = try await ResourceConvergence.recordSuccess(started, on: app.db)
            try await started.save(on: app.db)
            #expect(try await assembler.assemble(agentId: agentID).requestTraces.values.isEmpty)

            let outcome = try #require(
                tracer.spans(inTrace: caller.traceID).first { $0.operationName.hasPrefix("converge vm") })
            #expect(outcome.spanContext.parentSpanID == String(parentID))
            #expect(outcome.attributes["strato.outcome"]?.toSpanAttribute() == .string("succeeded"))
        }
    }

    @Test("Only the request for the current generation is sent, for every kind of workload")
    func onlyCurrentRequestsAreSent() async throws {
        try await withProjectApp(prefix: "trace-kinds") { app, builder, fixture in
            let vm = try await builder.createVM(name: "kinds-vm", project: fixture.project)
            let agentID = try await place(vm, onAgentNamed: "kinds-agent", app)
            let sandbox = try await builder.createSandbox(name: "kinds-sandbox", project: fixture.project)
            sandbox.hypervisorId = agentID
            let earlier = Caller()
            let later = Caller()

            for (generation, caller) in [(Int64(1), earlier), (2, later)] {
                vm.generation = generation
                sandbox.generation = generation
                try await vm.save(on: app.db)
                try await sandbox.save(on: app.db)
                try await ServiceContext.$current.withValue(TraceContext.context(of: caller.traceparent)) {
                    for (kind, id) in [
                        (OperationResourceKind.virtualMachine, try vm.requireID()),
                        (.sandbox, try sandbox.requireID()),
                    ] {
                        _ = try await ResourceEvent.record(
                            .create, resourceKind: kind, resourceID: id,
                            actor: .user(fixture.user.requireID()), on: app.db)
                    }
                }
            }

            let message = try await DesiredStateAssembler(app: app).assemble(agentId: agentID)
            #expect(Set(message.requestTraces.values.map(\.kind)) == [.vm, .sandbox])
            #expect(message.requestTraces.values.allSatisfy { $0.generation == 2 })
            #expect(message.requestTraces.values.allSatisfy { $0.traceparent == later.traceparent })

            let sql = try #require(app.db as? any SQLDatabase)
            let id = try #require(UUID(uuidString: agentID))
            try await sql.raw("UPDATE agents SET protocol_agreed_capabilities = '[]' WHERE id = \(bind: id)").run()
            let optedOut = try await DesiredStateAssembler(app: app).assemble(agentId: agentID)
            #expect(optedOut.requestTraces.values.isEmpty)
            try await sql.raw(
                "UPDATE agents SET protocol_agreed_capabilities = protocol_capabilities WHERE id = \(bind: id)"
            ).run()

            app.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                environmentVariables: ["OTEL_TRACES_ENABLED": "false"], for: .testing)
            let untraced = try await DesiredStateAssembler(app: app).assemble(agentId: agentID)
            #expect(untraced.vms.values.count == 1)
            #expect(untraced.requestTraces.values.isEmpty)
        }
    }

    @Test("The table of every kind has the generations that the trace query compares")
    func everyKindHasGenerations() async throws {
        try await withTestApp { app in
            let sql = try #require(app.db as? any SQLDatabase)
            for kind in OperationResourceKind.allCases {
                try await sql.raw(
                    "SELECT id FROM \(ident: kind.schema) WHERE observed_generation < generation"
                ).run()
            }
        }
    }

    @Test("Work inside a transaction keeps the trace it was started in")
    func transactionsKeepTheTrace() async throws {
        try await withProjectApp(prefix: "trace-tx") { app, _, fixture in
            let caller = Caller()
            let organizationID = try fixture.organization.requireID()
            _ = try await ServiceContext.$current.withValue(TraceContext.context(of: caller.traceparent)) {
                try await FolderTreeService.create(
                    name: "Traced", description: "", organizationID: organizationID, parentID: nil,
                    actor: .system, on: app.db)
            }
            // The insert happens only inside the transaction.
            let insert = tracer.spans(inTrace: caller.traceID).first {
                $0.attributes["fluent.query.collection"]?.toSpanAttribute() == .string(OrganizationalUnit.schema)
                    && $0.attributes["fluent.query.operation"]?.toSpanAttribute() == .string("create")
            }
            #expect(insert != nil)
        }
    }

    @Test("Background work starts a trace of its own, which its spans join")
    func backgroundWorkIsItsOwnTrace() async throws {
        let caller = Caller()
        let name = "round \(UUID())"
        try await ServiceContext.$current.withValue(TraceContext.context(of: caller.traceparent)) {
            await withBackgroundSpan(name) {
                await withSpan("\(name) step") { _ in }
            }
        }
        let round = try #require(tracer.spans(named: name).first)
        let step = try #require(tracer.spans(named: "\(name) step").first)
        #expect(round.spanContext.parentSpanID == nil)
        #expect(round.spanContext.traceID != caller.traceID)
        #expect(step.spanContext.traceID == round.spanContext.traceID)
        #expect(step.spanContext.parentSpanID == round.spanContext.spanID)
    }
}
