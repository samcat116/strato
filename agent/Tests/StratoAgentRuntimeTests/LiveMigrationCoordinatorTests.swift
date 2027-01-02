import Foundation
import Logging
import NIOCore
import NIOPosix
import StratoAgentCore
import StratoAgentSPIFFE
import StratoAgentSPIFFETestSupport
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentRuntime

/// Two coordinators moving one fake guest over the real mTLS link and real Unix
/// sockets (STR-13). Every scenario ends with the same two questions: did two
/// copies of the guest ever run at once, and is there exactly one left?
@Suite("Live migration coordinator", .timeLimit(.minutes(1)))
struct LiveMigrationCoordinatorTests {

    @Test("Separate authenticated disk and memory streams leave cleanup to the committed verdict")
    func localDiskRelay() async throws {
        try await withPair { pair in
            pair.enableLocalDisk()
            try await pair.assign()
            try await pair.wait("target arrival") { await pair.target.observed.first?.phase == .arrived }
            let events = pair.world.events
            let started = try #require(events.firstIndex(of: .memoryStarted))
            let connected = try #require(events.firstIndex(of: .memoryConnected))
            #expect(started < connected, "Opening the memory socket early can block QEMU's NBD negotiation")
            #expect(pair.world.receivedBytes == FakeWorld.memoryBytes)
            #expect(pair.world.events.contains(.diskCopied))
            try await pair.restartSource(peerEndpoint: "127.0.0.1:1")
            await pair.applySource(.cancel)
            #expect(!pair.world.events.contains(.removedSource))
            await pair.applySource(.releaseSource)
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
            #expect(pair.world.events.filter { $0 == .removedSource }.count == 1)
            #expect(!pair.world.events.contains(.removedTarget))
        }
    }

    @Test("A local running arrival survives guest shutdown and agent restart before acknowledgement")
    func shutdownAfterArrival() async throws {
        try await withPair { pair in
            pair.enableLocalDisk()
            try await pair.assign()
            try await pair.wait("target arrival") { await pair.target.observed.first?.phase == .arrived }
            pair.world.place(.stopped, on: .target)
            try await pair.restartTarget()
            #expect(await pair.target.observed.first?.phase == .arrived)
            #expect(!pair.world.events.contains(.removedSource))
            #expect(!pair.world.events.contains(.removedTarget))
            await pair.applySource(.releaseSource)
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
        }
    }

    @Test("A coalesced next assignment retires the previous disk marker but keeps the ports")
    func consecutiveLocalMoves() async throws {
        try await withPair { pair in
            pair.enableLocalDisk()
            try await pair.assign()
            try await pair.wait("target arrival") { await pair.target.observed.first?.phase == .arrived }
            await pair.applySource(.releaseSource)
            _ = try await pair.settled()
            var next = DesiredVMMigration.source(
                migrationId: UUID(), vmId: pair.vmId, directive: .run, peerSPIFFEID: "spiffe://strato.local/agent/next",
                peerEndpoint: "127.0.0.1:1")
            next.volumes.values = pair.disks
            await pair.target.apply([next], volumeIds: { _ in [] })
            #expect(pair.world.events.contains(.retiredMarker))
            #expect(!pair.world.events.contains(.removedTarget))
            #expect(pair.targetHost.closed == 0)
        }
    }

    @Test("Cancelling a local copy cleans up the target and preserves the source disk")
    func cancelLocalCopy() async throws {
        try await withPair { pair in
            pair.enableLocalDisk()
            pair.sourceHost.stallSend()
            try await pair.assign()
            try await pair.wait("transfer") { pair.world.guest(on: .source) == .sending }
            await pair.applySource(.cancel)
            await pair.applyTarget(.cancel)
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(!pair.world.events.contains(.removedSource))
            #expect(pair.world.events.contains(.removedTarget))
        }
    }

    @Test("A guest moves: it runs on the target, leaves the source, and both sides say so")
    func movesAGuest() async throws {
        try await withPair { pair in
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
            #expect(pair.world.guest(on: .source) == .absent)
            #expect(pair.world.guest(on: .target) == .running)
            #expect(pair.world.receivedBytes == FakeWorld.memoryBytes)
            #expect(pair.world.events.contains(.arrived))
            let observed = await pair.source.observed
            #expect(observed.first?.downtimeMs == 22)
            #expect(observed.first?.transferredBytes == 3)
            #expect(observed.first?.remainingBytes == 0)
        }
    }

    @Test("The source may hear about the migration long before the target does")
    func sourceFirst() async throws {
        try await withPair { pair in
            await pair.applySource(.run)
            try await Task.sleep(for: .milliseconds(150))
            #expect(await pair.source.observed.first?.phase == .preparing)
            // The endpoint it is told about later is the one it then dials.
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
        }
    }

    @Test("A target that cannot prepare refuses, and the guest never stops running where it is")
    func targetRefuses() async throws {
        try await withPair { pair in
            pair.targetHost.failPreparation("no room")
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
            #expect(!pair.world.events.contains(.paused))
            #expect(await pair.source.observed.first?.lastError.contains("no room") == true)
        }
    }

    @Test("A VM that is already on the target is refused and left alone, not claimed as arrived")
    func targetAlreadyHasTheVM() async throws {
        // Both copies existing is the fault here, so only the outcome counts.
        try await withPair(checkingSingleCopy: false) { pair in
            pair.world.place(.running, on: .target)
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .target) == .running)
            #expect(!pair.world.events.contains(.discarded))
        }
    }

    @Test("A send that fails leaves the guest on the source and nothing on the target")
    func sendFails() async throws {
        try await withPair { pair in
            pair.sourceHost.failSend()
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
            #expect(pair.world.guest(on: .target) == .absent)
        }
    }

    @Test("A target whose hypervisor cannot start the guest gives it back")
    func targetCannotStart() async throws {
        try await withPair { pair in
            pair.targetHost.failStart()
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
            #expect(pair.world.guest(on: .target) == .absent)
        }
    }

    @Test("Cancelling while memory is still moving keeps the guest on the source")
    func cancelDuringTransfer() async throws {
        try await withPair { pair in
            pair.sourceHost.stallSend()
            try await pair.assign()
            try await pair.wait("a first progress report") {
                await pair.source.observed.first?.transferredBytes == 1
            }
            #expect(await pair.source.observed.first?.optionalDowntimeMs == nil)
            await pair.applySource(.cancel)
            await pair.applyTarget(.cancel)
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
        }
    }

    @Test("A target cancelled while it still prepares does not accept the guest afterwards")
    func cancelDuringPreparation() async throws {
        try await withPair { pair in
            let (preparing, started) = AsyncStream.makeStream(of: Void.self)
            let (gate, open) = AsyncStream.makeStream(of: Void.self)
            pair.targetHost.onPrepare {
                started.yield()
                // Like a call into libvirt, this does not notice a cancellation.
                await Task { for await _ in gate { break } }.value
            }
            try await pair.assign()
            for await _ in preparing { break }
            await pair.applyTarget(.cancel)
            open.yield()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
            #expect(!pair.world.events.contains(.starting))
        }
    }

    @Test("A create that was already queued on the target counts before the guest is accepted")
    func queuedCreateOnTarget() async throws {
        try await withPair { pair in
            let world = pair.world
            pair.targetHost.onLane { world.place(.stopped, on: .target) }
            try await pair.assign()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(!world.events.contains(.prepared))
            #expect(!world.events.contains(.discarded), "the VM that was there is not this migration's to remove")
        }
    }

    @Test("A cleanup that is overdue does not touch a VM that is already moving again")
    func supersededCleanup() async throws {
        try await withPair { pair in
            try await pair.assign()
            _ = try await pair.settled()
            pair.targetHost.failClosing(once: true)
            await pair.target.apply([], volumeIds: { _ in [] })

            let next = DesiredVMMigration.source(
                migrationId: UUID(), vmId: pair.vmId, directive: .run, peerSPIFFEID: "spiffe://strato.local/agent/next",
                peerEndpoint: "127.0.0.1:1")
            await pair.target.apply([next], volumeIds: { _ in [] })
            #expect(pair.targetHost.closed == 0)

            // The new one may never have touched the ports, so both are closed.
            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(pair.targetHost.closed == 0, "the new migration is still being undone")
            try await pair.wait("the new migration to end") {
                await pair.target.observed.allSatisfy(\.phase.isSettled)
            }
            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(await pair.target.observed.isEmpty)
            #expect(pair.targetHost.closed == 2)
        }
    }

    @Test("A guest that arrives at the second attempt is not hidden by the first")
    func arrivalAfterFailedAttempt() async throws {
        try await withPair { pair in
            await pair.applyTarget(.cancel)
            try await pair.wait("the first attempt to end") { await pair.target.observed.first?.phase == .absent }
            #expect(await pair.target.unarrivedVMs == [pair.vmId.uuidString])

            pair.migrationId = UUID()
            try await pair.assign()
            try await pair.wait("the guest to arrive") {
                await pair.target.observed.contains { $0.phase == .arrived }
            }
            #expect(await pair.target.observed.count == 2)
            #expect(await pair.target.unarrivedVMs.isEmpty)

            // The first one's cleanup fails, and the guest is still not hidden.
            pair.targetHost.failClosing(once: true)
            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(await pair.target.observed.count == 1)
            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(await pair.target.observed.isEmpty)
            #expect(pair.targetHost.closed == 2)
        }
    }

    @Test("A host still undoing one migration opens its port for the next")
    func firstListenerWhileUndoing() async throws {
        try await withPair { pair in
            pair.sourceHost.stallSend()
            try await pair.assign()
            try await pair.wait("the transfer to start") { pair.world.guest(on: .source) == .sending }
            pair.targetHost.failDiscarding(true)
            try await pair.restartTarget(listenEndpoint: nil)
            try await pair.wait("the first attempt to undo it") { pair.targetHost.discardAttempts > 0 }
            #expect(await pair.target.boundPort == nil)
            await pair.target.setListenEndpoint(PeerEndpoint(host: "127.0.0.1", port: 0))
            _ = try await pair.targetEndpoint()

            pair.targetHost.failDiscarding(false)
            await pair.applySource(.cancel)
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
        }
    }

    @Test("Cancelling before the target is reachable ends the wait at once")
    func cancelBeforeConnecting() async throws {
        try await withPair { pair in
            await pair.applySource(.run)
            try await Task.sleep(for: .milliseconds(100))
            await pair.applySource(.cancel)
            try await pair.wait("the source to give up") { await pair.source.observed.first?.phase == .retained }
            #expect(pair.world.guest(on: .source) == .running)
        }
    }

    @Test("A target restarted before the hand-over promises never to start the guest")
    func targetRestartsDuringTransfer() async throws {
        try await withPair { pair in
            pair.sourceHost.stallSend()
            try await pair.assign()
            try await pair.wait("the transfer to start") { pair.world.guest(on: .source) == .sending }
            try await pair.restartTarget()
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
            #expect(pair.world.guest(on: .target) == .absent)
        }
    }

    @Test("The target checks every disk before preparing or discarding anything")
    func diskInventory() throws {
        let id = UUID()
        let boot = VolumeSpec(volumeId: id, deviceName: .disk(0))
        let ceph = DesiredVolumeState(
            volumeId: id, desiredStatus: .present, generation: 1, sizeBytes: 1024, format: "raw",
            storage: .ceph(
                CephVolumeStorage(
                    clusterId: UUID(), fsid: UUID().uuidString, pool: "strato", namespace: "p1",
                    clientName: "client.p1", monEndpoints: ["v2:127.0.0.1:3300"], credentialId: UUID(),
                    keyring: "unused", messengerMode: .secure)))
        try LiveMigrationCoordinator.checkDisks(requested: [boot], states: [ceph], offered: [boot])
        let other = UUID()
        let data = VolumeSpec(volumeId: other, deviceName: .disk(1))
        let local = DesiredVolumeState(
            volumeId: other, desiredStatus: .present, generation: 1, sizeBytes: 1024, format: "raw", storage: .local)
        #expect(throws: LiveMigrationError.self) {
            try LiveMigrationCoordinator.checkDisks(
                requested: [boot, data], states: [ceph, local], offered: [boot, data])
        }
        var invalid = boot
        invalid.volumeID = "invalid"
        for offer in [[], [boot, boot], [invalid], [data]] {
            #expect(throws: LiveMigrationError.self) {
                try LiveMigrationCoordinator.checkDisks(requested: [boot], states: [ceph], offered: offer)
            }
        }
    }

    @Test("An existing hypervisor job is neither migrated nor aborted")
    func existingJob() async throws {
        try await withPair { pair in
            pair.world.place(.sending, on: .source)
            try await pair.assign()
            try await pair.wait("the source to refuse the job") {
                await pair.source.observed.first?.hasLastError == true
            }
            #expect(!pair.world.events.contains(.prepared))
            #expect(pair.world.guest(on: .source) == .sending)
            pair.world.place(.running, on: .source)
            await pair.applyTarget(.cancel)
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
        }
    }

    @Test("A transfer journal does not identify the current domain job after restart")
    func staleTransferDoesNotAbortAnotherJob() async throws {
        try await withPair { pair in
            var record = LiveMigrationRecord(
                id: pair.migrationId, vmId: pair.vmId.uuidString, role: .source,
                peerSPIFFEID: "spiffe://strato.local/agent/rogue")
            record.phase = .transferring
            let journal = LiveMigrationJournal(
                path: pair.directory(.source) + "/" + LiveMigrationJournal.fileName,
                logger: Logger(label: "test.stale-transfer"))
            try journal.save([record])
            pair.world.place(.sending, on: .source)
            try await pair.restartSource()
            await pair.applySource(.cancel)
            try await Task.sleep(for: .milliseconds(200))
            #expect(await pair.source.observed.first?.phase == .transferring)
            #expect(pair.world.guest(on: .source) == .sending)
            pair.world.place(.running, on: .source)
            try await pair.wait("the unrelated job to finish") {
                await pair.source.observed.first?.phase == .retained
            }
        }
    }

    @Test(
        "Losing the paused source after hand-over waits for the verdict even on cancellation",
        arguments: [MigratingGuestPresence.absent, .stopped])
    func missingDomainAfterRestart(_ presence: MigratingGuestPresence) async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            pair.world.place(presence, on: .source)
            try await pair.restartSource(peerEndpoint: "127.0.0.1:1")
            await pair.applySource(.cancel, endpoint: "127.0.0.1:1")
            try await Task.sleep(for: .milliseconds(400))
            #expect(await pair.source.observed.first?.phase == .handedOver)
            #expect(!pair.world.events.contains(.released))

            pair.targetHost.releaseStart()
            try await pair.wait("arrival") { await pair.target.observed.first?.phase == .arrived }
            await pair.applySource(.releaseSource)
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
            #expect(pair.world.events.filter { $0 == .released }.count == 1)
        }
    }

    @Test("A stopped source after hand-over retains its definition only once the target gives up")
    func stoppedSourceKeptAfterRestart() async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            pair.world.place(.stopped, on: .source)
            try await pair.restartSource(peerEndpoint: "127.0.0.1:1")
            try await Task.sleep(for: .milliseconds(400))
            #expect(await pair.source.observed.first?.phase == .handedOver)
            let freeze = await pair.source.freeze
            #expect(freeze.volumeIds.contains(pair.volumeId))

            pair.targetHost.failStart()
            pair.targetHost.releaseStart()
            try await pair.wait("the target to give up") { await pair.target.observed.first?.phase == .absent }
            await pair.applySource(.keepSource)
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .stopped)
            #expect(!pair.world.events.contains(.released))
        }
    }

    @Test("A source that loses the target's answer asks again instead of resuming the guest")
    func answerLostAfterHandOver() async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            // The source restarts with its guest paused, knowing only what its
            // journal says, while the target has yet to start the guest.
            try await pair.restartSource()
            #expect(pair.world.guest(on: .source) == .suspended)
            pair.targetHost.releaseStart()
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
            #expect(pair.world.guest(on: .target) == .running)
        }
    }

    @Test("With the target gone after the hand-over, the guest stays paused until somebody knows better")
    func targetUnreachableAfterHandOver() async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            try await pair.restartSource(peerEndpoint: "127.0.0.1:1")
            try await Task.sleep(for: .milliseconds(400))
            #expect(await pair.source.observed.first?.phase == .handedOver)
            #expect(pair.world.guest(on: .source) == .suspended)

            // The control plane heard the target say it is absent.
            pair.targetHost.failStart()
            pair.targetHost.releaseStart()
            try await pair.wait("the target to give up") { await pair.target.observed.first?.phase == .absent }
            await pair.applySource(.keepSource, endpoint: "127.0.0.1:1")
            try await pair.wait("the source to resume") { await pair.source.observed.first?.phase == .retained }
            #expect(pair.world.guest(on: .source) == .running)
        }
    }

    @Test("Told that the target has the guest, a source removes its copy without asking anyone")
    func releaseDirective() async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            pair.targetHost.releaseStart()
            try await pair.restartSource(peerEndpoint: "127.0.0.1:1")
            try await pair.wait("arrival") { await pair.target.observed.first?.phase == .arrived }
            await pair.applySource(.releaseSource, endpoint: "127.0.0.1:1")
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
        }
    }

    @Test("A source that cannot write its journal does not let the guest leave")
    func journalUnwritableOnSource() async throws {
        try await withPair { pair in
            pair.targetHost.onPrepare {
                // The next step on the source is recording the transfer.
                try? FileManager.default.removeItem(atPath: pair.directory(.source))
                try? Data().write(to: URL(fileURLWithPath: pair.directory(.source)))
            }
            try await pair.assign()
            try await pair.wait("the target to give up") { await pair.target.observed.first?.phase == .absent }
            #expect(pair.world.guest(on: .source) == .running)
            #expect(!pair.world.events.contains(.paused))
        }
    }

    @Test("Both VM and volumes stay frozen until the control plane drops the migration")
    func freezeLifetime() async throws {
        try await withPair { pair in
            try await pair.assign()
            _ = try await pair.settled()
            for coordinator in [pair.source, pair.target] {
                let freeze = await coordinator.freeze
                #expect(freeze.vmIds == [pair.vmId.uuidString])
                #expect(freeze.volumeIds == [pair.volumeId])
            }
            #expect(await pair.target.unarrivedVMs.isEmpty)

            pair.targetHost.failClosing(once: true)
            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(await pair.target.freeze != .none, "a side that could not clean up is not finished")
            await pair.target.apply([], volumeIds: { _ in [] })
            await pair.source.apply([], volumeIds: { _ in [] })
            #expect(await pair.target.freeze == .none)
            #expect(await pair.source.freeze == .none)
            #expect(await pair.target.boundPort == nil, "the port is closed again")
        }
    }

    @Test("An address that changes while a guest arrives is served once the guest is there, not before")
    func listenEndpointChanges() async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            let before = try await pair.targetEndpoint()
            await pair.target.setListenEndpoint(PeerEndpoint(host: "localhost", port: 0))
            #expect(try await pair.targetEndpoint() == before)

            pair.targetHost.releaseStart()
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
            try await pair.wait("the new address") {
                await pair.target.boundPort.map { "127.0.0.1:\($0)" != before } ?? false
            }
        }
    }

    @Test("An address that changes while a guest's place is prepared does not hang up on its source")
    func listenEndpointChangesDuringPreparation() async throws {
        try await withPair { pair in
            let (preparing, started) = AsyncStream.makeStream(of: Void.self)
            let (gate, open) = AsyncStream.makeStream(of: Void.self)
            pair.targetHost.onPrepare {
                started.yield()
                for await _ in gate { break }
            }
            try await pair.assign()
            for await _ in preparing { break }
            await pair.target.setListenEndpoint(PeerEndpoint(host: "localhost", port: 0))
            open.yield()
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
        }
    }

    @Test("A host that can no longer receive guests still answers for the ones it was sent")
    func listenEndpointLost() async throws {
        try await withPair { pair in
            pair.targetHost.stallStart()
            try await pair.assign()
            try await pair.waitForHandOver()
            let before = try await pair.targetEndpoint()
            await pair.target.setListenEndpoint(nil)
            pair.targetHost.releaseStart()
            #expect(try await pair.settled() == .init(source: .released, target: .arrived))
            #expect(try await pair.targetEndpoint() == before)

            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(await pair.target.boundPort == nil)
        }
    }

    @Test("A migration that disappears before it settles is treated as cancelled")
    func unlistedMeansCancelled() async throws {
        try await withPair { pair in
            pair.sourceHost.stallSend()
            try await pair.assign()
            try await pair.wait("the transfer to start") { pair.world.guest(on: .source) == .sending }
            await pair.source.apply([], volumeIds: { _ in [] })
            await pair.target.apply([], volumeIds: { _ in [] })
            #expect(try await pair.settled() == .init(source: .retained, target: .absent))
            #expect(pair.world.guest(on: .source) == .running)
        }
    }

    @Test("Only the named source may offer the guest, and only the VM that was announced")
    func strangersAreRefused() async throws {
        try await withPair { pair in
            await pair.applyTarget(.run, peer: "spiffe://strato.local/agent/someone-else")
            let endpoint = try await pair.targetEndpoint()
            await pair.applySource(.run, endpoint: endpoint)
            try await Task.sleep(for: .milliseconds(300))
            #expect(await pair.target.observed.first?.phase == .preparing)
            #expect(pair.world.guest(on: .source) == .running)
            #expect(!pair.world.events.contains(.prepared))
        }
    }

    @Test("An unreadable journal stops the agent from taking part, and says so")
    func unreadableJournal() async throws {
        try await withPair { pair in
            let path = pair.directory(.source) + "/" + LiveMigrationJournal.fileName
            try Data("{".utf8).write(to: URL(fileURLWithPath: path))
            try await pair.restartSource()
            #expect(await pair.source.journalUnreadable)
            #expect(await pair.source.observed.isEmpty)
            #expect(pair.world.guest(on: .source) == .running)
        }
    }

    // MARK: - Fixture

    private func withPair(
        checkingSingleCopy: Bool = true, _ body: (Pair) async throws -> Void
    ) async throws {
        let pair = try Pair()
        await pair.start()
        do { try await body(pair) } catch {
            await pair.stop()
            throw error
        }
        await pair.stop()
        if checkingSingleCopy { #expect(!pair.world.ranTwice, "two copies of the guest ran at once") }
    }

    private struct Settled: Equatable {
        var source: VMMigrationPhase
        var target: VMMigrationPhase
    }

    private final class Pair: @unchecked Sendable {
        let world = FakeWorld()
        let vmId = UUID()
        let volumeId = UUID().uuidString
        /// Replaced only by the test body, between awaits.
        var migrationId = UUID()
        let sourceHost: FakeHost
        let targetHost: FakeHost
        /// Replaced only by the test body, between awaits.
        private(set) var source: LiveMigrationCoordinator
        private(set) var target: LiveMigrationCoordinator
        private let root: String
        private static let sourceID = "spiffe://strato.local/agent/test-agent"
        private static let targetID = "spiffe://strato.local/agent/rogue"

        init() throws {
            let pki = try PinningTestPKI()
            root = "/tmp/lm-\(UUID().uuidString.prefix(8))"
            for side in [FakeWorld.Side.source, .target] {
                try FileManager.default.createDirectory(
                    atPath: "\(root)/\(side)", withIntermediateDirectories: true)
            }
            sourceHost = FakeHost(world, side: .source, svid: pki.agentSVID, socket: "\(root)/out.sock")
            targetHost = FakeHost(world, side: .target, svid: pki.rogueSVID, socket: "\(root)/in.sock")
            source = Self.coordinator(sourceHost, "\(root)/source")
            target = Self.coordinator(targetHost, "\(root)/target")
        }

        private static func coordinator(
            _ host: FakeHost, _ directory: String,
            listenEndpoint: PeerEndpoint? = PeerEndpoint(host: "127.0.0.1", port: 0)
        ) -> LiveMigrationCoordinator {
            var timing = LiveMigrationCoordinator.Timing()
            timing.connectRetry = .milliseconds(20)
            timing.settleRetry = .milliseconds(20)
            timing.suspendedGrace = .milliseconds(200)
            timing.progressInterval = .milliseconds(10)
            timing.reply = .seconds(10)
            var logger = Logger(label: "test.live-migration.\(host.side)")
            logger.logLevel = .critical
            return LiveMigrationCoordinator(
                host: host,
                journal: LiveMigrationJournal(
                    path: directory + "/" + LiveMigrationJournal.fileName, logger: logger),
                listenEndpoint: listenEndpoint,
                group: MultiThreadedEventLoopGroup.singleton, logger: logger, timing: timing)
        }

        func directory(_ side: FakeWorld.Side) -> String { "\(root)/\(side)" }

        func start() async {
            for coordinator in [source, target] {
                await coordinator.loadJournal()
                await coordinator.resume()
            }
        }

        func stop() async {
            targetHost.releaseStart()
            await source.stop()
            await target.stop()
            try? FileManager.default.removeItem(atPath: root)
        }

        func restartSource(peerEndpoint: String? = nil) async throws {
            // An agent that dies does not wait for its calls to come back, and
            // its hypervisor connection goes with it.
            let old = source
            let stopping = Task { await old.stop() }
            source = Self.coordinator(sourceHost, directory(.source))
            await source.loadJournal()
            await stopping.value
            await source.resume()
            if let peerEndpoint { await applySource(.run, endpoint: peerEndpoint) }
        }

        func restartTarget(
            listenEndpoint: PeerEndpoint? = PeerEndpoint(host: "127.0.0.1", port: 0)
        ) async throws {
            await target.stop()
            world.dropIncoming()
            target = Self.coordinator(targetHost, directory(.target), listenEndpoint: listenEndpoint)
            await target.loadJournal()
            await target.resume()
        }

        private(set) var disks: [DesiredVolumeState] = []

        func enableLocalDisk() {
            let id = UUID()
            disks = [
                DesiredVolumeState(
                    volumeId: id, desiredStatus: .present, generation: 1, sizeBytes: 4096,
                    format: "raw", storage: .local)
            ]
            sourceHost.setDisk(id)
            targetHost.setDisk(id)
        }

        func applyTarget(_ directive: VMMigrationDirective, peer: String = Pair.sourceID) async {
            let vm = DesiredVMState(
                vmId: vmId, hypervisorType: .qemu,
                spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil))
                    .withVolumes(targetHost.diskSpecs), desiredStatus: .running,
                generation: 3)
            let entry = DesiredVMMigration.target(
                migrationId: migrationId, directive: directive, peerSPIFFEID: peer, vm: vm, volumes: disks)
            let volumeId = volumeId
            await target.apply([entry], volumeIds: { _ in [volumeId] })
        }

        func applySource(_ directive: VMMigrationDirective, endpoint: String? = nil) async {
            var address = endpoint
            if address == nil { address = try? await targetEndpoint(patience: .milliseconds(50)) }
            var entry = DesiredVMMigration.source(
                migrationId: migrationId, vmId: vmId, directive: directive, peerSPIFFEID: Self.targetID,
                peerEndpoint: address ?? fallbackEndpoint)
            let volumeId = volumeId
            entry.volumes.values = disks
            await source.apply([entry], volumeIds: { _ in [volumeId] })
        }

        /// A closed port, for a source that starts before its target.
        private let fallbackEndpoint = "127.0.0.1:1"

        func targetEndpoint(patience: Duration = .seconds(30)) async throws -> String {
            let deadline = ContinuousClock.now + patience
            while ContinuousClock.now < deadline {
                if let port = await target.boundPort { return "127.0.0.1:\(port)" }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw Timeout(what: "the target's port")
        }

        func assign() async throws {
            await applyTarget(.run)
            await applySource(.run, endpoint: try await targetEndpoint())
        }

        func settled() async throws -> Settled {
            try await wait("both sides to settle") {
                let source = await self.source.observed.first?.phase
                let target = await self.target.observed.first?.phase
                return source?.isSettled == true && target?.isSettled == true
            }
            return Settled(
                source: await source.observed.first?.phase ?? .unspecified,
                target: await target.observed.first?.phase ?? .unspecified)
        }

        /// The guest is paused on the source, and the target has been told to
        /// start it. Before it has been told, losing the source means `absent`.
        func waitForHandOver() async throws {
            try await wait("the hand-over") {
                await self.source.observed.first?.phase == .handedOver && self.world.events.contains(.starting)
            }
        }

        struct Timeout: Error { let what: String }

        func wait(_ what: String, until condition: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(45)
            while ContinuousClock.now < deadline {
                if await condition() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw Timeout(what: what)
        }
    }
}

// MARK: - Fakes

/// The one guest, seen from outside both hosts.
private final class FakeWorld: Sendable {
    enum Side: Sendable { case source, target }
    enum Event: Sendable, Equatable {
        case prepared, paused, starting, arrived, discarded, released
        case memoryStarted, memoryConnected, diskCopied, removedSource, removedTarget, retiredMarker
    }

    static let memoryBytes = 3_000_000

    private struct State {
        var guests: [Side: MigratingGuestPresence] = [.source: .running, .target: .absent]
        var ranTwice = false
        var events: [Event] = []
        var received = 0
    }
    private let state = Mutex(State())

    var ranTwice: Bool { state.withLock { $0.ranTwice } }
    var events: [Event] { state.withLock { $0.events } }
    var receivedBytes: Int { state.withLock { $0.received } }

    func guest(on side: Side) -> MigratingGuestPresence { state.withLock { $0.guests[side] ?? .absent } }

    func place(_ presence: MigratingGuestPresence, on side: Side) {
        state.withLock { state in
            state.guests[side] = presence
            let executing = state.guests.values.filter { $0 == .running || $0 == .sending }
            if executing.count > 1 { state.ranTwice = true }
        }
    }

    func record(_ event: Event) { state.withLock { $0.events.append(event) } }
    func receive(_ count: Int) { state.withLock { $0.received += count } }

    /// libvirt removes an incoming guest when its connection goes away.
    func dropIncoming() {
        state.withLock { if $0.guests[.target] == .suspended { $0.guests[.target] = .absent } }
    }
}

private struct FakeFailure: Error, LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

private final class FakeHost: LiveMigrationHost {
    struct Faults {
        var preparation: String?
        var onPrepare: (@Sendable () async -> Void)?
        var onLane: (@Sendable () -> Void)?
        var closed = 0
        var sendFails = false
        var sendStalls = false
        var startFails = false
        var startStalls = false
        var closingFails = false
        var discardingFails = false
        var discardAttempts = 0
    }

    let world: FakeWorld
    let side: FakeWorld.Side
    private let svid: X509SVID
    private let socket: String
    private let faults = Mutex(Faults())

    init(_ world: FakeWorld, side: FakeWorld.Side, svid: X509SVID, socket: String) {
        self.world = world
        self.side = side
        self.svid = svid
        self.socket = socket
    }

    var current: (sendFails: Bool, sendStalls: Bool, startFails: Bool, startStalls: Bool) {
        faults.withLock { ($0.sendFails, $0.sendStalls, $0.startFails, $0.startStalls) }
    }
    func failPreparation(_ reason: String) { faults.withLock { $0.preparation = reason } }
    func onPrepare(_ body: @escaping @Sendable () async -> Void) { faults.withLock { $0.onPrepare = body } }
    func onLane(_ body: @escaping @Sendable () -> Void) { faults.withLock { $0.onLane = body } }
    var closed: Int { faults.withLock { $0.closed } }
    func failSend() { faults.withLock { $0.sendFails = true } }
    func stallSend() { faults.withLock { $0.sendStalls = true } }
    func failStart() { faults.withLock { $0.startFails = true } }
    func stallStart() { faults.withLock { $0.startStalls = true } }
    func releaseStart() { faults.withLock { $0.startStalls = false } }
    func failDiscarding(_ fails: Bool) { faults.withLock { $0.discardingFails = fails } }
    var discardAttempts: Int { faults.withLock { $0.discardAttempts } }
    func failClosing(once: Bool) { faults.withLock { $0.closingFails = once } }

    func currentSVID() async throws -> X509SVID { svid }
    func waitForVMLane(_ vmId: String) async { faults.withLock { $0.onLane }?() }
    func guestPresence(_ vmId: String) async throws -> MigratingGuestPresence { world.guest(on: side) }

    private let localID = Mutex<UUID?>(nil)
    func setDisk(_ id: UUID) { localID.withLock { $0 = id } }
    var diskSpecs: [VolumeSpec] {
        localID.withLock { $0.map { [VolumeSpec(volumeId: $0, deviceName: .disk(0))] } ?? [] }
    }

    func prepareLocalSource(_ disk: MigrationDisk, vmId: String, move: UUID) async throws {}
    func finishLocalDisk(_ disk: MigrationDisk, move: UUID, remove: Bool, source: Bool) async throws {
        if remove {
            world.record(side == .source ? .removedSource : .removedTarget)
        } else {
            world.record(.retiredMarker)
        }
    }

    func beginOutgoing(migrationId: UUID, vmId: String) async throws -> any OutgoingMigration {
        FakeOutgoing(
            host: self, socketPath: socket,
            offer: LiveMigrationOffer(
                migrationId: migrationId, vmId: vmId, domainXML: "<domain/>", persistentXML: "<domain/>",
                cookie: Data("begin".utf8), vmDirectory: "/vms/a", chassisName: "chassis-a", cpuFeatures: [],
                entry: VMManifestEntry(
                    hypervisorType: .qemu,
                    spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)).withVolumes(diskSpecs)),
                seedISO: nil))
    }
    func resumeGuest(_ vmId: String) async throws { world.place(.running, on: side) }
    func releaseGuest(_ vmId: String) async throws {
        world.place(.absent, on: side)
        world.record(.released)
    }

    func canReceive(_ vmId: String) async throws -> Bool { world.guest(on: side) == .absent }
    func prepareIncoming(_ desired: DesiredVMMigration, offer: LiveMigrationOffer) async throws
        -> any IncomingMigration
    {
        let (failure, hook) = faults.withLock { ($0.preparation, $0.onPrepare) }
        await hook?()
        if let failure { throw FakeFailure(text: failure) }
        let incoming = try await FakeIncoming(host: self, socketPath: socket)
        world.place(.suspended, on: side)
        world.record(.prepared)
        return incoming
    }
    func guestArrived(_ vmId: String) async { world.record(.arrived) }
    func discardIncoming(_ vmId: String) async throws {
        let fails = faults.withLock { faults in
            faults.discardAttempts += 1
            return faults.discardingFails
        }
        if fails { throw FakeFailure(text: "still busy") }
        world.place(.absent, on: side)
        world.record(.discarded)
    }
    func migrationClosed(_ record: LiveMigrationRecord) async throws {
        let fails = faults.withLock { faults in
            defer { faults.closingFails = false }
            return faults.closingFails
        }
        if fails { throw FakeFailure(text: "still busy") }
        faults.withLock { $0.closed += 1 }
    }
    func liveMigrationsDidChange() async {}
}

/// QEMU's sending half: connects to the relay and writes the guest's memory.
private struct FakeOutgoing: OutgoingMigration {
    let host: FakeHost
    let socketPath: String
    let offer: LiveMigrationOffer
    var diskSocket: String? { host.diskSpecs.isEmpty ? nil : socketPath + ".nbd" }

    func perform(accepted: LiveMigrationAcceptance) async throws -> Data {
        #expect(accepted.cookie == Data("prepare".utf8))
        if let diskSocket {
            let disk = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(unixDomainSocketPath: diskSocket) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                    }
                }
            try await disk.executeThenClose { _, outbound in
                try await outbound.write(ByteBuffer(repeating: 0x7A, count: 4096))
                try await disk.channel.writeAndFlush(ByteBuffer()).get()
            }
        }
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(unixDomainSocketPath: socketPath) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        host.world.place(.sending, on: host.side)
        do {
            try await channel.executeThenClose { _, outbound in
                host.world.record(.memoryStarted)
                try await outbound.write(ByteBuffer(repeating: 0x42, count: FakeWorld.memoryBytes / 2))
                // libvirt's call is not cancellable; it ends with the job or
                // with the socket.
                while host.current.sendStalls {
                    guard channel.channel.isActive else { throw FakeFailure(text: "socket closed") }
                    try? await Task.sleep(for: .milliseconds(5))
                    if Task.isCancelled { await Task.yield() }
                }
                if host.current.sendFails { throw FakeFailure(text: "migration failed") }
                try await outbound.write(ByteBuffer(repeating: 0x42, count: FakeWorld.memoryBytes / 2))
                // NIO drops what is still queued when a channel closes; QEMU
                // has written everything before it does.
                try await channel.channel.writeAndFlush(ByteBuffer()).get()
            }
        } catch {
            host.world.place(.running, on: host.side)
            throw error
        }
        host.world.place(.suspended, on: host.side)
        host.world.record(.paused)
        return Data("perform".utf8)
    }
    func progress() async -> LiveMigrationProgress? {
        switch host.world.guest(on: host.side) {
        case .sending: LiveMigrationProgress(transferredBytes: 1, remainingBytes: 2, downtimeMs: 300)
        case .suspended: LiveMigrationProgress(transferredBytes: 3, remainingBytes: 0, downtimeMs: 22)
        default: nil
        }
    }
    func confirm(moved: Bool, cookie: Data) async throws {
        host.world.place(moved ? .absent : .running, on: host.side)
    }
    func close() async {}
}

/// QEMU's receiving half: listens, reads to the end, starts when told to.
private final class FakeIncoming: IncomingMigration {
    let host: FakeHost
    let socketPath: String
    let acceptance = LiveMigrationAcceptance(
        cookie: Data("prepare".utf8), domainXML: "<domain/>", persistentXML: "<domain/>")
    private let reading: Task<Int, any Error>
    private let diskReading: Task<Int, any Error>?
    var diskSocket: String? { diskReading == nil ? nil : socketPath + ".nbd" }

    init(host: FakeHost, socketPath: String) async throws {
        self.host = host
        self.socketPath = socketPath
        reading = try await Self.read(socketPath) { host.world.record(.memoryConnected) }
        diskReading = host.diskSpecs.isEmpty ? nil : try await Self.read(socketPath + ".nbd")
    }

    private static func read(
        _ socketPath: String, connected: @escaping @Sendable () -> Void = {}
    ) async throws -> Task<Int, any Error> {
        unlink(socketPath)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(unixDomainSocketPath: socketPath) { channel in
                channel.eventLoop.makeCompletedFuture { try AcceptedConnection(wrapping: channel) }
            }
        return Task {
            try await server.executeThenClose { accepted in
                for try await connection in accepted {
                    connected()
                    return try await connection.claim().executeThenClose { inbound, _ in
                        var count = 0
                        for try await chunk in inbound { count += chunk.readableBytes }
                        return count
                    }
                }
                return 0
            }
        }
    }

    func finish(succeeded: Bool, cookie: Data) async throws -> Data {
        host.world.record(.starting)
        while host.current.startStalls { try? await Task.sleep(for: .milliseconds(5)) }
        guard succeeded else {
            host.world.place(.absent, on: host.side)
            throw FakeFailure(text: "the source gave up")
        }
        #expect(cookie == Data("perform".utf8))
        if let diskReading {
            #expect(try await diskReading.value == 4096)
            host.world.record(.diskCopied)
        }
        let count = try await reading.value
        host.world.receive(count)
        if host.current.startFails {
            host.world.place(.absent, on: host.side)
            throw FakeFailure(text: "could not start")
        }
        host.world.place(.running, on: host.side)
        return Data("finish".utf8)
    }
    func close() async {
        diskReading?.cancel()
        reading.cancel()
        host.world.dropIncoming()
    }
}
