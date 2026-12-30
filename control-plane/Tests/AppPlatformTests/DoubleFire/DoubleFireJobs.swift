import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

@testable import App

/// One pass of a background job, or one message from a host, with work to do.
struct DoubleFireJob: Sendable, CustomTestStringConvertible {
    let name: String
    /// SQL that gives the job something to do.
    var before: String
    var placement: DoubleFire.Placement = .replicasWithoutValkey
    /// The tables that a second pass in a row may change, or `requests`, each
    /// with the reason.
    var repeats: [String: String] = [:]
    var prepare: @Sendable (Application) async throws -> Void = { _ in }
    let run: @Sendable (Application, DoubleFireWorld) async throws -> Void

    var testDescription: String { name }

    static let selected: [DoubleFireJob] = {
        guard let only = Environment.get("DOUBLE_FIRE_ONLY") else { return all }
        let pattern = try! NSRegularExpression(pattern: only)
        return all.filter {
            pattern.firstMatch(in: $0.name, range: NSRange($0.name.startIndex..., in: $0.name)) != nil
        }
    }()

    private static func sweep(
        _ name: String, _ before: String,
        _ run: @escaping @Sendable (AgentMaintenanceLoop, ClusterInstant) async -> Void
    ) -> DoubleFireJob {
        DoubleFireJob(name: name, before: before) { app, _ in
            let instant = try await ClusterClock.read(on: app.db)
            await run(app.agentService.maintenance, instant)
        }
    }

    /// Every webhook event type goes to the seeded subscription.
    private static let allEvents = "UPDATE webhook_subscriptions SET event_types = '[]'"
    private static let past = "now() - interval '2 days'"

    /// Not here: suspending idle sandboxes and placing volumes in Ceph pools,
    /// which need a report from a real host first. Both check again under the
    /// row's lock before they change it.
    static let all: [DoubleFireJob] = [
        sweep(
            "job: mark silent hosts offline",
            "\(allEvents); UPDATE agents SET last_heartbeat = now() - interval '5 minutes' WHERE id = '{host}'"
        ) { await $0.checkStaleAgents(at: $1) },
        sweep(
            "job: give up on overdue changes",
            """
            \(allEvents);
            UPDATE vms SET generation = generation + 1, convergence_deadline = \(past) WHERE id = '{runningVM}';
            UPDATE sandboxes SET generation = generation + 1, convergence_deadline = \(past)
              WHERE id = '{runningSandbox}';
            UPDATE volumes SET generation = generation + 1, convergence_deadline = \(past) WHERE id = '{volume}';
            UPDATE volume_snapshots SET generation = generation + 1, convergence_deadline = \(past)
              WHERE id = '{volumeSnapshot}';
            UPDATE vm_snapshots SET generation = generation + 1, convergence_deadline = \(past)
              WHERE id = '{vmSnapshot}';
            UPDATE sandbox_snapshots SET generation = generation + 1, convergence_deadline = \(past)
              WHERE id = '{sandboxSnapshot}';
            UPDATE logical_networks SET generation = generation + 1, convergence_deadline = \(past)
              WHERE id = '{network}';
            -- Theirs would run out by itself in the middle of a slow run.
            UPDATE security_groups SET convergence_deadline = \(past)
            """
        ) { await $0.sweepStuckConvergence(at: $1) },
        sweep(
            "job: report machines that drifted",
            """
            UPDATE vms SET status = 'Shutdown', status_changed_at = \(past) WHERE id = '{runningVM}';
            UPDATE sandboxes SET status = 'Stopped', status_changed_at = \(past) WHERE id = '{runningSandbox}'
            """
        ) { _ = await $0.sweepSteadyStateDivergence(at: $1) },
        sweep(
            "job: release volumes of vanished machines",
            "UPDATE volumes SET device_name = 'vdz' WHERE id = '{volume}'"
        ) { loop, _ in await loop.sweepStrandedVolumeAttachments() },
        sweep(
            "job: remove what was already deleted",
            """
            \(allEvents);
            DELETE FROM volumes WHERE vm_id = '{stoppedVM}';
            UPDATE vms SET desired_status = 'Absent', finalizers = '{}', updated_at = \(past)
              WHERE id = '{stoppedVM}';
            UPDATE sandboxes SET desired_status = 'Absent', finalizers = '{}', updated_at = \(past)
              WHERE id = '{runningSandbox}';
            UPDATE vm_snapshots SET desired_status = 'Absent', finalizers = '{}' WHERE id = '{spareVMSnapshot}'
            """
        ) { await $0.sweepOrphanedTerminatingResources(at: $1) },
        sweep(
            "job: expire sandboxes",
            """
            UPDATE sandboxes SET status = 'Exited', status_changed_at = \(past) WHERE id = '{runningSandbox}';
            UPDATE sandboxes SET status = 'Exited', status_changed_at = \(past), hypervisor_id = '{deadHost}'
              WHERE id = '{certifiedSandbox}'
            """
        ) { await $0.sweepExpiredSandboxes(at: $1) },
        sweep(
            "job: expire snapshots",
            """
            UPDATE volume_snapshots SET expires_at = \(past) WHERE id = '{volumeSnapshot}';
            UPDATE vm_snapshots SET expires_at = \(past) WHERE id = '{vmSnapshot}';
            UPDATE sandbox_snapshots SET expires_at = \(past) WHERE id = '{sandboxSnapshot}'
            """
        ) { await SnapshotRetentionSweep.run(app: $0.app, at: $1) },
        sweep(
            "job: assign host updates",
            """
            UPDATE agents SET auto_update = true, status = 'online', version = '1.0.0', operating_system = 'linux',
              architecture = 'x86_64' WHERE id IN ('{host}', '{target}')
            """
        ) { await $0.sweepAgentAutoUpdates(at: $1) },
        sweep(
            "job: end overdue migrations",
            """
            INSERT INTO vm_migrations (id, vm_id, source_agent_id, target_agent_id, status, source_settled,
              target_ready, cancel_requested, deadline, created_at)
            VALUES (gen_random_uuid(), '{runningVM}', '{host}', '{target}', 'running', false, false, false,
              \(past), \(past))
            """
        ) { loop, instant in await VMMigrationService(app: loop.app).sweep(at: instant) },
        sweep(
            "job: empty hosts",
            """
            UPDATE agents SET cordoned = true, drain_status = 'running' WHERE id = '{host}';
            INSERT INTO agent_drain_items (id, agent_id, vm_id, status, failed_moves, next_try_at)
            VALUES (gen_random_uuid(), '{host}', '{movableVM}', 'waiting', 0, \(past))
            """
        ) { loop, _ in await AgentDrainService(app: loop.app).sweep() },
        sweep(
            "job: end overdue commands",
            """
            INSERT INTO vm_command_executions (id, vm_id, actor_type, actor_id, agent_key, status, deadline,
              created_at, admin_bypass, timed_out_by_sweeper, project_id, organization_id)
            VALUES ('{fleetRun}', '{runningVM}', 'user', '{admin}', 'spiffe://strato.local/agent/host',
              'pending', \(past), \(past), false, false, '{project}', '{org}');
            INSERT INTO vm_command_payloads (execution_id, command) VALUES ('{fleetRun}', '{true}')
            """
        ) { loop, instant in await loop.app.vmCommandExecutionService.sweepStuck(at: instant) },
        sweep(
            "job: start queued fleet commands",
            """
            UPDATE vm_fleet_runs SET confirmed = true, deadline = now() + interval '1 hour',
              entries = jsonb_set(entries, '{values}', (SELECT jsonb_agg(jsonb_set(e, '{state}', '"queued"'))
                FROM jsonb_array_elements(entries -> 'values') e)) WHERE id = '{fleetRun}'
            """
        ) { loop, _ in await VMFleetRunDispatcher.sweep(app: loop.app) },
        sweep(
            "job: give old role bindings a policy",
            """
            UPDATE role_bindings SET policy_id = NULL WHERE node_id = '{project}' AND policy_id <> '{accessPolicy}'
            """
        ) { loop, _ in _ = try? await PolicyLinker.linkBindings(on: loop.app.db, logger: loop.app.logger) },
        sweep(
            "job: remove image files",
            """
            INSERT INTO image_object_deletions (id, object_key, is_prefix, attempts, next_attempt_at, created_at,
              updated_at) VALUES (gen_random_uuid(), 'gone', false, 0, \(past), now(), now())
            """
        ) { loop, _ in _ = await ImageObjectCleanup.sweep(app: loop.app) },
        sweep(
            "job: remove volume snapshot files",
            """
            INSERT INTO volume_snapshot_exports (id, project_id, environment, chain_length, volume_size, created_at)
            VALUES (gen_random_uuid(), '{project}', 'development', 1, 1000, now())
            """
        ) { loop, _ in _ = await VolumeSnapshotExportService.sweep(app: loop.app) },
        sweep(
            "job: resume interrupted image downloads",
            """
            UPDATE image_artifacts SET status = 'downloading', source_url = 'https://images.example.com/a.qcow2',
              fetch_attempts = 1, fetch_lease_token = gen_random_uuid(), fetch_lease_expires_at = \(past)
              WHERE image_id = '{image}';
            UPDATE image_artifacts SET status = 'downloading', source_url = 'https://images.example.com/b.qcow2',
              fetch_attempts = 99, fetch_lease_expires_at = \(past) WHERE image_id = '{spareImage}'
            """
        ) { loop, _ in _ = await ImageImportLease.recoverAbandoned(app: loop.app) },
        sweep(
            "job: remove Ceph copies of deleted images",
            """
            INSERT INTO ceph_image_bases (id, storage_pool_id, image_artifact_id, desired_status, generation, ready,
              created_at)
            SELECT gen_random_uuid(), id, NULL, 'Present', 1, true, now() FROM storage_pools WHERE mode = 'ceph'
            """
        ) { loop, _ in await CephImageBaseService(app: loop.app).sweep() },
        sweep(
            "job: the whole maintenance tick",
            """
            \(allEvents);
            UPDATE organization_invitations SET expires_at = \(past);
            UPDATE vm_exec_sessions SET expires_at = \(past);
            INSERT INTO idempotency_keys (id, principal_type, principal_id, key, request_digest, created_at,
              expires_at) VALUES (gen_random_uuid(), 'user', '{admin}', 'old', sha256('x'::bytea), now() - interval '3 days', \(past));
            UPDATE agents SET last_heartbeat = now() - interval '5 minutes' WHERE id = '{target}';
            UPDATE vms SET generation = generation + 1, convergence_deadline = \(past) WHERE id = '{pausedVM}';
            UPDATE sandboxes SET status = 'Exited', status_changed_at = \(past) WHERE id = '{runningSandbox}'
            """
        ) { loop, _ in
            do { try await loop.runTick(number: 120) } catch { Issue.record("\(String(reflecting: error))") }
        },
        DoubleFireJob(
            name: "job: deliver webhooks",
            before: """
                UPDATE webhook_deliveries SET status = 'pending', attempts = 0, next_attempt_at = \(past);
                INSERT INTO webhook_deliveries (id, subscription_id, event_id, event_type, payload, status, attempts,
                  next_attempt_at, created_at)
                SELECT gen_random_uuid(), '{webhook}', gen_random_uuid(), 'webhook.test', '{}', 'pending', 0,
                  \(past), now() FROM generate_series(1, 5)
                """
        ) { app, _ in _ = await app.webhookDelivery.sweepOnce() },
        DoubleFireJob(
            name: "job: poll for security events", before: "SELECT 1",
            repeats: ["requests": "a poll asks again; an event that comes twice is applied once"]
        ) { app, _ in await app.ssf.sweepPollStreams() },
        DoubleFireJob(
            name: "job: remove old audit records",
            before: """
                INSERT INTO audit_events (id, event_type, created_at) VALUES
                  (gen_random_uuid(), 'old', now() - interval '20 years');
                INSERT INTO iam_decision_logs (id, subject, decision, created_at) VALUES
                  (gen_random_uuid(), 'old', 'allow', now() - interval '20 years')
                """
        ) { app, _ in
            await app.audit.sweepExpiredEvents()
            await app.iamDecisionRecorder.sweepExpiredEntries()
        },
        DoubleFireJob(
            name: "host: a new one registers", before: allEvents, placement: .replicas,
            repeats: ["webhook_deliveries": "a host that registers again has connected again"]
        ) { app, world in
            _ = try await TestDataBuilder(db: app.db).registerAgent(
                on: app, named: "newhost", siteID: UUID(uuidString: world.values["site"]!)!,
                organizationScope: .organization(UUID(uuidString: world.values["org"]!)!))
        },
        DoubleFireJob(
            name: "host: a known one registers", before: allEvents, placement: .replicas,
            repeats: ["webhook_deliveries": "a host that registers again has connected again"]
        ) { app, world in
            _ = try await TestDataBuilder(db: app.db).registerAgent(
                on: app, named: "idlehost", siteID: UUID(uuidString: world.values["site"]!)!,
                organizationScope: .organization(UUID(uuidString: world.values["org"]!)!))
        },
        DoubleFireJob(
            name: "host: reports a finished change",
            before: """
                \(allEvents);
                UPDATE vms SET generation = generation + 1, convergence_deadline = now() + interval '5 minutes'
                  WHERE id = '{runningVM}'
                """,
            placement: .oneReplica,
            repeats: ["sandbox_idle_fences": "keeps when each sandbox was last heard of"],
            prepare: { app in
                _ = try await TestDataBuilder(db: app.db).registerAgent(on: app, named: "host")
            }
        ) { app, world in
            // Everything on the host is as it was asked for.
            let host = world.values["host"]!
            let vms = try await VM.query(on: app.db).filter(\.$hypervisorId == host).all()
            let sandboxes = try await Sandbox.query(on: app.db).filter(\.$hypervisorId == host).all()
            let report = ObservedStateReport(
                agentId: host,
                vms: vms.map { ObservedVMState(vmId: $0.id!, status: $0.status, observedGeneration: $0.generation) },
                sandboxes: sandboxes.map {
                    ObservedSandboxState(sandboxId: $0.id!, status: $0.status, observedGeneration: $0.generation)
                },
                resources: AgentResources(
                    totalCPU: 16, availableCPU: 12, totalMemory: 1 << 34, availableMemory: 1 << 33,
                    totalDisk: 1 << 40, availableDisk: 1 << 39))
            await app.agentService.applyObservedStateReport(
                try MessageEnvelope(message: report), fromAgentKey: agentKey("host"))
        },
    ]
}

extension DoubleFireTests {
    @Test("A job that two replicas run at once does its work once", arguments: DoubleFireJob.selected)
    func jobs(_ job: DoubleFireJob) async throws {
        let world = try await DoubleFireWorld.shared()
        let before = [Self.alive, world.fill(job.before)]
        let call: DoubleFire.Call = { app in
            do {
                try await job.run(app, world)
                return .init(status: 200, body: "")
            } catch let error as any AbortError {
                return .init(status: error.status.code, body: error.reason)
            } catch {
                return .init(status: 500, body: String(reflecting: error))
            }
        }
        let sequential = try await DoubleFire.run(
            .sequential, world: world, before: before, placement: job.placement, prepare: job.prepare, call)
        try #require(sequential.responses.first?.status == 200, "\(sequential.responses)")
        let work = DoubleFireDiff.between(sequential.rowsBefore, sequential.rowsAfterFirst, world: world)
        #expect(!work.isEmpty || sequential.sentByFirst > 0, "the job found nothing to do")

        let simultaneous = try await DoubleFire.run(
            .simultaneous, world: world, before: before, placement: job.placement, prepare: job.prepare, call)
        // Both passes may count, or only the one that came first.
        var differences = DoubleFireDiff.between(sequential.rows, simultaneous.rows, world: world)
        if DoubleFireDiff.between(sequential.rowsAfterFirst, simultaneous.rows, world: world).isEmpty {
            differences = [:]
        }
        let repeats = DoubleFireDiff.between(sequential.rowsAfterFirst, sequential.rows, world: world)
        let repeated =
            Set(repeats.keys).union(sequential.sent.count == sequential.sentByFirst ? [] : ["requests"])
        DoubleFire.report(
            "DF|\(job.name)|seq \(sequential.statuses)|sim \(simultaneous.statuses)|met \(simultaneous.met)"
                + "|skew \(simultaneous.skew)|repeat \(repeats.keys.sorted())|race \(differences.keys.sorted())"
                + "|work \(work.keys.sorted())|sent \(sequential.sent) \(simultaneous.sent)")
        #expect(repeated == Set(job.repeats.keys), "A second pass in a row adds something: \(repeats)")
        #expect(job.repeats["requests"] != nil || sequential.sent == simultaneous.sent)
        for reply in simultaneous.responses where reply.status >= 500 { Issue.record("\(reply.body)") }
        for (table, difference) in differences.sorted(by: { $0.key < $1.key }) {
            Issue.record("\(table): \(difference)")
        }
    }
}
