import Foundation
import Libvirt
import Logging
import NIOCore
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared
import Synchronization

/// Carries out the live migrations the control plane names (STR-13, ADR 0015).
///
/// ## The one rule
///
/// A guest may execute on at most one host. Everything here follows from three
/// statements about who may start it:
///
/// - The **target** starts the guest at most once, as part of the hand-over,
///   and from then on says `arrived`. If it gives up first it says `absent`,
///   and never starts a guest under that migration id afterwards.
/// - The **source** resumes a guest it handed over only after the target, over
///   the authenticated link, or the control plane on the target's word, has
///   said `absent`. Silence is not an answer: a source that cannot reach the
///   target keeps the guest paused.
/// - **Reconciliation** touches neither copy while a record exists here
///   (`LiveMigrationFreeze`).
///
/// ## Restarts
///
/// `LiveMigrationJournal` is written before each step that would be misread
/// without it. After a restart the hypervisor says where the guest is and the
/// journal says what that means.
actor LiveMigrationCoordinator {
    struct Timing: Sendable {
        /// How long the source keeps dialing a target that is not listening
        /// yet. The two agents learn about a migration independently.
        var connectPatience: Duration = .seconds(180)
        var connectRetry: Duration = .seconds(2)
        var preparation: Duration = .seconds(180)
        var reply: Duration = .seconds(60)
        /// Pause between attempts to settle something that did not answer.
        var settleRetry: Duration = .seconds(5)
        /// How long the target waits for its hypervisor to finish with a
        /// suspended guest that has no migration left, before removing it.
        var suspendedGrace: Duration = .seconds(30)
        var progressInterval: Duration = .seconds(2)
    }

    private let host: any LiveMigrationHost
    private let journal: LiveMigrationJournal
    /// Nil while this host cannot receive.
    private var listenEndpoint: PeerEndpoint?
    private let group: any EventLoopGroup
    private let logger: Logger
    private let timing: Timing

    private var records: [UUID: LiveMigrationRecord] = [:]
    private var desired: [UUID: DesiredVMMigration] = [:]
    /// One worker per migration, so its steps never interleave.
    private var workers: [UUID: Task<Void, Never>] = [:]
    /// The source's attempt, separate from its worker so that a cancel can end
    /// the attempt and leave the worker to find out what became of the guest.
    private var attempts: [UUID: Task<Void, any Error>] = [:]
    private var closeRelays: [UUID: @Sendable () -> Void] = [:]
    private var diskStreams: Set<UUID> = []
    private var incoming: [UUID: any IncomingMigration] = [:]
    private var listener: Task<Void, Never>?
    /// What `listener` listens on.
    private var servedEndpoint: PeerEndpoint?
    private var stopped = false
    /// Why the journal could not be read, if it could not.
    private(set) var journalFailure: String?
    var journalUnreadable: Bool { journalFailure != nil }
    /// Tells tests which port an ephemeral listener got.
    private(set) var boundPort: Int?

    init(
        host: any LiveMigrationHost, journal: LiveMigrationJournal, listenEndpoint: PeerEndpoint? = nil,
        group: any EventLoopGroup, logger: Logger, timing: Timing = Timing()
    ) {
        self.host = host
        self.journal = journal
        self.listenEndpoint = listenEndpoint
        self.group = group
        self.logger = logger
        self.timing = timing
    }

    // MARK: - What the rest of the agent asks

    /// Reads the journal. Runs before the first reconciliation, so a guest that
    /// was handed over is never mistaken for one that needs a boot.
    func loadJournal() {
        switch journal.load() {
        case .loaded(let loaded):
            records = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        case .unreadable(let reason):
            journalFailure = reason
        }
    }

    /// Picks up whatever the previous process was in the middle of.
    func resume() {
        updateListener()
        for record in records.values where !record.phase.isSettled {
            // A source that had not begun waits to be told again.
            if record.role == .source, record.phase == .preparing { continue }
            startWorker(record.id)
        }
    }

    func stop() async {
        stopped = true
        listener?.cancel()
        attempts.values.forEach { $0.cancel() }
        workers.values.forEach { $0.cancel() }
        for worker in workers.values { await worker.value }
        await listener?.value
    }

    /// Replaces the address to listen on. A listener on the old one closes, as
    /// soon as no guest is arriving through it. Nil keeps an open listener until
    /// its migrations are over: a source may still have to ask what became of
    /// its guest.
    func setListenEndpoint(_ endpoint: PeerEndpoint?) {
        listenEndpoint = endpoint
        updateListener()
    }

    func localDisk(for move: UUID) -> MigrationDisk? { records[move]?.localDisk }

    var freeze: LiveMigrationFreeze {
        LiveMigrationFreeze(
            vmIds: Set(records.values.map(\.vmId)), volumeIds: Set(records.values.flatMap(\.volumeIds)))
    }

    /// Guests that are on their way here but are not this host's to report.
    var unarrivedVMs: Set<String> {
        Set(
            records.values.filter {
                $0.role == .target && $0.phase != .arrived && !($0.phase.isSettled && $0.supersededBy != nil)
            }.map(\.vmId))
    }

    /// Only the current target's durable running verdict can stand in for
    /// adoption while the migration still freezes normal reconciliation.
    func localArrival(for vmId: String) -> LiveMigrationRecord? {
        guard !journalUnreadable else { return nil }
        let current = records.values.filter { $0.vmId == vmId && $0.supersededBy == nil }
        guard current.count == 1, let record = current.first,
            record.role == .target, record.phase == .arrived, record.localDisk != nil
        else { return nil }
        return record
    }

    var observed: [ObservedVMMigration] {
        records.values.sorted { $0.id.uuidString < $1.id.uuidString }.map(\.observed)
    }

    // MARK: - Desired state

    /// Level-triggered: the full set this agent takes part in.
    func apply(_ migrations: [DesiredVMMigration], volumeIds: (DesiredVMMigration) -> [String]) async {
        guard !stopped, !journalUnreadable else { return }
        var listed: Set<UUID> = []
        for entry in migrations {
            guard let record = LiveMigrationRecord(entry, volumeIds: volumeIds(entry)) else {
                logger.warning("Ignoring a live migration this agent cannot read")
                continue
            }
            listed.insert(record.id)
            desired[record.id] = entry
            if records[record.id] == nil {
                for earlier in records.values where earlier.vmId == record.vmId {
                    records[earlier.id]?.supersededBy = record.id
                }
                records[record.id] = record
                logger.info("Taking part in a live migration", metadata: metadata(record))
            } else if let disk = record.localDisk, records[record.id]?.localDisk != disk {
                // A target may have received a placeholder before its VM was
                // projectable. A plan may only be installed before prepare.
                guard records[record.id]?.phase == .preparing, workers[record.id] == nil,
                    records[record.id]?.localDisk == nil
                else {
                    journalFailure = "local migration assignment changed"
                    return
                }
                records[record.id] = record
            } else if let endpoint = record.peerEndpoint {
                records[record.id]?.peerEndpoint = endpoint
            }
        }

        for record in Array(records.values) where !listed.contains(record.id) {
            // The control plane no longer wants this migration. A side that has
            // not settled still owes its guest an answer first.
            desired[record.id] = nil
            if record.phase.isSettled {
                do {
                    // The next assignment may arrive in the very sync that
                    // closes this one. Retire its private marker before the
                    // next worker inspects the managed disk directory.
                    if let disk = record.localDisk, record.phase == .arrived || record.phase == .retained {
                        try await host.finishLocalDisk(
                            disk, move: record.id, remove: false, source: record.role == .source)
                    }
                    // Ports, unlike the marker, belong to the VM. Defer
                    // their cleanup while another migration owns them.
                    let isShared = records.values.contains {
                        $0.vmId == record.vmId && $0.id != record.id && (listed.contains($0.id) || !$0.phase.isSettled)
                    }
                    if isShared { continue }
                    try await host.migrationClosed(record)
                    records[record.id] = nil
                } catch {
                    logger.warning("Could not close a live migration yet", metadata: metadata(record, error))
                }
            }
        }
        persistBestEffort()
        updateListener()
        for record in records.values where !record.phase.isSettled { advance(record.id) }
    }

    private func directive(_ id: UUID) -> VMMigrationDirective { desired[id]?.directive ?? .cancel }

    /// Makes sure someone is working on the migration, and that they know if it
    /// has been called off.
    private func advance(_ id: UUID) {
        guard let record = records[id], !record.phase.isSettled else { return }
        if directive(id) != .run {
            if record.role == .source, let attempt = attempts[id] {
                switch record.phase {
                case .preparing: attempt.cancel()
                // Let the hypervisor call end by itself: its answer is the
                // best evidence there is of where the guest went.
                case .transferring: closeRelays[id]?()
                default: break
                }
            }
            // Also while the guest's place is still being prepared: it must not
            // be accepted afterwards. Settling does not stop for this.
            if record.role == .target { workers[id]?.cancel() }
        }
        // A target with nothing to undo works only when its peer calls.
        if record.role == .target, record.phase == .preparing, directive(id) == .run { return }
        startWorker(id)
    }

    private func startWorker(_ id: UUID) {
        guard !stopped, workers[id] == nil, let record = records[id] else { return }
        workers[id] = Task {
            switch record.role {
            case .source: await runSource(id)
            case .target: await settleTarget(id, reason: nil)
            }
            workers[id] = nil
            updateListener()
        }
    }

    // MARK: - Source

    private func runSource(_ id: UUID) async {
        guard let vmId = records[id]?.vmId else { return }
        await host.waitForVMLane(vmId)

        if records[id]?.phase == .preparing, directive(id) == .run {
            let attempt = Task { try await self.attemptTransfer(id) }
            attempts[id] = attempt
            do {
                try await withTaskCancellationHandler {
                    try await attempt.value
                } onCancel: {
                    attempt.cancel()
                }
            } catch {
                note(id, error)
            }
            attempts[id] = nil
        }

        while let record = records[id], !record.phase.isSettled, !Task.isCancelled {
            do {
                if try await settleSource(record) { break }
            } catch {
                logger.warning("Could not settle a live migration yet", metadata: metadata(record, error))
            }
            try? await Task.sleep(for: timing.settleRetry)
        }
    }

    /// Finds out where the guest is and acts on it. False means nobody can say
    /// yet, and the guest stays as it is.
    private func settleSource(_ record: LiveMigrationRecord) async throws -> Bool {
        let id = record.id
        if record.localDisk != nil, record.phase == .handedOver,
            directive(id) != .releaseSource, directive(id) != .keepSource
        {
            return false
        }
        if directive(id) == .releaseSource {
            try await release(id)
            return true
        }
        // A journal entry cannot identify the domain's current job. After a
        // restart our relay is gone. Wait for any remaining job to settle.
        switch try await host.guestPresence(record.vmId) {
        case .sending:
            // Until the hypervisor has given up, the guest may still leave.
            return false
        case .running:
            try transition(id, to: .retained)
            return true
        case .stopped, .absent:
            // A host restart can lose the paused guest but leave its persistent
            // definition. Neither state tells us whether the target started it.
            // Keep the manifest and fence until the control plane decides.
            if record.phase == .preparing {
                note(id, LiveMigrationError.notEligible("the VM is not running on this host"))
                try transition(id, to: .retained)
            } else if directive(id) == .keepSource {
                // No guest to resume. Ordinary reconciliation can recover it
                // here once the migration ends.
                try transition(id, to: .retained)
            } else {
                return false
            }
            return true
        case .suspended:
            guard record.phase != .preparing else {
                note(id, LiveMigrationError.notEligible("the VM is paused"))
                try transition(id, to: .retained)
                return true
            }
            if record.phase != .handedOver { try transition(id, to: .handedOver) }
            if directive(id) == .keepSource {
                try await host.resumeGuest(record.vmId)
                try transition(id, to: .retained)
                return true
            }
            if record.localDisk != nil { return false }
            switch try await askTarget(record) {
            case .running:
                try await release(id)
                return true
            case .absent(let reason):
                if records[id]?.lastError == nil, let reason { records[id]?.lastError = reason }
                try await host.resumeGuest(record.vmId)
                try transition(id, to: .retained)
                return true
            case .undecided:
                return false
            }
        }
    }

    private func release(_ id: UUID) async throws {
        guard let vmId = records[id]?.vmId else { return }
        if records[id]?.localDisk != nil {
            guard directive(id) == .releaseSource else { throw LiveMigrationError.unexpectedMessage }
            switch try await host.guestPresence(vmId) {
            case .running, .sending: throw LiveMigrationError.notEligible("source guest still executing")
            case .suspended, .stopped, .absent: break
            }
        }
        try await host.releaseGuest(vmId)
        if let disk = records[id]?.localDisk {
            try await host.finishLocalDisk(disk, move: id, remove: true, source: true)
        }
        records[id]?.lastError = nil
        try transition(id, to: .released)
    }

    private func askTarget(_ record: LiveMigrationRecord) async throws -> LiveMigrationOutcome {
        guard let endpoint = record.peerEndpoint else { return .undecided }
        let timing = timing
        return try await SPIFFEPeerLink.dial(
            PeerEndpoint(parsing: endpoint), expectedPeer: record.peerSPIFFEID, svid: host.currentSVID(),
            on: group, logger: logger
        ) { stream in
            try await stream.send(LiveMigrationEnvelope(.status(migrationId: record.id)).encoded())
            guard case .outcome(let outcome) = try await Self.reply(on: stream, within: timing.preparation) else {
                throw LiveMigrationError.unexpectedMessage
            }
            return outcome
        }
    }

    private func attemptTransfer(_ id: UUID) async throws {
        let deadline = ContinuousClock.now + timing.connectPatience
        while true {
            // Read again each time: the target may have moved its endpoint.
            guard let record = records[id], let endpointText = record.peerEndpoint else {
                throw LiveMigrationError.notEligible("the target has no live-migration endpoint")
            }
            let endpoint = try PeerEndpoint(parsing: endpointText)
            let progress = AttemptProgress()
            do {
                try await SPIFFEPeerLink.dial(
                    endpoint, expectedPeer: record.peerSPIFFEID, svid: host.currentSVID(), on: group, logger: logger
                ) { control in
                    try await self.transfer(record, endpoint: endpoint, control: control, progress: progress)
                }
                return
            } catch {
                try Task.checkCancellation()
                // Until the offer is out, nothing has happened on either host.
                guard !progress.isCommitted, ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: timing.connectRetry)
            }
        }
    }

    private func transfer(
        _ record: LiveMigrationRecord, endpoint: PeerEndpoint, control: SPIFFEPeerStream, progress: AttemptProgress
    ) async throws {
        let id = record.id
        guard directive(id) == .run else { throw LiveMigrationError.cancelled }
        // The TLS handshake is only over once the peer has answered something.
        try await control.send(LiveMigrationEnvelope(.status(migrationId: id)).encoded())
        switch try await Self.reply(on: control, within: timing.reply) {
        case .outcome(.undecided): break  // expecting the offer
        case .outcome(.absent(let reason)):
            progress.commit()
            throw LiveMigrationError.refusedByTarget(reason ?? "it has already given up on this migration")
        default: throw LiveMigrationError.unexpectedMessage
        }

        progress.commit()
        // A nonzero libvirt job type alone cannot identify the operation.
        // Refuse before offering anything or becoming eligible to abort a job.
        guard try await host.guestPresence(record.vmId) == .running else {
            throw LiveMigrationError.notEligible("the VM is not running without an active job")
        }
        try Task.checkCancellation()
        if let disk = record.localDisk {
            try await host.prepareLocalSource(disk, vmId: record.vmId, move: id)
        }
        let outgoing = try await host.beginOutgoing(migrationId: id, vmId: record.vmId)
        do {
            try await transfer(record, endpoint: endpoint, control: control, outgoing: outgoing)
            await outgoing.close()
        } catch {
            await outgoing.close()
            throw error
        }
    }

    private func transfer(
        _ record: LiveMigrationRecord, endpoint: PeerEndpoint, control: SPIFFEPeerStream,
        outgoing: any OutgoingMigration
    ) async throws {
        let id = record.id
        try await control.send(LiveMigrationEnvelope(.offer(outgoing.offer)).encoded())
        let acceptance: LiveMigrationAcceptance
        switch try await Self.reply(on: control, within: timing.preparation) {
        case .accepted(let accepted): acceptance = accepted
        case .refused(let reason): throw LiveMigrationError.refusedByTarget(reason)
        default: throw LiveMigrationError.unexpectedMessage
        }
        try Task.checkCancellation()
        guard directive(id) == .run else { throw LiveMigrationError.cancelled }

        // On disk before the guest can leave: a paused VM found after a
        // restart must never look like one that only needs resuming.
        try transition(id, to: .transferring)
        let cookie: Data
        do {
            cookie = try await send(record, endpoint: endpoint, outgoing: outgoing, accepted: acceptance)
        } catch {
            // The guest never left. Tell both sides' hypervisors, so neither
            // has to wait for a connection to drop.
            try? await control.send(LiveMigrationEnvelope(.finish(succeeded: false, cookie: Data())).encoded())
            try? await outgoing.confirm(moved: false, cookie: Data())
            throw error
        }

        try transition(id, to: .handedOver)
        try await control.send(LiveMigrationEnvelope(.finish(succeeded: true, cookie: cookie)).encoded())
        // Not before the target knows: the guest stands still until then.
        if let progress = await outgoing.progress() { self.record(progress, for: id) }
        guard case .outcome(let outcome) = try await Self.reply(on: control, within: timing.reply) else {
            throw LiveMigrationError.unexpectedMessage
        }
        switch outcome {
        case .running(let cookie):
            // Best effort: `release` removes whatever this leaves.
            try? await outgoing.confirm(moved: true, cookie: cookie)
            if record.localDisk == nil { try await release(id) }
        case .absent(let reason):
            try await outgoing.confirm(moved: false, cookie: Data())
            throw LiveMigrationError.refusedByTarget(reason ?? "it could not start the VM")
        case .undecided:
            return
        }
    }

    /// Close only this migration's data connection on cancellation. A
    /// domain-wide abort could race a new job even after checking job stats.
    private func registerRelay(_ close: @escaping @Sendable () -> Void, for id: UUID) throws {
        guard directive(id) == .run else { throw LiveMigrationError.cancelled }
        let previous = closeRelays[id]
        closeRelays[id] = {
            previous?()
            close()
        }
    }

    /// Runs the source hypervisor's send and the relay that carries it.
    private func send(
        _ record: LiveMigrationRecord, endpoint: PeerEndpoint, outgoing: any OutgoingMigration,
        accepted: LiveMigrationAcceptance
    ) async throws -> Data {
        let (group, logger, timing) = (group, logger, timing)
        let svid = try await host.currentSVID()
        guard (record.localDisk != nil) == (outgoing.diskSocket != nil) else {
            throw LiveMigrationError.unexpectedMessage
        }
        let (listening, signal) = AsyncStream.makeStream(of: Void.self)
        enum Step: Sendable {
            case relayed
            case sent(cookie: Data)
        }
        let watcher = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: timing.progressInterval)
                if var progress = await outgoing.progress() {
                    progress.downtimeMs = nil
                    self.record(progress, for: record.id)
                }
            }
        }
        defer {
            watcher.cancel()
            closeRelays[record.id] = nil
        }
        return try await withThrowingTaskGroup(of: Step.self) { tasks in
            let paths = [outgoing.socketPath] + (outgoing.diskSocket.map { [$0] } ?? [])
            let count = paths.count
            for (index, path) in paths.enumerated() {
                tasks.addTask {
                    do {
                        try await SPIFFEPeerLink.dial(
                            endpoint, expectedPeer: record.peerSPIFFEID, svid: svid, on: group, logger: logger
                        ) { stream in
                            let message: LiveMigrationMessage =
                                index == 0
                                ? .stream(migrationId: record.id) : .diskStream(migrationId: record.id)
                            try await stream.send(LiveMigrationEnvelope(message).encoded())
                            guard case .streamReady = try await Self.reply(on: stream, within: timing.reply) else {
                                throw LiveMigrationError.unexpectedMessage
                            }
                            try await self.registerRelay(stream.closeConnection, for: record.id)
                            try await SPIFFEPeerLink.relayAccepted(
                                at: path,
                                peer: stream, on: group, listening: { signal.yield() })
                        }
                        return .relayed
                    } catch {
                        signal.finish()
                        throw error
                    }
                }
            }
            tasks.addTask {
                var ready = listening.makeAsyncIterator()
                for _ in 0..<count {
                    guard await ready.next() != nil else { throw SPIFFEPeerLinkError.closed }
                }
                return .sent(cookie: try await outgoing.perform(accepted: accepted))
            }
            defer { tasks.cancelAll() }

            // Both have to end well. The hypervisor is done when it has written
            // the last byte, which may still be on its way through the relay.
            var relayed = 0
            var result: Data?
            while let step = try await tasks.next() {
                switch step {
                case .relayed: relayed += 1
                case .sent(let cookie):
                    result = cookie
                    tasks.addTask {
                        try await Task.sleep(for: timing.reply)
                        throw SPIFFEPeerLinkError.timedOut("the guest's last memory to reach the target")
                    }
                }
                if relayed == count, let result { return result }
            }
            throw LiveMigrationError.unexpectedMessage
        }
    }

    private func record(_ progress: LiveMigrationProgress, for id: UUID) {
        records[id]?.transferredBytes = progress.transferredBytes
        records[id]?.remainingBytes = progress.remainingBytes
        if let downtime = progress.downtimeMs { records[id]?.downtimeMs = downtime }
    }

    // MARK: - Target

    /// The port is open only while some migration is expected here.
    private func updateListener() {
        let needed = !stopped && records.values.contains { $0.role == .target }
        let wanted = needed ? listenEndpoint ?? servedEndpoint : nil
        guard wanted != servedEndpoint else { return }
        // A guest may be arriving, or about to, through the one that is open.
        // This runs again once it has.
        let isInUse = listener != nil && workers.keys.contains { records[$0]?.role == .target }
        guard !needed || !isInUse else { return }
        listener?.cancel()
        listener = nil
        boundPort = nil
        servedEndpoint = wanted
        guard let wanted else { return }
        let peers = SPIFFEPeerListener(
            endpoint: wanted, on: group, logger: logger,
            identity: { [host] in try await host.currentSVID() },
            expectedPeers: { [weak self] in await self?.expectedPeers ?? [] })
        let serve: @Sendable (SPIFFEPeerStream) async -> Void = { [weak self] in await self?.serve($0) }
        let bound: @Sendable (Int) async -> Void = { [weak self] in await self?.setBoundPort($0) }
        listener = Task { [logger, timing] in
            while !Task.isCancelled {
                do {
                    try await peers.run(onBound: bound, handler: serve)
                } catch {
                    guard !Task.isCancelled else { return }
                    logger.error(
                        "Cannot listen for incoming live migrations",
                        metadata: [
                            "endpoint": .string(wanted.description),
                            "error": .string(String(describing: error)),
                        ])
                }
                try? await Task.sleep(for: timing.settleRetry)
            }
        }
    }

    private func setBoundPort(_ port: Int) { boundPort = port }

    private var expectedPeers: Set<String> {
        Set(records.values.filter { $0.role == .target }.map(\.peerSPIFFEID))
    }

    /// One inbound connection. The handshake proved the peer is *a* source this
    /// host expects; each message still has to name a migration of that peer.
    private func serve(_ stream: SPIFFEPeerStream) async {
        do {
            // A peer that connects has something to say.
            var first: LiveMigrationMessage? = try await Self.reply(on: stream, within: timing.reply)
            while !Task.isCancelled {
                let message: LiveMigrationMessage
                if let opening = first.take() {
                    message = opening
                } else {
                    message = try LiveMigrationEnvelope.decode(await stream.receive())
                }
                let peer = try await stream.peerSPIFFEID()
                switch message {
                case .status(let id):
                    let outcome = try await outcome(id, askedBy: peer)
                    try await stream.send(LiveMigrationEnvelope(.outcome(outcome)).encoded())
                case .offer(let offer):
                    await receive(offer, from: peer, control: stream)
                    return
                case .diskStream(let id):
                    guard let path = incoming[id]?.diskSocket, records[id]?.peerSPIFFEID == peer,
                        records[id]?.phase == .transferring, records[id]?.localDisk != nil,
                        diskStreams.insert(id).inserted
                    else { throw LiveMigrationError.unexpectedMessage }
                    try await stream.send(LiveMigrationEnvelope(.streamReady).encoded())
                    try await SPIFFEPeerLink.relayConnected(to: path, peer: stream, on: group)
                    return
                case .stream(let id):
                    guard let session = incoming[id], records[id]?.peerSPIFFEID == peer,
                        records[id]?.phase == .transferring
                    else { throw LiveMigrationError.unexpectedMessage }
                    try await stream.send(LiveMigrationEnvelope(.streamReady).encoded())
                    if session.diskSocket != nil {
                        // QEMU can block its NBD server waiting for the migration header.
                        // Libvirt sends that header only after the disk mirror is ready.
                        try await stream.waitForRelayData()
                        guard incoming[id] != nil, records[id]?.phase == .transferring else {
                            throw LiveMigrationError.unexpectedMessage
                        }
                    }
                    try await SPIFFEPeerLink.relayConnected(to: session.socketPath, peer: stream, on: group)
                    return
                default:
                    throw LiveMigrationError.unexpectedMessage
                }
            }
        } catch SPIFFEPeerLinkError.closed {
        } catch {
            logger.debug("Ended a migration connection", metadata: ["error": .string(String(describing: error))])
        }
    }

    /// Answers a source that holds no session with this host. If this host
    /// still thinks there is one, the source has lost it, so it is ended first
    /// and the answer describes what is left.
    private func outcome(_ id: UUID, askedBy peer: String) async throws -> LiveMigrationOutcome {
        // Hanging up makes a source that is ahead of this host's own desired
        // state try again.
        guard let record = records[id], record.role == .target, record.peerSPIFFEID == peer else {
            throw LiveMigrationError.unexpectedMessage
        }
        if let worker = workers[id] {
            worker.cancel()
            await worker.value
        }
        switch records[id]?.phase {
        case .arrived: return .running(cookie: Data())
        case .absent: return .absent(reason: records[id]?.lastError)
        default: return .undecided
        }
    }

    private func receive(_ offer: LiveMigrationOffer, from peer: String, control: SPIFFEPeerStream) async {
        let id = offer.migrationId
        guard let record = records[id], record.role == .target, record.peerSPIFFEID == peer,
            record.vmId == offer.vmId, record.phase == .preparing, workers[id] == nil, !stopped,
            directive(id) == .run, let assignment = desired[id]
        else {
            try? await control.send(
                LiveMigrationEnvelope(.refused(reason: "this host does not expect that migration")).encoded())
            return
        }
        let worker = Task {
            await runTarget(id, assignment: assignment, offer: offer, control: control)
            workers[id] = nil
            // For an address that changed while the guest was arriving.
            updateListener()
        }
        workers[id] = worker
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Validate the entire disk set before journaling anything that would
    /// authorize cleanup. The offer comes from a peer, not desired state.
    static func checkDisks(
        requested: [VolumeSpec], states: [DesiredVolumeState], offered: [VolumeSpec],
        localDisk: MigrationDisk? = nil
    ) throws {
        func identities(_ values: [String]) throws -> Set<UUID> {
            var ids: Set<UUID> = []
            for value in values {
                guard let id = UUID(uuidString: value), ids.insert(id).inserted else {
                    throw LiveMigrationError.notEligible("invalid or repeated migration volume")
                }
            }
            return ids
        }
        let expected = try identities(requested.map(\.volumeID))
        guard try identities(states.map(\.volumeID)) == expected,
            try identities(offered.map(\.volumeID)) == expected
        else {
            throw LiveMigrationError.notEligible("migration volumes differ from the VM's disks")
        }
        for state in states {
            if let localDisk, MigrationDisk(state) == localDisk { continue }
            guard state.desiredStatus == .present, case .ceph = state.storage.value else {
                throw LiveMigrationError.notEligible("migration requires shared Ceph volumes")
            }
        }
    }

    private func runTarget(
        _ id: UUID, assignment: DesiredVMMigration, offer: LiveMigrationOffer, control: SPIFFEPeerStream
    ) async {
        var cookie = Data()
        var failure: (any Error)?
        var accepted = false
        do {
            // An earlier sync may have queued a create for this VM. It has to
            // happen before the question, not after the answer.
            await host.waitForVMLane(offer.vmId)
            guard try await host.canReceive(offer.vmId) else {
                throw LiveMigrationError.notEligible("the target host already has a VM with this id")
            }
            try Task.checkCancellation()
            guard assignment.hasVm else { throw LiveMigrationError.unexpectedMessage }
            try Self.checkDisks(
                requested: assignment.vm.spec.volumes.values, states: assignment.volumes.values,
                offered: offer.entry.spec.volumes.values, localDisk: records[id]?.localDisk)
            // Recorded first, so a restart knows there may be something to undo.
            try transition(id, to: .transferring)
            let session = try await host.prepareIncoming(assignment, offer: offer)
            incoming[id] = session
            do {
                try Task.checkCancellation()
                try await control.send(LiveMigrationEnvelope(.accepted(session.acceptance)).encoded())
                accepted = true
                guard
                    case .finish(let succeeded, let sourceCookie) = try LiveMigrationEnvelope.decode(
                        await control.receive())
                else { throw LiveMigrationError.unexpectedMessage }
                // From here the guest may start. Cancelling now could only
                // lose the answer, so the call is left to finish.
                if succeeded, records[id]?.localDisk != nil { try transition(id, to: .handedOver) }
                cookie = try await Task { try await session.finish(succeeded: succeeded, cookie: sourceCookie) }.value
            } catch {
                failure = error
            }
            await session.close()
            incoming[id] = nil
            diskStreams.remove(id)
        } catch {
            failure = error
        }

        let reason = failure.map { Self.describe($0) }
        if let failure, let record = records[id] {
            logger.warning("An incoming live migration failed", metadata: metadata(record, failure))
        }
        await settleTarget(id, reason: reason)

        let answer: LiveMigrationMessage
        switch records[id]?.phase {
        case .arrived: answer = .outcome(.running(cookie: cookie))
        case .absent: answer = accepted ? .outcome(.absent(reason: reason)) : .refused(reason: reason ?? "unknown")
        default: answer = .outcome(.undecided)
        }
        // If this does not get through, the source asks again.
        if let data = try? LiveMigrationEnvelope(answer).encoded() { try? await control.send(data) }
    }

    /// Decides, once and for good, whether the guest ended up here. Runs in a
    /// task that may already be cancelled, and has to finish regardless.
    private func settleTarget(_ id: UUID, reason: String?) async {
        guard let vmId = records[id]?.vmId else { return }
        if let reason { records[id]?.lastError = reason }
        await Task {
            let grace = ContinuousClock.now + timing.suspendedGrace
            while !stopped, let phase = records[id]?.phase, !phase.isSettled {
                do {
                    // Nothing was prepared, so a VM found here did not come
                    // with this migration and says nothing about it.
                    if phase == .preparing {
                        try transition(id, to: .absent)
                        return
                    }
                    let presence = try await host.guestPresence(vmId)
                    // Local ARRIVED attests to a running guest even if it
                    // shuts down before the control plane sees inventory.
                    // Only a positive running probe after durable handover
                    // may journal this verdict. A job in progress cannot.
                    if records[id]?.localDisk != nil,
                        (phase == .handedOver && presence != .running)
                            || (phase != .handedOver && (presence == .running || presence == .sending))
                    {
                        // Finish may already have allowed writes. Absence on
                        // restart cannot authorize discarding the newer bytes.
                        try await Task.sleep(for: timing.settleRetry)
                        continue
                    }
                    switch presence {
                    case .running, .sending:
                        records[id]?.lastError = nil
                        try transition(id, to: .arrived)
                        await host.guestArrived(vmId)
                        return
                    case .suspended where ContinuousClock.now < grace:
                        // The hypervisor removes an incoming guest itself once
                        // its connection is gone. Until it has, a hand-over
                        // that was already under way could still complete.
                        break
                    case .suspended, .stopped, .absent:
                        try await host.discardIncoming(vmId)
                        if let disk = records[id]?.localDisk {
                            try await host.finishLocalDisk(disk, move: id, remove: true, source: false)
                        }
                        try transition(id, to: .absent)
                        return
                    }
                } catch {
                    if let record = records[id] {
                        logger.warning("Could not settle an incoming migration yet", metadata: metadata(record, error))
                    }
                    try? await Task.sleep(for: timing.settleRetry)
                    continue
                }
                try? await Task.sleep(for: min(timing.settleRetry, .milliseconds(250)))
            }
        }.value
    }

    // MARK: - Bookkeeping

    /// Moves a record on, on disk first. A phase that could not be recorded
    /// does not happen.
    private func transition(_ id: UUID, to phase: LiveMigrationRecord.Phase) throws {
        guard var record = records[id] else { throw LiveMigrationError.cancelled }
        record.phase = phase
        var next = records
        next[id] = record
        do {
            try journal.save(Array(next.values))
        } catch {
            logger.error("Could not record a live migration", metadata: metadata(record, error))
            throw LiveMigrationError.journalUnwritable
        }
        records = next
        logger.info("Live migration moved on", metadata: metadata(record))
        Task { await host.liveMigrationsDidChange() }
    }

    private func persistBestEffort() {
        do { try journal.save(Array(records.values)) } catch {
            logger.error("Could not record live migrations", metadata: ["error": .string(String(describing: error))])
        }
    }

    private func note(_ id: UUID, _ error: any Error) {
        guard let record = records[id] else { return }
        logger.warning("A live migration did not complete", metadata: metadata(record, error))
        if !record.phase.isSettled {
            records[id]?.lastError = directive(id) == .run ? Self.describe(error) : nil
        }
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? any LocalizedError, let text = error.errorDescription { return text }
        if let error = error as? LibvirtError, !error.message.isEmpty { return error.message }
        if error is CancellationError { return "the connection to the other agent was lost" }
        return String(describing: error)
    }

    private func metadata(_ record: LiveMigrationRecord, _ error: (any Error)? = nil) -> Logger.Metadata {
        var metadata: Logger.Metadata = [
            "strato.vm.id": .string(record.vmId), "migrationId": .string(record.id.uuidString),
            "role": .string(record.role.rawValue), "phase": .string(record.phase.rawValue),
        ]
        if let error { metadata["error"] = .string(Self.describe(error)) }
        return metadata
    }

    private static func reply(on stream: SPIFFEPeerStream, within limit: Duration) async throws
        -> LiveMigrationMessage
    {
        try await withThrowingTaskGroup(of: LiveMigrationMessage.self) { group in
            group.addTask { try LiveMigrationEnvelope.decode(await stream.receive()) }
            group.addTask {
                try await Task.sleep(for: limit)
                throw SPIFFEPeerLinkError.timedOut("the other agent")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw SPIFFEPeerLinkError.closed }
            return first
        }
    }
}

/// Whether a source's attempt has got far enough that trying again would not be
/// the same as never having tried.
private final class AttemptProgress: Sendable {
    private let state = Mutex(false)
    var isCommitted: Bool { state.withLock { $0 } }
    func commit() { state.withLock { $0 = true } }
}
