import Foundation
import Libvirt
import Logging
import NIOCore
import StratoAgentCore
import StratoShared

/// The QEMU backend, driven through **libvirtd** (issue #902).
///
/// The only driver `HypervisorType.qemu` has: the agent used to spawn
/// `qemu-system-*` itself and drive it over QMP, and that driver — along with
/// the QMP sockets, the guest-agent transport and the swtpm supervision that
/// existed only to serve it — was deleted in STR-136.
///
/// ## Why this is so much smaller than the driver it replaced
///
/// The removed driver's `activeVMs`, `vmSpecs`, `vmConfigs`, spawn sizing,
/// awaiting-first-start flags, console socket maps, pending sets and respawn
/// path are all bookkeeping for an *ephemeral process*: the agent spawned it,
/// so only the agent knows what it spawned, and anything it forgets is
/// unrecoverable. libvirtd is a durable store. Domains survive the agent, so
/// this driver **queries** rather than mirrors, and:
///
/// - creating is `domainDefineXML`, which leaves the domain `SHUTOFF` — the
///   `ReconcileStep.create` contract ("exists, not running") with none of the
///   `-S` plus `prelaunch`-versus-`paused` disambiguation `awaitingFirstStart`
///   exists for. Idempotency comes free: define is keyed by name and UUID, so a
///   replayed create updates rather than spawning a second machine.
/// - a guest that powers itself off leaves the domain `SHUTOFF` and restarts
///   with `domainCreate`. There is no respawn-from-stored-configuration path
///   at all.
/// - a guest that powers itself off is *announced* rather than discovered on
///   the next sweep — see "Lifecycle events" below.
/// - re-adoption is `connectListAllDomains` plus a state read: libvirtd owns the
///   monitor and survives the agent, so orphan re-adoption is a query rather
///   than a mechanism.
/// - libvirt owns swtpm, so the agent supervises none of it, and whether a
///   vTPM is possible at all is libvirt's answer to give
///   (`virsh domcapabilities`, via `DomainCapabilities`) rather than a binary
///   the agent looks for. The UEFI varstore is the one artifact that came
///   back: libvirt will seed one but not convert it, and Strato's has to be
///   qcow2 for checkpoints, so `createVM` writes it before defining the domain
///   (STR-188).
///
/// The reservation cache below is the only
/// retained state, they hold *the last answer libvirtd gave* rather than a model
/// of it, and neither is keyed by VM id. Treat any new dictionary keyed by VM id
/// as a smell worth justifying in review.
///
/// ## The domain document is authoritative, so every change is written to it
///
/// `createVM` defines a domain, and the *next boot reads that definition* rather
/// than the spec. That single fact shapes hot-plug, resize and everything else
/// that mutates a VM in place (STR-134): every such change is sent with
/// `LibvirtDomain.affectLiveAndConfig`, so it lands on the running guest *and*
/// in the persistent definition. The deleted process-QEMU driver could leave
/// its definition alone because it respawned a VM from a stored configuration
/// the agent kept in step; that is not true here — the next boot reads
/// libvirt's definition — so a live-only change is a change that silently
/// un-happens at the guest's next power cycle.
///
/// It used to follow from that that **the hot-plug slots and size ceilings a VM
/// will ever have are fixed when it is created** — the document reserves
/// `DomainXMLBuilder.spareHotplugPorts` empty PCIe root ports, numbered past
/// every port the domain's own devices will occupy (STR-192), plus whatever
/// virtio-mem region and `<vcpu>` maximum the spec asked for, and nothing ever
/// rewrote any of it. That was a real capability difference from the process
/// driver, which re-spawned from the current spec and so widened all three on
/// any restart.
///
/// `redefineVM` is where that difference goes (STR-187). It runs on a stopped
/// domain only and widens exactly those three ceilings. Before boot,
/// `convergeDiskBootOrder` separately repairs persistent disk boot order for
/// domains created by older agents; unlike capacity widening, that repair is a
/// required boot precondition. `attachDisk` performs the same narrow boot-order
/// edit after a device change reaches CONFIG, because inserting a newly ordered
/// disk may renumber every existing one. Both boot-order paths start from
/// libvirt's inactive XML and leave every unrelated element as libvirt wrote it.
///
/// ## Lifecycle events
///
/// The driver holds a `withDomainEvents` subscription for as long as the agent
/// wants one (STR-135), and every Strato domain transition it sees becomes a
/// request for an observed-state report. Events are an **accelerant, not a
/// source of truth**: the report they schedule re-reads the host exactly as the
/// 20-second periodic one does, so a dropped event costs latency and nothing
/// else. That is what lets the subscription buffer be bounded and
/// `.dropOldest`, and it is why `getVMStatus` polling is untouched.
///
/// See `superviseLifecycleEvents` for the two consequences worth knowing before
/// reading it: the connection is now dialed *proactively* rather than on first
/// use, and `stopObservingLifecycle` is the first thing in this file that ever
/// closes it.
actor LibvirtService: HypervisorService {
    private let logger: Logger
    private let storage: (any StorageBackend)?
    private let vmStoragePath: String
    /// The daemon this host manages VMs through.
    private let uri: String
    /// Operator-configured EDK2 firmware paths (issue #565). Empty is the
    /// normal case and falls through to this platform's candidate pairs — see
    /// `resolveFirmware`.
    private let firmware: FirmwareOverrides
    /// Seeds each VM's UEFI variable store before its domain is defined, in the
    /// qcow2 form checkpoints require. libvirt would do this from an
    /// `<nvram template=…>` but cannot change the template's format on the way,
    /// which is what makes it the agent's job (STR-188).
    private let varstore: UEFIVarstore
    /// Whether libvirt on this host can back a guest vTPM. libvirt runs swtpm
    /// itself, but a host whose daemon reports no emulator backend never
    /// advertises the TPM capability, so a spec asking for one here means the
    /// placement gate was bypassed and the create must fail loudly.
    ///
    /// Set from the registration path, which is where the answer arrives
    /// (`LibvirtProbe.probeTPM` via the host preflight), and re-set on every
    /// reconnect. **Nil until then, and nil is refused** — the ordering that
    /// makes a placement impossible before the first registration is a temporal
    /// invariant spanning two files with nothing enforcing it, and the entire
    /// point of this flag is to be the check that holds when something else
    /// did not. A permissive default would make it the check that holds only
    /// when nothing went wrong.
    private var tpmSupported: Bool?
    /// KVM on Linux, HVF on macOS; when false, domains run under TCG.
    private let hardwareAccelerationEnabled: Bool
    private let memoryOverheadBytes: Int64
    private let cloudInitProvisioner: CloudInitProvisioner
    private let guestDaemonPackages: GuestDaemonPackageStore?
    private let defineDomain: (@Sendable (String) async throws -> Void)?
    /// What this host can prove about burstable VMs. Set from the registration
    /// path like `tpmSupported`, and refused until then for the same reason.
    private var burstableEnforcement: WorkloadResourceClassEnforcement?
    /// Burstable VMs whose limits are changing right now. Other libvirt work on
    /// such a VM must not interleave the transition. Guaranteed VMs are never
    /// in here, so their operations overlap exactly as they always have.
    private var burstableTransitions: Set<String> = []
    private let memoryControllerAvailable: Bool

    let hypervisorType: HypervisorType = .qemu

    // The domain document binds a qga channel and a balloon on every VM.
    nonisolated let observesGuests = true

    /// The one connection, opened on first use. `LibvirtClient` never
    /// reconnects — once its channel dies every call on it throws — so a dead
    /// one is dropped here and the next call redials.
    private var client: LibvirtClient?
    /// The connect in flight, so N reconcile lanes arriving at once open one
    /// connection rather than N. Actor reentrancy is what makes this necessary:
    /// every caller suspends inside `connect`, so without it they all see a nil
    /// `client`.
    private var connecting: Task<LibvirtClient, any Error>?

    /// The last domain list libvirtd answered with, and the last reservations
    /// computed from it.
    ///
    /// Both exist because for host inventory the empty answer is actively
    /// harmful rather than merely uninformative. An empty VM list claims every
    /// VM on this host is gone, which is how an inventory consumer will read it,
    /// and zero reservations advertise capacity the host does not have and
    /// invite the scheduler to over-place it. The reservation caller's manifest
    /// fallback previously covered only a query that *timed out*, so a libvirtd
    /// error has to remain explicit too. What the cache cannot cover — the
    /// sweep that has never once succeeded — is why the method returns an
    /// optional (STR-196). The never-answered and staleness decisions
    /// belong to `LastKnownInventory`, in a package tests can import, because
    /// this target has none.
    private var lastKnownReservationInventory = LastKnownInventory<HypervisorReservationInventory>(
        staleThreshold: LibvirtService.staleInventoryThreshold)

    /// The lifecycle subscription's hand-off to the agent (STR-135), created in
    /// `init` so the stream exists before anyone attaches to it. `nonisolated`
    /// so reading it costs no hop onto this actor, exactly like
    /// `observesGuests`.
    ///
    /// Bounded, and bounded *again* on the libvirt side by
    /// `lifecycleEventBuffer`. Both drops are safe for the same reason: what
    /// travels here is a request to re-read the host, not the reading itself.
    private nonisolated let lifecycleStream: AsyncStream<VMLifecycleChange>
    private nonisolated let lifecycleContinuation: AsyncStream<VMLifecycleChange>.Continuation
    nonisolated var lifecycleChanges: AsyncStream<VMLifecycleChange>? { lifecycleStream }

    /// The supervisor holding the subscription, and the flag that tells it a
    /// stream that just ended was our own doing rather than a dead daemon.
    private var eventTask: Task<Void, Never>?
    private var stoppingObservation = false

    init(
        logger: Logger,
        storage: (any StorageBackend)? = nil,
        vmStoragePath: String,
        uri: String = LibvirtProbe.systemURI,
        firmware: FirmwareOverrides = FirmwareOverrides(),
        hardwareAccelerationEnabled: Bool = true,
        memoryOverheadBytes: Int64 = Int64(AgentConfig.defaultQEMUMemoryOverheadMB) * 1024 * 1024,
        memoryControllerAvailable: Bool = HostMemoryController.isAvailable(),
        varstore: UEFIVarstore? = nil,
        cloudInitProvisioner: CloudInitProvisioner? = nil,
        guestDaemonPackages: GuestDaemonPackageStore? = nil,
        defineDomain: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.logger = logger
        self.cloudInitProvisioner = cloudInitProvisioner ?? CloudInitProvisioner(logger: logger)
        self.guestDaemonPackages = guestDaemonPackages
        self.defineDomain = defineDomain
        self.storage = storage
        self.vmStoragePath = vmStoragePath
        self.uri = uri
        self.firmware = firmware
        self.varstore = varstore ?? UEFIVarstore(logger: logger)
        self.hardwareAccelerationEnabled = hardwareAccelerationEnabled
        self.memoryOverheadBytes = max(0, memoryOverheadBytes)
        self.memoryControllerAvailable = memoryControllerAvailable
        (self.lifecycleStream, self.lifecycleContinuation) = AsyncStream.makeStream(
            of: VMLifecycleChange.self, bufferingPolicy: .bufferingNewest(64))
        logger.info("libvirt hypervisor service initialized", metadata: ["uri": .string(uri)])
        if !memoryControllerAvailable {
            logger.warning(
                "cgroup v2 memory controller is unavailable; QEMU process memory ceilings are disabled on this host")
        }
    }

    /// Records what libvirt said about backing a guest vTPM. Called from the
    /// registration path, which probes the daemon on the same cadence as every
    /// other host capability, so a host that gains swtpm starts accepting vTPM
    /// VMs on the next reconnect rather than after an agent restart. Until the
    /// first call, `createVM` refuses a vTPM spec rather than assuming one way
    /// or the other.
    func setTPMSupported(_ supported: Bool) {
        tpmSupported = supported
    }

    /// Records what the host can prove about burstable limits, on the same
    /// cadence as `setTPMSupported`.
    func setBurstableEnforcement(_ enforcement: WorkloadResourceClassEnforcement) {
        burstableEnforcement = enforcement.backend == .qemuVM ? enforcement : nil
    }

    // MARK: - CPU types

    /// The CPU types this host can give a VM besides its own CPU (STR-413).
    ///
    /// Each portable level is put to libvirt as the exact element a VM would
    /// get, so a level is offered only where all of it is there.
    ///
    /// When libvirt stops answering, these are the types it had confirmed by
    /// then. The next registration asks again.
    func supportedCPUTypes() async -> [String] {
        guard CPUArchitecture.current == .x86_64 else { return [] }
        let accelerator = self.accelerator
        let virtType = accelerator.domainType
        // The machine type every x86 VM here is defined with.
        let machine = "q35"
        guard let basis = cpuBasis else {
            logger.info("No CPU types besides 'host' are defined for this host's CPU vendor")
            return []
        }
        var types: [String] = []
        do {
            for level in VMCPUType.PortableLevel.allCases {
                let cpu = try DomainCPU.xml(
                    for: .portable(level), architecture: .x86_64, accelerator: accelerator, basis: basis)
                do {
                    let result = try await call(
                        "libvirt-compare-cpu", vmId: Self.hostScope, seconds: StageBudget.statusQuerySeconds
                    ) { client, deadline in
                        try await client.connectCompareHypervisorCPU(
                            emulator: nil, arch: "x86_64", machine: machine, virttype: virtType, xmlCPU: cpu,
                            flags: LibvirtDomain.compareCPUFailIncompatible, deadline: deadline)
                    }
                    if result > 0 { types.append(level.rawValue) }
                } catch let error as LibvirtError {
                    logger.info(
                        "This host can't run VMs of a portable CPU type",
                        metadata: ["cpuType": .string(level.rawValue), "reason": .string("\(error)")])
                }
            }
            let capabilities = try await call(
                "libvirt-domain-capabilities", vmId: Self.hostScope, seconds: StageBudget.statusQuerySeconds
            ) { client, deadline in
                try await client.connectGetDomainCapabilities(
                    emulatorbin: nil, arch: "x86_64", machine: machine, virttype: virtType, flags: 0,
                    deadline: deadline)
            }
            types += try DomainCapabilities.usableCPUModels(in: capabilities, vendor: basis.modelVendor)
        } catch {
            logger.warning(
                "Could not ask libvirt about every CPU type; this host offers only those it confirmed",
                metadata: ["offered": .string(types.joined(separator: ", ")), "error": .string("\(error)")])
        }
        return types
    }

    private var cpuBasis: CPUTypeBasis? {
        guard CPUArchitecture.current == .x86_64 else { return nil }
        return CPUTypeBasis(accelerator: accelerator, vendorID: HostInfoProbe.cpuVendor())
    }

    // MARK: - Connection

    /// The live connection, dialing one if there is none.
    ///
    /// Deliberately lazy rather than opened at agent start: whether libvirtd is
    /// reachable is the host preflight's question to answer (with remediation),
    /// and a driver that refused to construct would take the whole agent down
    /// over a daemon that may come up a second later.
    private func connection() async throws -> LibvirtClient {
        if let client { return client }

        let task: Task<LibvirtClient, any Error>
        if let connecting {
            task = connecting
        } else {
            task = Task { [uri, logger] in
                try await LibvirtClient.connect(to: uri, logger: logger)
            }
            connecting = task
        }

        do {
            let connected = try await task.value
            // Reentrancy again: another waiter may have recorded it already.
            if client == nil { client = connected }
            if connecting == task { connecting = nil }
            return connected
        } catch {
            if connecting == task { connecting = nil }
            throw error
        }
    }

    /// Drops `dead` if it is still the cached connection, so the next call
    /// redials. Guarded on identity because a slow call can fail long after a
    /// healthy replacement was already installed.
    private func invalidate(_ dead: LibvirtClient) {
        guard let client, client === dead else { return }
        logger.warning("libvirt connection lost; the next call will reconnect")
        self.client = nil
    }

    /// Runs one RPC under a stage budget, with the connection dropped if *it*
    /// was what failed.
    ///
    /// `.cancelAndWait`: these are commands, and abandoning one lets it land after the
    /// agent has reported failure and a retry has run. It terminates because
    /// the call carries a deadline of its own — the second parameter — so the
    /// RPC gives up on the wire rather than parking forever.
    ///
    /// Errors come back **untranslated**: callers distinguish "no such domain"
    /// and "libvirt refused given the domain's state" from real failures, and
    /// that distinction is gone once it is a `HypervisorServiceError`.
    private func call<T: Sendable>(
        _ stage: String,
        vmId: String,
        seconds: Int = StageBudget.hypervisorControlSeconds,
        _ operation: @escaping @Sendable (LibvirtClient, NIODeadline) async throws -> T
    ) async throws -> T {
        // Timed with the dial and the errors still libvirt's own (STR-462).
        try await AgentTelemetry.timed(
            .libvirt, operation: LibvirtFailure.callName(stage), classify: LibvirtFailure.callOutcome
        ) {
            try await callUntimed(stage, vmId: vmId, seconds: seconds, operation)
        }
    }

    private func callUntimed<T: Sendable>(
        _ stage: String, vmId: String, seconds: Int,
        _ operation: @escaping @Sendable (LibvirtClient, NIODeadline) async throws -> T
    ) async throws -> T {
        let client = try await connection()
        let deadline = NIODeadline.now() + .seconds(Int64(seconds))
        do {
            return try await StageBudget.run(
                seconds: seconds, stage: stage, onTimeout: .cancelAndWait
            ) {
                try await operation(client, deadline)
            }
        } catch let error as StageBudgetError {
            logger.error(
                "libvirt call exceeded its budget",
                metadata: ["strato.vm.id": .string(vmId), "stage": .string(stage)])
            throw HypervisorServiceError.timeout("\(stage) for VM \(vmId): \(error.localizedDescription)")
        } catch {
            if LibvirtFailure.isConnectionLost(error) { invalidate(client) }
            throw error
        }
    }

    /// Maps whatever escapes `body` onto the hypervisor error vocabulary, so
    /// libvirt's own message reaches the reconciler's `lastError` and the UI.
    private func perform<T>(
        _ operation: String, vmId: String, _ body: () async throws -> T
    ) async throws -> T {
        guard !burstableTransitions.contains(vmId) else { throw Self.burstableTransitionInFlight }
        do {
            return try await body()
        } catch let error as ConvergenceError {
            // Already in the reconciler's vocabulary, with a classification that
            // a hypervisor error could not carry.
            throw error
        } catch {
            throw LibvirtFailure.hypervisorError(error, vmId: vmId, operation: operation)
        }
    }

    // MARK: - Lifecycle events

    /// The libvirt-side buffer for the lifecycle subscription (STR-135).
    ///
    /// `.dropOldest` is not a preference. What comes out of this subscription
    /// is a request to re-read the host, and a full re-reading answers every
    /// request that preceded it — so the newest transitions are the only ones
    /// that describe the present, and under this policy correctness never
    /// depends on the number at all. `.dropNewest` inverts exactly that: a
    /// burst would fill the buffer and then discard the transition that just
    /// happened, leaving a guest's self-initiated power-off invisible until the
    /// next full desired-state payload, which is the case this feature exists for.
    private static let lifecycleEventBuffer: EventBufferPolicy = .dropOldest(256)

    /// Backoff bounds for re-establishing the subscription, matching
    /// `DesiredStatePoller` so a host whose daemon is down produces one
    /// recognizable retry cadence rather than two. No jitter: every agent dials
    /// its own local libvirtd, so there is no herd to spread.
    private static let initialEventBackoff: Duration = .seconds(1)
    private static let maximumEventBackoff: Duration = .seconds(30)

    /// How often a continuing outage is escalated back to `warning`. One line
    /// every ten attempts, which at the capped backoff is roughly one every
    /// five minutes.
    private static let outageReminderEvery = 10

    func startObservingLifecycle() async {
        guard eventTask == nil, !stoppingObservation else { return }
        eventTask = Task { [weak self] in
            await self?.superviseLifecycleEvents()
        }
    }

    func stopObservingLifecycle() async {
        stoppingObservation = true
        eventTask?.cancel()
        // Waited out rather than abandoned, so teardown does not race a dial
        // that is about to install a connection nothing will ever close. The
        // caller bounds this: a wedged daemon must not hold up shutdown.
        await eventTask?.value
        eventTask = nil
        lifecycleContinuation.finish()
    }

    /// Closes the one connection this driver holds.
    ///
    /// The first and only place that happens — nothing did before, which was a
    /// real (if quiet) leak on agent shutdown. It lives here rather than in
    /// `stopObservingLifecycle` because the connection is not the
    /// subscription's: every call path in this file shares it, and ending a
    /// subscription is no reason to take it away from them.
    ///
    /// Cancel-then-close looks careless and is not. `stopObservingLifecycle`
    /// has already cancelled the drain, so `withDomainEvents` unwound and ran
    /// its own teardown: the local sink deregistration always lands, and only
    /// the wire-level `connectDomainEventCallbackDeregisterAny` may be skipped
    /// on an already-cancelled task. The `CONNECT_CLOSE` here finishes the job,
    /// because the server-side registration is scoped to the connection and
    /// dies with it. Racing a stop signal against the drain inside a task group
    /// would buy one best-effort RPC on a path that drops the socket a
    /// millisecond later; it is not worth the machinery.
    ///
    /// If the caller's budget abandons this, the connection stays open — which
    /// is the very leak above, bounded to a process that is exiting anyway.
    func shutdown() async {
        guard let client else { return }
        self.client = nil
        try? await client.close()
    }

    /// Holds a lifecycle subscription for as long as the agent wants one,
    /// re-establishing it across daemon restarts.
    ///
    /// This is the one place the driver dials libvirtd without being asked to
    /// do work, which is a real change from the lazy connection the rest of the
    /// file describes: on a libvirt node the agent now holds a connection from
    /// start, even with no VMs on the host. That costs one Unix socket and a
    /// five-second keepalive, and it cannot take the agent down — the loop only
    /// logs, so a daemon that never comes up never reaches `Agent.start()` and
    /// never fails a reconcile. The host preflight remains the place an
    /// unreachable libvirtd is *reported*, which is why nothing here logs at
    /// `error`.
    private func superviseLifecycleEvents() async {
        var backoff = Self.initialEventBackoff
        // Attempts since the last subscription that *held*. A failed dial and a
        // subscription that died in its first half-minute count the same,
        // because to an operator they are the same thing: libvirtd is not
        // currently able to tell this host what its guests are doing. Counting
        // only the former would let a flapping daemon retry forever in silence.
        var attempts = 0
        var troubleStarted: ContinuousClock.Instant?

        while !Task.isCancelled && !stoppingObservation {
            do {
                let client = try await connection()
                if attempts > 0 {
                    logger.info(
                        "libvirt lifecycle subscription re-established",
                        metadata: [
                            "attempts": .stringConvertible(attempts),
                            "outageSeconds": .stringConvertible(
                                troubleStarted.map { (ContinuousClock.now - $0).components.seconds } ?? 0),
                        ])
                }
                let subscribedAt = ContinuousClock.now

                try await client.withDomainEvents(
                    DomainLifecycleEvent.self, bufferPolicy: Self.lifecycleEventBuffer
                ) { [lifecycleContinuation, logger] events in
                    await Self.drain(events, into: lifecycleContinuation, logger: logger)
                }

                // The drain only returns when the event stream finished, and
                // while we are still running nothing finishes it but the
                // connection dying — the sink's own `finish` discards the error
                // that says so, so this is inferred rather than read.
                guard !Task.isCancelled && !stoppingObservation else { break }
                invalidate(client)

                // Health is measured in *duration held*, never in the
                // registration merely succeeding: a connection that dies
                // between the dial and the register makes this loop spin, and
                // that is precisely the case the backoff is here to damp.
                if ContinuousClock.now - subscribedAt >= Self.maximumEventBackoff {
                    attempts = 0
                    troubleStarted = nil
                    backoff = Self.initialEventBackoff
                } else {
                    attempts += 1
                    if troubleStarted == nil { troubleStarted = ContinuousClock.now }
                    logShortLivedSubscription(attempt: attempts, since: troubleStarted)
                }
            } catch {
                attempts += 1
                if troubleStarted == nil { troubleStarted = ContinuousClock.now }
                logSubscriptionFailure(error, attempt: attempts, since: troubleStarted)
            }

            guard !Task.isCancelled && !stoppingObservation else { break }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, Self.maximumEventBackoff)
        }
    }

    /// Yields every Strato domain transition into the agent's stream.
    ///
    /// `nonisolated static` on purpose. `withDomainEvents`'s body parameter is
    /// not `@Sendable`, so a closure written inside this actor would be
    /// *isolated to it*, and every resumption of the loop below would be a hop
    /// onto the actor every RPC for every VM on this host passes through.
    /// Actors do not block, so that is not a correctness problem — it is a cost
    /// one, and the trap it opens is worse than the cost: calling `getVMStatus`
    /// (or anything else through `call`) from in here would interleave a
    /// round trip per event into that same queue, over the same connection the
    /// events arrive on, turning an event storm into a status-query storm.
    /// Keeping this free of the actor makes that mistake impossible to make by
    /// accident.
    private nonisolated static func drain(
        _ events: LibvirtEvents<DomainLifecycleEvent>,
        into continuation: AsyncStream<VMLifecycleChange>.Continuation,
        logger: Logger
    ) async {
        // Yielded here, inside the scope, rather than before the call: the
        // registration has already landed by the time this body runs, so
        // nothing that happens between this re-reading and the subscription can
        // fall in the gap. Yielding it outside would leave exactly that window
        // unaccounted for, which is the window a libvirtd restart creates.
        continuation.yield(.resynchronize(reason: "libvirt event subscription established"))

        for await event in events {
            // A co-tenant's domain churning on the same libvirtd is not this
            // agent's business and must not drive its reports.
            guard LibvirtDomain.isStratoDomainName(event.domain.name) else { continue }
            continuation.yield(
                .vm(
                    id: event.domain.name,
                    reason: LibvirtDomain.lifecycleEventLabel(forRawEvent: event.event)))
        }
        logger.debug("libvirt lifecycle event stream ended")
    }

    /// An attempt that failed before a subscription existed at all.
    ///
    /// Deliberately quiet after the first, via `remindOfOutage`.
    private func logSubscriptionFailure(
        _ error: any Error, attempt: Int, since troubleStarted: ContinuousClock.Instant?
    ) {
        if attempt == 1 {
            logger.warning(
                "libvirt lifecycle subscription failed; VM state will fall back to full desired-state refetches",
                metadata: ["error": .string("\(error)")])
        } else if !remindOfOutage(attempt: attempt, since: troubleStarted) {
            logger.debug(
                "libvirt lifecycle subscription retry failed",
                metadata: [
                    "attempt": .stringConvertible(attempt),
                    "error": .string("\(error)"),
                ])
        }
    }

    /// A subscription that was established and then did not survive long
    /// enough to be called healthy — a daemon that is up but restarting, or a
    /// connection dying between the dial and the registration landing.
    private func logShortLivedSubscription(attempt: Int, since troubleStarted: ContinuousClock.Instant?) {
        if attempt == 1 {
            logger.warning("libvirt lifecycle subscription dropped almost immediately; retrying")
        } else if !remindOfOutage(attempt: attempt, since: troubleStarted) {
            logger.debug(
                "libvirt lifecycle subscription dropped again",
                metadata: ["attempt": .stringConvertible(attempt)])
        }
    }

    /// One operator-actionable line every `outageReminderEvery` attempts, which
    /// at the capped backoff is roughly one every five minutes. Returns whether
    /// it logged, so callers can fall back to `debug`.
    ///
    /// A host configured for libvirt whose daemon is not running retries
    /// forever, so an unconditional line would be two a minute for the life of
    /// the process. And never `error`: `LibvirtProbe`'s preflight already says
    /// an unreachable libvirtd is a problem and says what to do about it, and a
    /// second, more frequent voice repeating it devalues both.
    private func remindOfOutage(attempt: Int, since troubleStarted: ContinuousClock.Instant?) -> Bool {
        guard attempt % Self.outageReminderEvery == 0 else { return false }
        let minutes = troubleStarted.map { (ContinuousClock.now - $0).components.seconds / 60 } ?? 0
        logger.warning(
            "libvirtd is not delivering lifecycle events; observed VM state on this host is only as fresh as full desired-state refetches",
            metadata: [
                "minutes": .stringConvertible(minutes),
                "attempts": .stringConvertible(attempt),
            ])
        return true
    }

    // MARK: - Live migration (STR-13)

    /// Begins sending a VM away. The caller owns the returned session and the
    /// connection inside it.
    func beginOutgoingMigration(
        vmId: String,
        makeOffer: (_ domainXML: String, _ persistentXML: String, _ cookie: Data) throws -> LiveMigrationOffer
    ) async throws -> LibvirtOutgoingMigration {
        do {
            return try await LibvirtOutgoingMigration.begin(
                uri: uri, vmId: vmId,
                vmDirectory: VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId), logger: logger,
                makeOffer: makeOffer)
        } catch {
            throw LibvirtFailure.hypervisorError(error, vmId: vmId, operation: "migrate")
        }
    }

    /// Creates the files a VM needs before its memory arrives, and has libvirt
    /// start a QEMU that waits for it. `deleteVM` undoes all of it.
    func prepareIncomingMigration(
        vmId: String, spec: VMSpec, offer: LiveMigrationOffer, vsockCID: UInt32?,
        attachments: [String: DiskAttachment], tapInterfaces: Set<String>
    ) async throws -> LibvirtIncomingMigration {
        let machine = spec.effectiveMachine
        // swtpm keeps its state outside the VM's directory. libvirt can carry
        // it across, but that path is unproven here.
        guard !machine.tpm else {
            throw LiveMigrationError.notEligible("a VM with a TPM cannot be live-migrated yet")
        }
        guard case .disk = spec.boot.value else {
            throw LiveMigrationError.notEligible("a VM that boots a kernel from its host cannot be live-migrated")
        }
        try requireBurstableSupport(vmId: vmId, resourceClass: spec.optionalResourceClass)

        let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId)
        try makeVMDirectory(vmDirectory, vmId: vmId)
        let firmwareSet = resolveFirmware(spec: spec, machine: machine)
        // Its contents arrive with the guest's memory; what has to match is the
        // size, and that the file is there.
        try await materializeVarstore(firmwareSet, vmId: vmId, vmDirectory: vmDirectory)
        if let seed = offer.seedISO {
            try seed.write(
                to: URL(fileURLWithPath: VMDirectoryLayout.cloudInitISO(vmDirectory: vmDirectory)), options: .atomic)
        }

        let firmwareCodePath: String?
        switch firmwareSet {
        case .pflash(let code, _): firmwareCodePath = code
        case .monolithic(let path): firmwareCodePath = path
        case .none: firmwareCodePath = nil
        }
        let destination = DomainMigrationXML.Destination(
            vmId: vmId, sourceVMDirectory: offer.vmDirectory, vmDirectory: vmDirectory,
            firmwareCodePath: firmwareCodePath, vsockCID: vsockCID, attachments: attachments,
            tapInterfaces: tapInterfaces)
        let domainXML = try DomainMigrationXML.retargeting(offer.domainXML, to: destination)
        let persistentXML = try DomainMigrationXML.retargeting(offer.persistentXML, to: destination)
        do {
            return try await LibvirtIncomingMigration.prepare(
                uri: uri, vmId: vmId, vmDirectory: vmDirectory, domainXML: domainXML, persistentXML: persistentXML,
                cookie: offer.cookie, logger: logger)
        } catch {
            throw LibvirtFailure.hypervisorError(error, vmId: vmId, operation: "receive")
        }
    }

    /// Where the guest is, as the daemon sees it. Throws when the daemon cannot
    /// say.
    func migrationPresence(vmId: String) async throws -> MigratingGuestPresence {
        let dom: Domain
        let raw: Int32
        do {
            dom = try await domain(vmId)
            raw = try await state(of: dom, vmId: vmId)
        } catch let error where LibvirtFailure.isDomainMissing(error) {
            return .absent
        }
        guard LibvirtDomain.holdsResources(rawState: raw) else { return .stopped }
        guard LibvirtDomain.vmStatus(forRawState: raw) == .running else { return .suspended }
        let job = try await call("libvirt-job", vmId: vmId, seconds: StageBudget.statusQuerySeconds) {
            client, deadline in
            try await client.domainGetJobStats(dom: dom, flags: 0, deadline: deadline).type
        }
        return job == 0 ? .running : .sending
    }

    /// Asks the daemon to stop sending. The guest keeps running here if it had
    /// not left yet; the presence afterwards says which.
    func abortMigration(vmId: String) async {
        do {
            let dom = try await domain(vmId)
            try await call("libvirt-abort-job", vmId: vmId) { client, deadline in
                try await client.domainAbortJob(dom: dom, deadline: deadline)
            }
        } catch let error where LibvirtFailure.isOperationInvalid(error) || LibvirtFailure.isDomainMissing(error) {
            // Nothing was being sent any more.
        } catch {
            logger.warning(
                "Could not abort a live migration",
                metadata: ["strato.vm.id": .string(vmId), "error": .string(error.localizedDescription)])
        }
    }

    // MARK: - Domain lookup

    /// The domain for `vmId`. `DomainXMLBuilder` writes the VM id into
    /// `<name>` unconditionally (and `<uuid>` only when it parses), so the name
    /// is the one identifier every Strato domain carries.
    private func domain(_ vmId: String) async throws -> Domain {
        try await call("libvirt-lookup", vmId: vmId, seconds: StageBudget.statusQuerySeconds) {
            client, deadline in
            try await client.domainLookupByName(name: vmId, deadline: deadline)
        }
    }

    /// The domain's raw `virDomainState`.
    private func state(of dom: Domain, vmId: String) async throws -> Int32 {
        try await call("libvirt-state", vmId: vmId, seconds: StageBudget.statusQuerySeconds) {
            client, deadline in
            try await client.domainGetState(dom: dom, flags: 0, deadline: deadline).state
        }
    }

    /// Re-reads the domain after libvirt refused a command with
    /// `VIR_ERR_OPERATION_INVALID` and reports whether the post-condition holds
    /// anyway.
    ///
    /// That code is how libvirt says "domain is already running" and "domain is
    /// not running" — a command whose goal is already met — but it also covers
    /// refusals that are real, and the message text is not a contract. Asking
    /// the daemon for the state instead turns a guess into a fact.
    private func satisfied(
        _ dom: Domain, vmId: String, by predicate: (Int32) -> Bool
    ) async throws -> Bool {
        predicate(try await state(of: dom, vmId: vmId))
    }

    // MARK: - VM lifecycle

    func createVM(
        vmId: String, spec: VMSpec, imageInfo: ImageInfo? = nil,
        networkAttachments: [ResolvedNetworkAttachment] = [],
        metadata: InstanceMetadata? = nil,
        vsockCID: UInt32? = nil
    ) async throws {
        try requireBurstableSupport(vmId: vmId, resourceClass: spec.optionalResourceClass)
        try await perform("create", vmId: vmId) {
            logger.info("Creating libvirt domain", metadata: ["strato.vm.id": .string(vmId)])

            let machine = spec.effectiveMachine
            // The agent never advertises the TPM capability where libvirt
            // reports no emulator backend, so reaching here means the placement
            // gate was bypassed. libvirt would fail the domain start with a
            // message about the backend; these name the actual remedy.
            if machine.tpm {
                switch tpmSupported {
                case true:
                    break
                case false:
                    throw HypervisorServiceError.invalidConfiguration(
                        "VM \(vmId) requires a TPM 2.0 but libvirt at \(uri) reports no emulated TPM backend. "
                            + "libvirt starts and supervises swtpm per domain, so install it (Debian/Ubuntu: "
                            + "`apt install swtpm swtpm-tools`) and restart libvirtd, which caches its "
                            + "capabilities.")
                case nil:
                    throw HypervisorServiceError.invalidConfiguration(
                        "VM \(vmId) requires a TPM 2.0, but this host has not finished registering and does "
                            + "not yet know whether libvirt at \(uri) can back one. Retrying is safe: the "
                            + "answer arrives with the next registration.")
                }
            }

            let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId)
            let disks = try await resolveDisks(vmId: vmId, spec: spec, imageInfo: imageInfo)
            try makeVMDirectory(vmDirectory, vmId: vmId)

            // Before the document is built, not merely before it is defined:
            // what the builder emits for a resolved pair is an nvram element
            // with no `template`, which is a promise that this file is already
            // there (STR-188).
            let firmwareSet = resolveFirmware(spec: spec, machine: machine)
            try await materializeVarstore(firmwareSet, vmId: vmId, vmDirectory: vmDirectory)

            // Guest provisioning. The seed ISO must carry the control plane's
            // hostname, because the same value is what the VM's DNS zone is
            // assembled from (STR-177).
            var cloudInitISOPath: String?
            let isoPath = VMDirectoryLayout.cloudInitISO(vmDirectory: vmDirectory)
            let needsSeed =
                spec.needsGuestVsock || !spec.sshAuthorizedKeys.values.isEmpty || spec.hasUserData
                || metadata?.hasHostname == true || spec.metadataSource == .imds
                || CloudInitProvisioner.networkConfigYAML(
                    for: networkAttachments, renameInterfaces: spec.metadataSource == .iso) != nil
            if needsSeed {
                do {
                    _ = try await cloudInitProvisioner.makeNoCloudISO(
                        at: isoPath, vmId: vmId, hostname: metadata.flatMap { $0.optionalHostname },
                        sshAuthorizedKeys: spec.sshAuthorizedKeys.values,
                        userData: spec.optionalUserData,
                        guestAgentRelease: spec.guestAgentEnabled ? GuestAgentBootstrap.defaultRelease : nil,
                        guestIdentityRelease: spec.guestIdentityEnabled ? GuestIdentityBootstrap.defaultRelease : nil,
                        metadataSource: spec.metadataSource,
                        noCloudSeedToken: metadata.flatMap {
                            $0.hasNoCloudSeedToken ? UUID(uuidString: $0.noCloudSeedToken) : nil
                        },
                        networkAttachments: networkAttachments,
                        packages: await daemonPackages(for: spec))
                    cloudInitISOPath = isoPath
                } catch {
                    throw Self.seedError("could not create guest bootstrap seed for VM \(vmId)", cause: error)
                }
            }

            let input = DomainXMLInput(
                vmId: vmId,
                vmDirectory: vmDirectory,
                spec: spec,
                disks: disks,
                cloudInitISOPath: cloudInitISOPath,
                networks: networkAttachments,
                architecture: .current,
                accelerator: accelerator,
                cpuBasis: cpuBasis,
                firmware: firmwareSet,
                vsockCID: vsockCID,
                memoryHardLimitBytes: memoryControllerAvailable
                    ? QEMUMemoryCeiling.bytes(
                        guestMemoryBytes: spec.memoryBytes, overheadBytes: memoryOverheadBytes)
                    : nil)
            var xml = try DomainXMLBuilder.build(input)
            if let limits = try burstableLimits(spec, guestBytes: spec.memoryBytes) {
                xml =
                    try DomainBurstableTuning.updating(
                        in: xml, limits: limits, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes,
                        resourceClass: spec.optionalResourceClass,
                        guestGrantBytes: spec.memoryBytes) ?? xml
            }

            // A VM with enough devices of its own to reach the root-port ceiling
            // gets fewer spare ports than the builder would like to give it, and
            // possibly none. `redefineVM` tops the spares up before every boot,
            // but it cannot lift the ceiling this VM has already reached — so
            // this shortfall really is for that VM's whole life, and this is the
            // one moment it can be said out loud. Left unsaid, its only other
            // symptom is the bare "No more available PCI slots" on some later
            // attach, which is indistinguishable from the bug STR-192 fixed.
            let spares = DomainXMLBuilder.reservedHotplugPortCount(input)
            if spares < DomainXMLBuilder.spareHotplugPorts {
                logger.warning(
                    "VM has fewer spare PCIe root ports than usual, and a boot cannot win them back",
                    metadata: [
                        "strato.vm.id": .string(vmId),
                        "sparePorts": .stringConvertible(spares),
                        "usualSparePorts": .stringConvertible(DomainXMLBuilder.spareHotplugPorts),
                        "detail": .string(
                            "this VM declares enough PCI devices (\(disks.count) disks, "
                                + "\(networkAttachments.count) NICs) to crowd the root complex, so it can accept "
                                + "at most \(spares) hot-plugged device(s) at a time; attach further "
                                + "volumes with the VM stopped"),
                    ])
            }

            // Not `domainCreateXML`: that defines *and starts* a transient
            // domain, which would boot every fresh VM once (the next periodic
            // sync then shuts it down again) and leave nothing behind for an
            // agent restart to adopt.
            let definitionXML = xml
            if let defineDomain {
                try await defineDomain(definitionXML)
            } else {
                _ = try await call("libvirt-define", vmId: vmId, seconds: StageBudget.hypervisorSpawnSeconds) {
                    client, deadline in
                    try await client.domainDefineXML(xml: definitionXML, deadline: deadline)
                }
            }

            logger.info("libvirt domain defined", metadata: ["strato.vm.id": .string(vmId)])
        }
    }

    /// Rewrites a stopped domain's definition so its capacity ceilings can
    /// satisfy `spec` (STR-187).
    ///
    /// This is the boot-time persistent-definition rewrite, and the two
    /// conditions guarding it are why that is safe. It runs **only on an
    /// inactive domain**, because the ports it counts are the ones libvirt's own
    /// address allocator assigned and a running domain's document describes a
    /// guest that is already holding them; and it defines **only a document that
    /// differs**, so the ordinary boot of an unchanged VM costs one `dumpxml` and
    /// nothing else.
    ///
    /// A domain that has gone missing or come up between the state read and the
    /// define is not a failure to report: nothing has been changed, the boot that
    /// follows will reach the same daemon, and its error is the one worth
    /// surfacing. The caller treats everything here as best effort for the same
    /// reason — a VM that boots at the ceiling it already had is the status quo,
    /// while a VM that does not boot is a regression.
    func redefineVM(vmId: String, spec: VMSpec) async throws {
        try await perform("redefine", vmId: vmId) {
            let dom = try await domain(vmId)
            guard !LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) else {
                return
            }

            let inactiveXML = try await inactiveDomainXML(dom, vmId: vmId)
            let widening = try DomainRedefinition.widening(
                forInactiveDomainXML: inactiveXML, spec: spec, architecture: .current)
            for refusal in widening.refusals {
                logger.warning(
                    "This VM's definition could not be widened to what its spec asks for",
                    metadata: ["strato.vm.id": .string(vmId), "detail": .string(refusal)])
            }
            guard let xml = widening.xml else { return }

            logger.info(
                "Updating the persistent domain definition before boot",
                metadata: [
                    "strato.vm.id": .string(vmId),
                    "addedHotplugPorts": .stringConvertible(widening.addedHotplugPorts),
                    "memoryCeilingBytes": widening.memoryCeilingBytes.map {
                        .stringConvertible($0)
                    } ?? .string("unchanged"),
                    "vcpuCeiling": widening.vcpuCeiling.map {
                        .stringConvertible($0)
                    } ?? .string("unchanged"),
                ])
            _ = try await call("libvirt-redefine", vmId: vmId, seconds: StageBudget.hypervisorSpawnSeconds) {
                client, deadline in
                try await client.domainDefineXML(xml: xml, deadline: deadline)
            }
        }
    }

    /// Repairs disk boot metadata in the persistent definition, including while
    /// its live domain is running. This is separate from the best-effort
    /// capacity rewrite above: failure must prevent the next start or restart
    /// so the VM cannot boot from the wrong disk.
    func convergeDiskBootOrder(vmId: String, volumes: [VolumeSpec]) async throws {
        try await perform("converge-disk-boot-order", vmId: vmId) {
            let dom = try await domain(vmId)
            guard
                let persistentXML = try DomainRedefinition.applyingBootOrder(
                    toInactiveDomainXML: try await inactiveDomainXML(dom, vmId: vmId),
                    volumes: volumes)
            else { return }

            _ = try await call(
                "libvirt-define-disk-boot-order", vmId: vmId,
                seconds: StageBudget.hypervisorSpawnSeconds
            ) { client, deadline in
                try await client.domainDefineXML(xml: persistentXML, deadline: deadline)
            }
            logger.info(
                "Updated the persistent libvirt disk boot order for the next start",
                metadata: ["strato.vm.id": .string(vmId)])
        }
    }

    /// Gives a stopped VM the CPU type its spec asks for. Required, like the
    /// disk boot order: a VM must not come up with another CPU than the one the
    /// scheduler and live migration count on.
    func convergeCPUType(vmId: String, spec: VMSpec) async throws {
        guard spec.hasCpuType else { return }
        try await perform("converge-cpu-type", vmId: vmId) {
            guard let type = spec.requestedCPUType else { throw DomainCPUError.unreadableType(spec.cpuType) }
            let dom = try await domain(vmId)
            guard !LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)),
                let persistentXML = try DomainRedefinition.applyingCPUType(
                    type, toInactiveDomainXML: try await inactiveDomainXML(dom, vmId: vmId),
                    architecture: .current, accelerator: accelerator, basis: cpuBasis)
            else { return }

            _ = try await call(
                "libvirt-define-cpu-type", vmId: vmId, seconds: StageBudget.hypervisorSpawnSeconds
            ) { client, deadline in
                try await client.domainDefineXML(xml: persistentXML, deadline: deadline)
            }
            logger.info(
                "Updated the VM's CPU type for its next start",
                metadata: ["strato.vm.id": .string(vmId), "cpuType": .string(type.rawValue)])
        }
    }

    func convergeDiskBlockPolicies(vmId: String, volumes: [VolumeSpec]) async throws {
        try await perform("converge-disk-block-policies", vmId: vmId) {
            let dom = try await domain(vmId)
            // Adoption of a running or paused domain must preserve the live
            // disk policy until the guest is stopped.
            guard !LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) else {
                return
            }
            guard
                let persistentXML = try DomainRedefinition.applyingBlockPolicies(
                    toInactiveDomainXML: try await inactiveDomainXML(dom, vmId: vmId),
                    volumes: volumes)
            else { return }

            _ = try await call(
                "libvirt-define-disk-block-policies", vmId: vmId,
                seconds: StageBudget.hypervisorSpawnSeconds
            ) { client, deadline in
                try await client.domainDefineXML(xml: persistentXML, deadline: deadline)
            }
            logger.info(
                "Updated persistent libvirt disk block policies for the next start",
                metadata: ["strato.vm.id": .string(vmId)])
        }
    }

    /// The daemon packages that go on a VM's seed disk. One that this host can't
    /// get is left out: the installer in the VM then downloads it.
    private func daemonPackages(for spec: VMSpec) async -> [String] {
        guard let guestDaemonPackages else { return [] }
        var paths: [String] = []
        if spec.guestAgentEnabled, let path = await guestDaemonPackages.path(for: GuestAgentBootstrap.package) {
            paths.append(path)
        }
        if spec.guestIdentityEnabled, let path = await guestDaemonPackages.path(for: GuestIdentityBootstrap.package) {
            paths.append(path)
        }
        return paths
    }

    /// Migrates the persistent bootstrap state of IMDS VMs created by an older
    /// agent. The seed is rebuilt from current desired state so
    /// cloud-init's local stage accepts it (older agents wrote a `seedfrom`
    /// stub that it rejects, see `CloudInitProvisioner.seedDocuments`), and
    /// the inactive domain gains the SMBIOS datasource hint.
    ///
    /// This is required boot convergence, not part of the best-effort resource
    /// widening above. A failed migration must keep the VM stopped: otherwise a
    /// successful QEMU start could conceal a cloud-init datasource failure.
    func convergeGuestBootstrap(
        vmId: String, spec: VMSpec,
        networkAttachments: [ResolvedNetworkAttachment], metadata: InstanceMetadata?
    ) async throws {
        guard spec.metadataSource == .imds else { return }

        try await perform("guest-bootstrap", vmId: vmId) {
            guard let metadata, metadata.hasNoCloudSeedToken else {
                throw HypervisorServiceError.invalidConfiguration(
                    "IMDS VM \(vmId) has no NoCloud seed capability in desired metadata")
            }

            let dom = try await domain(vmId)
            guard !LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) else {
                return
            }

            let repairedXML = try DomainRedefinition.addingIMDSBootstrapHint(
                toInactiveDomainXML: try await inactiveDomainXML(dom, vmId: vmId),
                metadataSource: spec.metadataSource,
                architecture: .current)

            let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId)
            let isoPath = VMDirectoryLayout.cloudInitISO(vmDirectory: vmDirectory)
            do {
                _ = try await cloudInitProvisioner.makeNoCloudISO(
                    at: isoPath, vmId: vmId, hostname: metadata.optionalHostname,
                    sshAuthorizedKeys: spec.sshAuthorizedKeys.values, userData: spec.optionalUserData,
                    guestAgentRelease: spec.guestAgentEnabled ? GuestAgentBootstrap.defaultRelease : nil,
                    guestIdentityRelease: spec.guestIdentityEnabled ? GuestIdentityBootstrap.defaultRelease : nil,
                    metadataSource: spec.metadataSource,
                    noCloudSeedToken: try UUID(protocolString: metadata.noCloudSeedToken),
                    networkAttachments: networkAttachments,
                    packages: await daemonPackages(for: spec))
            } catch {
                throw Self.seedError("could not refresh the IMDS bootstrap seed for VM \(vmId)", cause: error)
            }

            guard let repairedXML else { return }
            logger.info(
                "Adding the IMDS NoCloud datasource hint before boot",
                metadata: ["strato.vm.id": .string(vmId)])
            _ = try await call(
                "libvirt-redefine", vmId: vmId, seconds: StageBudget.hypervisorSpawnSeconds
            ) { client, deadline in
                try await client.domainDefineXML(xml: repairedXML, deadline: deadline)
            }
        }
    }

    /// Required boot-time convergence, separate from best-effort widening.
    /// The inactive definition is the source the next QEMU process reads.
    func ensureMemoryCeiling(vmId: String, spec: VMSpec) async throws {
        try requireBurstableSupport(vmId: vmId, resourceClass: spec.optionalResourceClass)
        do {
            try await perform("memory-ceiling", vmId: vmId) {
                let dom = try await domain(vmId)
                if let limits = try burstableLimits(spec, guestBytes: spec.memoryBytes) {
                    try await defineBurstableControls(
                        dom, vmId: vmId, limits: limits, resourceClass: spec.optionalResourceClass,
                        guestBytes: spec.memoryBytes)
                    return
                }
                let desired =
                    memoryControllerAvailable
                    ? QEMUMemoryCeiling.bytes(
                        guestMemoryBytes: spec.memoryBytes, overheadBytes: memoryOverheadBytes)
                    : nil
                guard
                    let xml = try DomainMemoryTuning.updatingHardLimit(
                        in: try await inactiveDomainXML(dom, vmId: vmId), bytes: desired)
                else { return }
                _ = try await call(
                    "libvirt-memory-ceiling-define", vmId: vmId,
                    seconds: StageBudget.hypervisorSpawnSeconds
                ) { client, deadline in
                    try await client.domainDefineXML(xml: xml, deadline: deadline)
                }
            }
        } catch
            where !memoryControllerAvailable && (!spec.hasResourceClass || spec.resourceClass.policy.kind != .burstable)
        {
            // Graceful degradation is deliberate on unsupported hosts. A stale
            // hard limit may remain in the definition, but this host cannot
            // enforce one and the boot must not be held behind its removal.
            logger.warning(
                "Could not remove a stale QEMU memory ceiling on a host without cgroup memory support",
                metadata: ["strato.vm.id": .string(vmId), "error": .string(error.localizedDescription)])
        }
    }

    func bootVM(vmId: String) async throws {
        try await perform("boot", vmId: vmId) {
            let dom = try await domain(vmId)
            let burstable = try await persistedBurstableLimits(dom, vmId: vmId)
            if burstable != nil { try beginBurstableTransition(vmId) }
            defer { if burstable != nil { burstableTransitions.remove(vmId) } }
            // `isRunningOrPaused`, not the negation of `holdsResources`: this
            // branch *skips the boot*, so a state this build cannot read has to
            // fall through and attempt the start. Reading it as "active" would
            // report success on a VM that never came up.
            guard !LibvirtDomain.isRunningOrPaused(rawState: try await state(of: dom, vmId: vmId)) else {
                if let burstable { try await verifyBurstableControls(vmId: vmId, limits: burstable) }
                logger.info(
                    "libvirt domain is already running; treating boot as a no-op",
                    metadata: ["strato.vm.id": .string(vmId)])
                return
            }

            // QEMU cannot bind a chardev over a socket file a previous,
            // SIGKILLed process left behind, and libvirt does not unlink them
            // for us — the paths are ours, named in the document. Only ever
            // reached with the domain inactive, so no live console is cut.
            clearStaleSockets(vmId: vmId)

            logger.info("Starting libvirt domain", metadata: ["strato.vm.id": .string(vmId)])
            do {
                _ = try await call("libvirt-create", vmId: vmId, seconds: StageBudget.hypervisorSpawnSeconds) {
                    client, deadline in
                    try await client.domainCreateWithFlags(
                        dom: dom, flags: burstable == nil ? LibvirtDomain.startFlags : LibvirtDomain.startPausedFlags,
                        deadline: deadline)
                }
            } catch let error where LibvirtFailure.isOperationInvalid(error) {
                // Lost a race with something else starting the domain. Same
                // polarity as the guard above: only a guest we can see running
                // counts as this request being satisfied.
                guard try await satisfied(dom, vmId: vmId, by: LibvirtDomain.isRunningOrPaused(rawState:))
                else { throw error }
            }
            if let burstable {
                try await verifyBurstableControls(vmId: vmId, limits: burstable)
                try await call("libvirt-burstable-resume", vmId: vmId) { client, deadline in
                    try await client.domainResume(dom: dom, deadline: deadline)
                }
            }
            logger.info("libvirt domain started", metadata: ["strato.vm.id": .string(vmId)])
        }
    }

    /// Asks the guest to power off, escalating to a destroy if it does not.
    ///
    /// The escalation is not optional: `shutdownFlags` is a *request* the guest
    /// is free to ignore, and without a bound a VM whose guest has no ACPI
    /// handler never converges on its `shutdown` desired state. This is the
    /// same 60s envelope the agent has always given a guest to power itself off
    /// before termination is forced.
    func shutdownVM(vmId: String) async throws {
        try await perform("shutdown", vmId: vmId) {
            let dom = try await domain(vmId)
            guard LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) else {
                logger.info(
                    "libvirt domain is already inactive; treating shutdown as a no-op",
                    metadata: ["strato.vm.id": .string(vmId)])
                return
            }

            logger.info("Shutting down libvirt domain", metadata: ["strato.vm.id": .string(vmId)])
            do {
                try await call("libvirt-shutdown", vmId: vmId) { client, deadline in
                    // `SHUTDOWN_DEFAULT`, so libvirt tries the guest agent
                    // before the ACPI power button: a verified shutdown,
                    // without the agent having to speak qga itself.
                    try await client.domainShutdownFlags(
                        dom: dom, flags: LibvirtDomain.shutdownFlags, deadline: deadline)
                }
            } catch let error where LibvirtFailure.isOperationInvalid(error) {
                guard try await satisfied(dom, vmId: vmId, by: { !LibvirtDomain.holdsResources(rawState: $0) })
                else { throw error }
                return
            }

            let poweredOff = try await GracefulShutdownWait.run(
                budget: .seconds(Self.gracefulShutdownSeconds), interval: .seconds(1)
            ) {
                !LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId))
            }
            if poweredOff { return }

            logger.warning(
                "Guest did not power off within its budget; destroying the domain",
                metadata: [
                    "strato.vm.id": .string(vmId),
                    "budgetSeconds": .stringConvertible(Self.gracefulShutdownSeconds),
                ])
            try await destroy(dom, vmId: vmId)
        }
    }

    /// Restarts the guest from its persistent definition.
    ///
    /// `virDomainReboot` continues the live instance and therefore preserves
    /// the boot metadata it had when it started. That is wrong after a live disk
    /// attachment changes the persistent order: the CONFIG definition is ready
    /// for the next boot, but the live device fragments intentionally have no
    /// `<boot>` elements. A bounded graceful shutdown followed by `domainCreate`
    /// makes the reboot consume the repaired persistent definition. Both calls
    /// already treat a domain that crossed the boundary concurrently as having
    /// satisfied that half of the restart.
    func rebootVM(vmId: String) async throws {
        try await perform("burstable-reboot-preflight", vmId: vmId) {
            let dom = try await domain(vmId)
            _ = try await persistedBurstableLimits(dom, vmId: vmId)
        }
        logger.info(
            "Restarting libvirt domain from its persistent definition",
            metadata: ["strato.vm.id": .string(vmId)])
        try await shutdownVM(vmId: vmId)
        try await bootVM(vmId: vmId)
    }

    func pauseVM(vmId: String) async throws {
        try await perform("pause", vmId: vmId) {
            let dom = try await domain(vmId)
            logger.info("Pausing libvirt domain", metadata: ["strato.vm.id": .string(vmId)])
            do {
                try await call("libvirt-suspend", vmId: vmId) { client, deadline in
                    try await client.domainSuspend(dom: dom, deadline: deadline)
                }
            } catch let error where LibvirtFailure.isOperationInvalid(error) {
                guard
                    try await satisfied(
                        dom, vmId: vmId, by: { LibvirtDomain.vmStatus(forRawState: $0) == .paused })
                else { throw error }
            }
        }
    }

    func resumeVM(vmId: String) async throws {
        try await perform("resume", vmId: vmId) {
            let dom = try await domain(vmId)
            if let limits = try await persistedBurstableLimits(dom, vmId: vmId) {
                try await verifyBurstableControls(vmId: vmId, limits: limits)
            }
            logger.info("Resuming libvirt domain", metadata: ["strato.vm.id": .string(vmId)])
            do {
                try await call("libvirt-resume", vmId: vmId) { client, deadline in
                    try await client.domainResume(dom: dom, deadline: deadline)
                }
            } catch let error where LibvirtFailure.isOperationInvalid(error) {
                guard
                    try await satisfied(
                        dom, vmId: vmId, by: { LibvirtDomain.vmStatus(forRawState: $0) == .running })
                else { throw error }
            }
        }
    }

    /// Tears the domain down and removes its definition, then reclaims what it
    /// left on disk.
    ///
    /// A domain libvirtd has never heard of is a **success**, not a failure: a
    /// delete is replayable and level-triggered, and the files are still ours to
    /// reclaim either way. The daemon is the authority on whether the domain
    /// exists, so nothing has to be inferred from a socket file.
    func deleteVM(vmId: String) async throws {
        try await perform("delete", vmId: vmId) {
            logger.info("Deleting libvirt domain", metadata: ["strato.vm.id": .string(vmId)])
            do {
                let dom = try await domain(vmId)
                try await destroy(dom, vmId: vmId)
                try await call("libvirt-undefine", vmId: vmId) { client, deadline in
                    try await client.domainUndefineFlags(
                        dom: dom, flags: LibvirtDomain.undefineFlags, deadline: deadline)
                }
            } catch let error where LibvirtFailure.isDomainMissing(error) {
                logger.info(
                    "libvirt has no domain for this VM; deleting what it left on this host",
                    metadata: ["strato.vm.id": .string(vmId)])
            }

            // Safe now: either the domain is gone or the calls above threw, so
            // nothing can still be running from the disk this unlinks.
            await reclaimVMDirectory(vmId: vmId)
            logger.info("libvirt domain deleted", metadata: ["strato.vm.id": .string(vmId)])
        }
    }

    /// See `HypervisorService.reclaimVMDirectory`. `deleteVM` finishes through
    /// here too, so what a libvirt VM leaves on the host has one description.
    ///
    /// Unlike the QEMU path there is no swtpm to stop: libvirt owns its
    /// lifetime, and the vTPM's state directory — which lives under
    /// `/var/lib/libvirt/swtpm/`, not here — is reclaimed by the undefine's
    /// `TPM` flag.
    func reclaimVMDirectory(vmId: String) async {
        // The caller's evidence is that nothing is running. Confirm it against
        // the daemon rather than trusting it, because what follows unlinks the
        // disk a live guest would still be writing to. A daemon that cannot
        // answer is treated as "still running": the manual-cleanup contract is
        // the safe end of that trade.
        do {
            let dom = try await domain(vmId)
            guard !LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) else {
                logger.error(
                    "Refusing to reclaim the directory of a VM whose domain is still active",
                    metadata: ["strato.vm.id": .string(vmId)])
                return
            }
        } catch let error where LibvirtFailure.isDomainMissing(error) {
            // No domain at all — nothing is running from these files.
        } catch {
            logger.error(
                "Could not confirm the domain is inactive; leaving its files for manual cleanup",
                metadata: ["strato.vm.id": .string(vmId), "error": .string(error.localizedDescription)])
            return
        }

        VMDirectoryLayout.removeDirectory(vmStoragePath: vmStoragePath, vmId: vmId, logger: logger)
    }

    func getVMStatus(vmId: String) async throws -> VMStatus {
        // A domain libvirtd does not have means this host does not manage the
        // VM. Reported honestly rather than as `.shutdown`, because the control
        // plane relies on the distinction to preserve a reconciled `.error`.
        do {
            let dom = try await domain(vmId)
            return LibvirtDomain.vmStatus(forRawState: try await state(of: dom, vmId: vmId))
        } catch let error where LibvirtFailure.isDomainMissing(error) {
            throw HypervisorServiceError.vmNotFound(vmId)
        } catch let error as HypervisorServiceError {
            // A budget overrun: the domain is likely fine behind a slow daemon,
            // so report `.unknown` rather than fabricating a power state.
            guard case .timeout = error else { throw error }
            logger.warning(
                "libvirt status query timed out; reporting unknown", metadata: ["strato.vm.id": .string(vmId)])
            return .unknown
        } catch {
            throw LibvirtFailure.hypervisorError(error, vmId: vmId, operation: "status")
        }
    }

    /// Re-adopts a VM whose domain outlived the agent.
    ///
    /// There is nothing to reconnect: libvirtd kept the domain, so adoption is
    /// a lookup and a state read. A domain that is *gone* raises
    /// `adoptionTargetGone`, which `Agent.adoptVM` answers by re-creating from
    /// the manifest spec — a define over the VM's existing disks, which is
    /// exactly the right recovery.
    func adoptVM(vmId: String, spec: VMSpec) async throws -> VMStatus {
        try requireBurstableSupport(vmId: vmId, resourceClass: spec.optionalResourceClass)
        let isBurstable = spec.optionalResourceClass?.policy.kind == .burstable
        if isBurstable { try beginBurstableTransition(vmId) }
        defer { if isBurstable { burstableTransitions.remove(vmId) } }
        do {
            let dom = try await domain(vmId)
            let status = LibvirtDomain.vmStatus(forRawState: try await state(of: dom, vmId: vmId))
            if let limits = try burstableLimits(spec, guestBytes: spec.memoryBytes) {
                let persisted = try DomainBurstableTuning.resourceClass(
                    in: try await inactiveDomainXML(dom, vmId: vmId))
                guard persisted == spec.resourceClass else {
                    throw ConvergenceError.blocked(
                        "Adopted QEMU definition does not contain its admitted resource class")
                }
                if LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) {
                    do {
                        try await verifyBurstableControls(vmId: vmId, limits: limits)
                    } catch let mismatch as ConvergenceError {
                        // Something else changed the limits, or an earlier agent
                        // stopped halfway through a resize. The admitted plan is
                        // the authority.
                        let layout = try DomainMemoryInventory.memoryLayout(
                            inDomainXML: try await domainXML(dom, vmId: vmId))
                        guard layout.bootBytes + (layout.virtioMem?.requestedBytes ?? 0) <= spec.memoryBytes
                        else { throw mismatch }
                        let live = LibvirtDomain.affectLiveAndConfig
                        try await setBurstableMemory(
                            dom, vmId: vmId, field: "hard_limit", bytes: limits.memoryMaxBytes, flags: live)
                        try await setBurstableMemory(
                            dom, vmId: vmId, field: "soft_limit", bytes: limits.memoryHighBytes, flags: live)
                        try await setBurstableWeight(dom, vmId: vmId, weight: limits.cpuWeight, flags: live)
                        try await defineBurstableControls(
                            dom, vmId: vmId, limits: limits, resourceClass: spec.optionalResourceClass,
                            guestBytes: spec.memoryBytes)
                        try await verifyBurstableControls(vmId: vmId, limits: limits)
                    }
                } else {
                    try await defineBurstableControls(
                        dom, vmId: vmId, limits: limits, resourceClass: spec.optionalResourceClass,
                        guestBytes: spec.memoryBytes)
                }
                return status
            }
            if memoryControllerAvailable, (status == .running || status == .paused) {
                // The two definitions can hold different sizes: a resize of a
                // VM with no memory device is written to the definition alone.
                // Each gets the ceiling for its own size, or the next boot
                // starts a larger guest under the running one's limit.
                for (xml, flags) in [
                    (try await domainXML(dom, vmId: vmId), LibvirtDomain.affectLive),
                    (try await inactiveDomainXML(dom, vmId: vmId), LibvirtDomain.affectConfig),
                ] {
                    let layout = try DomainMemoryInventory.memoryLayout(inDomainXML: xml)
                    try await setMemoryCeiling(
                        dom, vmId: vmId,
                        guestMemoryBytes: layout.bootBytes + (layout.virtioMem?.requestedBytes ?? 0),
                        flags: flags)
                }
            }
            logger.info(
                "Adopted libvirt domain",
                metadata: ["strato.vm.id": .string(vmId), "status": .string(status.protocolValue)])
            return status
        } catch let error where LibvirtFailure.isDomainMissing(error) {
            throw HypervisorServiceError.adoptionTargetGone(
                "libvirt has no domain named \(vmId); its definition is gone")
        } catch {
            throw LibvirtFailure.hypervisorError(error, vmId: vmId, operation: "adopt")
        }
    }

    // MARK: - Console

    /// The sockets the domain document bound, so `ConsoleSocketManager` and the
    /// noVNC relay need no libvirt knowledge at all. libvirt honours the paths
    /// rather than relocating them under its own runtime directory, which is
    /// what makes that true.
    ///
    /// Existence of the file is the authority: libvirtd creates them when the
    /// domain starts, and a headless VM never has a VNC socket at all — it
    /// cannot gain one without being recreated, since the display device is
    /// fixed in the domain definition.
    func consoleEndpoint(vmId: String) async throws -> ConsoleEndpoint? {
        let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId)
        let endpoint = ConsoleEndpoint(
            serialSocketPath: existingPath(VMDirectoryLayout.serialSocket(vmDirectory: vmDirectory)),
            consoleSocketPath: existingPath(VMDirectoryLayout.consoleSocket(vmDirectory: vmDirectory)),
            vncSocketPath: existingPath(QEMUGraphicsDevice.socketPath(vmDirectory: vmDirectory)))
        return endpoint.isEmpty ? nil : endpoint
    }

    /// Bootstrap must never certify emptiness from a cached pre-failure answer.
    func bootstrapWorkloadIDs() async -> Set<String>? {
        do {
            return try await call(
                "libvirt-bootstrap-inventory", vmId: Self.hostScope, seconds: StageBudget.statusQuerySeconds
            ) { client, deadline in
                let domains = try await client.connectListAllDomains(
                    needResults: 1, flags: LibvirtDomain.listAllDomains, deadline: deadline
                ).domains
                return Set(domains.map(\.name).filter(LibvirtDomain.isStratoDomainName))
            }
        } catch {
            logger.warning("Cannot corroborate missing manifest with libvirt", metadata: ["error": .string("\(error)")])
            return nil
        }
    }

    /// vCPUs and memory committed to the domains on this host — or nil if the
    /// daemon could not be read and this driver has never had an answer to
    /// serve.
    ///
    /// Nil rather than `(0, 0)` because the two are indistinguishable once they
    /// reach the scheduler, and STR-190 is what that cost: a decoder broken from
    /// the first sweep synthesized a zero here, the agent's manifest fallback
    /// never fired, and the node advertised its full capacity while running VMs.
    ///
    /// A query, not mirrored state — which is the point. `maxMem` is used
    /// rather than the live `memory` figure for two reasons: `memory` is the
    /// *current balloon setting*, so an inflated balloon would make a VM look
    /// like it had handed its grant back to the host when it has not; and where
    /// a spec asks for hot-plug headroom, the domain can grow into that
    /// headroom at any moment, so reserving it is the correct answer rather
    /// than a conservative one. For the overwhelmingly common VM with no
    /// headroom the two are the same number.
    func reservationInventory() async -> HypervisorReservationInventory? {
        do {
            // One `call`, not one per domain: the whole sweep shares a budget so
            // a host with many VMs cannot spend N budgets inside one heartbeat.
            let inventory = try await call(
                "libvirt-reservations", vmId: Self.hostScope, seconds: StageBudget.statusQuerySeconds
            ) { client, deadline in
                let domains = try await client.connectListAllDomains(
                    needResults: 1, flags: LibvirtDomain.listAllDomains, deadline: deadline
                ).domains.filter { LibvirtDomain.isStratoDomainName($0.name) }

                // Concurrently, not in sequence: the reads are independent and
                // already share one absolute deadline, so serializing them turns
                // a host's domain count into `N x RTT` inside a budget sized for
                // a single query — on a busy host, reliably unfinishable.
                let workloads = try await withThrowingTaskGroup(
                    of: (String, HostReservation).self
                ) { group in
                    for dom in domains {
                        group.addTask {
                            let info = try await client.domainGetInfo(dom: dom, deadline: deadline)
                            let reservation = LibvirtDomain.reservation(from: info)
                            return (
                                dom.name,
                                HostReservation(
                                    cpus: reservation.vcpus,
                                    memoryBytes: WorkloadMemoryReservation(
                                        guestBytes: reservation.memoryBytes,
                                        backendOverheadBytes: self.memoryOverheadBytes
                                    ).effectiveBytes)
                            )
                        }
                    }
                    var reservations: [String: HostReservation] = [:]
                    reservations.reserveCapacity(domains.count)
                    for try await (name, reservation) in group {
                        reservations[name] = reservation
                    }
                    return reservations
                }
                let reservation = workloads.values.reduce(HostReservation()) { total, workload in
                    total.addingSaturating(workload)
                }
                return HypervisorReservationInventory(
                    reservation: reservation,
                    workloadReservations: workloads)
            }
            lastKnownReservationInventory.record(inventory)
            return inventory
        } catch {
            return stale(lastKnownReservationInventory, "host reservation inventory", error)
        }
    }

    /// Serves a cached inventory answer after a live query failed, escalating
    /// the log as it ages.
    ///
    /// Serving the last answer beats serving an empty one — an empty VM list
    /// claims every VM here is gone, which is how an inventory consumer will
    /// read it, and zero reservations invite the scheduler to over-place the
    /// host. What deserved a bound is the *indefiniteness*: without one, "these
    /// are this second's figures" and "these are from an hour ago" differ only
    /// by a log line nobody reads, while the host goes on looking healthy. Past
    /// the threshold this says so at error level on every heartbeat.
    ///
    /// For reservations, the nil this returns when the driver has never answered
    /// travels to the agent, which substitutes its durable manifest (STR-196).
    /// For a VM-list caller it remains an explicit unknown. What it must never
    /// become is `[]` or `(0, 0)` here: those are claims about the host, and a
    /// sweep that has never once succeeded has no standing to make one.
    private func stale<T: Sendable>(
        _ inventory: LastKnownInventory<T>, _ what: String, _ error: any Error
    ) -> T? {
        switch inventory.fallback() {
        case .neverAnswered:
            logger.error(
                "Could not read \(what) from libvirt, and have never had an answer to fall back on",
                metadata: ["error": .string(error.localizedDescription)])
            return nil
        case .lastKnown(let value, let age, let badlyStale):
            let metadata: Logger.Metadata = [
                "error": .string(error.localizedDescription),
                "ageSeconds": .stringConvertible(age.components.seconds),
            ]
            if badlyStale {
                logger.error(
                    """
                    Still reporting \(what) from a libvirt answer that is now badly out of date; \
                    this host's advertised capacity and VM list cannot be trusted
                    """,
                    metadata: metadata)
            } else {
                logger.warning(
                    "Could not read \(what) from libvirt; reporting the last known answer", metadata: metadata)
            }
            return value
        }
    }

    // MARK: - Guest observation

    /// The guest agent's view — hostname and configured interfaces (issue #563)
    /// — asked of libvirtd rather than of the VM's `qga.sock` directly.
    ///
    /// Same source, same channel: libvirt talks to the guest agent over the
    /// `org.qemu.guest_agent.0` device the domain document binds, so what
    /// reaches the control plane does not change with the driver. What goes is
    /// the transport — the framing, the `guest-sync-delimited` resync and the
    /// one-client-at-a-time socket a direct qga client has to manage are
    /// libvirtd's problem now, and it multiplexes.
    ///
    /// Nil is the normal "no usable agent" answer — a guest with none
    /// installed, one still booting, a VM this host does not have — and never
    /// an error, since nothing converges on guest info.
    func guestInfo(vmId: String) async -> GuestInfo? {
        guard let dom = try? await domain(vmId) else { return nil }
        // Independent, so one failing does not cost the other: either answering
        // is a positive liveness signal, and `LibvirtGuestInfo.parse` reports
        // whichever came back.
        async let hostnameParams = optionalGuestQuery(vmId: vmId, stage: "libvirt-guest-info") {
            client, deadline in
            try await client.domainGetGuestInfo(
                dom: dom, types: LibvirtDomain.guestInfoHostname, flags: 0, deadline: deadline)
        }
        async let interfaces = optionalGuestQuery(vmId: vmId, stage: "libvirt-interface-addresses") {
            client, deadline in
            try await client.domainInterfaceAddresses(
                dom: dom, source: LibvirtDomain.interfaceAddressesFromAgent, flags: 0,
                deadline: deadline)
        }
        return LibvirtGuestInfo.parse(
            hostnameParams: await hostnameParams, interfaces: await interfaces)
    }

    /// Runs one guest-agent query, turning every failure into nil.
    ///
    /// Bounded by `guestAgentSeconds` like the qga path it replaces, and
    /// deliberately blind to *why* it failed: an unreachable agent, a guest
    /// that has none, and a daemon that answered with an error are all "no
    /// information this poll", and the slow-poll loop has nowhere to put a
    /// distinction between them.
    private func optionalGuestQuery<T: Sendable>(
        vmId: String, stage: String,
        _ operation: @escaping @Sendable (LibvirtClient, NIODeadline) async throws -> T
    ) async -> T? {
        do {
            return try await call(stage, vmId: vmId, seconds: StageBudget.guestAgentSeconds, operation)
        } catch {
            if !LibvirtFailure.isGuestAgentUnavailable(error) {
                logger.debug(
                    "Guest observation query failed",
                    metadata: [
                        "strato.vm.id": .string(vmId), "stage": .string(stage),
                        "error": .string(error.localizedDescription),
                    ])
            }
            return nil
        }
    }

    /// Balloon statistics, read from libvirt rather than a dedicated QMP
    /// monitor. The three-monitor layout the QEMU path needs — one for
    /// lifecycle, one for re-adoption, one for stats, because a QMP server
    /// socket admits one client at a time — has no counterpart here: libvirt
    /// owns the monitor and multiplexes.
    ///
    /// Nil for a guest whose virtio_balloon driver has not reported, which is a
    /// normal "no stats" outcome and never an error.
    func memoryStats(vmId: String) async -> VMMemoryStats? {
        do {
            let dom = try await domain(vmId)
            let stats = try await call(
                "libvirt-memory-stats", vmId: vmId, seconds: StageBudget.guestAgentSeconds
            ) { client, deadline in
                try await client.domainMemoryStats(
                    dom: dom, maxStats: LibvirtDomain.memoryStatSlots, flags: 0, deadline: deadline)
            }
            return LibvirtMemoryStats.parse(stats)
        } catch {
            return nil
        }
    }

    /// True for any domain libvirtd has, running or not.
    ///
    /// This reads as a lie about "live session" and is not: the *question* the
    /// volume reconciler asks with it is whether recording an attachment is
    /// enough to realize it. The protocol documents the false branch as "is
    /// already realized by having been recorded, since the spawn path rebuilds
    /// a VM's disk set from the recorded volumes" — and this driver does not
    /// rebuild anything. Its boot reads the domain document, and the only thing
    /// that ever rewrites that is `redefineVM`, which deliberately touches no
    /// device the VM already has (STR-187) — so an attachment that is only
    /// recorded is realized on no boot, ever.
    ///
    /// Answering true routes every attach to `attachDisk`, which writes the
    /// disk into the domain document as well as into the running guest. The
    /// alternative — recording the attachment and waiting for a boot to realize
    /// it — converges the volume, shows it attached in the UI, and leaves the
    /// guest without it forever.
    ///
    /// Only libvirt saying it has no such domain is a false (STR-489). A
    /// timeout or a lost connection is thrown, because false here means "the
    /// record is the realization" and nothing would ever plug the disk in.
    func hasLiveSession(vmId: String) async throws -> Bool {
        do {
            _ = try await domain(vmId)
            return true
        } catch let error where LibvirtFailure.isDomainMissing(error) {
            return false
        } catch let error as HypervisorServiceError {
            throw error
        } catch {
            throw LibvirtFailure.hypervisorError(error, vmId: vmId, operation: "lookup")
        }
    }

    // MARK: - Disk hot-plug

    // MARK: - Network hot-plug

    func attachNetworkInterface(
        vmId: String, spec: NetworkSpec, attachment: ResolvedNetworkAttachment
    ) async throws {
        try await perform("attach-network", vmId: vmId) {
            guard spec.hasMacAddress, let mac = MACAddress(spec.macAddress) else {
                throw HypervisorServiceError.invalidConfiguration(
                    "VM network hot-plug requires a valid stable unicast MAC address")
            }
            let macAddress = mac.description
            let dom = try await domain(vmId)
            let definitions = try await definitions(dom, vmId: vmId)
            let present = { (xml: String) in
                try DomainNetworkInventory.macAddresses(inDomainXML: xml).contains(macAddress)
            }
            guard
                let flags = LibvirtDomain.attachFlags(
                    inLive: try definitions.live.map(present), inConfig: try present(definitions.persistent))
            else {
                logger.info(
                    "Network interface is already present; treating the attach as a no-op",
                    metadata: ["strato.vm.id": .string(vmId), "mac": .string(macAddress)])
                return
            }
            let xml = try DomainDeviceXML.hotplugNetwork(attachment)
            do {
                try await call("libvirt-attach-network", vmId: vmId) { client, deadline in
                    try await client.domainAttachDeviceFlags(
                        dom: dom, xml: xml, flags: flags, deadline: deadline)
                }
            } catch let error where LibvirtFailure.isPCISlotsExhausted(error) {
                let label = spec.hasDeviceName ? spec.deviceName : "network interface"
                throw HypervisorServiceError.invalidConfiguration(
                    "VM \(vmId) has no free PCIe root port to attach \(label). A running domain's ports "
                        + "cannot be added to, so this will not succeed on retry: stop and start the VM, "
                        + "which redefines it with fresh spare ports, or attach the interface while it is stopped.")
            }
        }
    }

    func detachNetworkInterface(vmId: String, spec: NetworkSpec) async throws {
        try await perform("detach-network", vmId: vmId) {
            guard spec.hasMacAddress, let mac = MACAddress(spec.macAddress) else {
                throw HypervisorServiceError.invalidConfiguration(
                    "VM network hot-unplug requires a valid stable unicast MAC address")
            }
            let macAddress = mac.description
            let dom = try await domain(vmId)
            let didDetach = try await DomainNetworkDetachConvergence.run {
                let isLive = LibvirtDomain.holdsResources(
                    rawState: try await state(of: dom, vmId: vmId))
                let liveDomainXML = isLive ? try await domainXML(dom, vmId: vmId) : nil
                let persistentDomainXML = try await inactiveDomainXML(dom, vmId: vmId)
                return try DomainNetworkDetachPlan(
                    macAddress: macAddress,
                    liveDomainXML: liveDomainXML,
                    inactiveDomainXML: persistentDomainXML)
            } detach: { scope in
                let stage: String
                let flags: UInt32
                switch scope {
                case .live:
                    stage = "libvirt-detach-network-live"
                    flags = LibvirtDomain.affectLive
                case .config:
                    stage = "libvirt-detach-network-config"
                    flags = LibvirtDomain.affectConfig
                }
                let xml = DomainDeviceXML.detachNetwork(macAddress: macAddress)
                try await call(stage, vmId: vmId) { client, deadline in
                    try await client.domainDetachDeviceFlags(
                        dom: dom, xml: xml, flags: flags, deadline: deadline)
                }
                try await waitForNetworkInterfaceAbsent(
                    macAddress: macAddress, scope: scope, dom: dom, vmId: vmId)
            }
            if !didDetach {
                logger.info(
                    "Network interface is already absent from live and persistent definitions; treating the detach as a no-op",
                    metadata: ["strato.vm.id": .string(vmId), "mac": .string(macAddress)])
            }
        }
    }

    /// Plugs `volumeId` into the VM's domain, live and in its definition.
    ///
    /// The guest device name is chosen here rather than taken from
    /// `deviceName`: that is a control-plane label ("disk1") which nothing
    /// constrains to be unique or to look like a device, and the same reasoning
    /// keeps `DomainXMLBuilder.targetDeviceName` from trusting it at create
    /// time. Asking the domain which names it has taken is the only answer that
    /// cannot collide.
    ///
    /// Idempotent: a volume whose serial the running guest and the definition
    /// both carry is not attached twice, one that only one of them carries is
    /// added to the other, and its persistent boot metadata is still reconciled.
    /// That second half repairs a retry after the device landed but the
    /// definition rewrite failed.
    func attachDisk(
        vmId: String, volumeId: String, attachment: DiskAttachment, deviceName: String,
        readonly: Bool, blockPolicy: AppliedBlockDevicePolicy?,
        orderedBootVolumeIds: [String], ioLimits: VolumeIOLimits?
    ) async throws {
        try await perform("attach-disk", vmId: vmId) {
            let dom = try await domain(vmId)
            let definitions = try await definitions(dom, vmId: vmId)
            let liveDisks = try definitions.live.map(DomainDiskInventory.disks(inDomainXML:))
            let persistentDisks = try DomainDiskInventory.disks(inDomainXML: definitions.persistent)
            let inLive = liveDisks.map { DomainDiskInventory.disk(forVolume: volumeId, in: $0) }
            let inConfig = DomainDiskInventory.disk(forVolume: volumeId, in: persistentDisks)
            // A volume that landed in only one definition keeps its target in
            // the other; both must agree for the throttle applied below.
            let existingTarget = (inLive ?? nil)?.target ?? inConfig?.target
            let flags = LibvirtDomain.attachFlags(
                inLive: inLive.map { $0 != nil }, inConfig: inConfig != nil)
            if flags == nil {
                logger.info(
                    "Volume is already attached to this domain; reconciling its persistent boot order",
                    metadata: [
                        "strato.vm.id": .string(vmId), "volumeId": .string(volumeId),
                        "target": .string(existingTarget ?? "unknown"),
                    ])
            }
            if let flags {
                let target =
                    existingTarget
                    ?? DomainDiskInventory.nextTargetDevice(after: (liveDisks ?? []) + persistentDisks)
                let xml = try DomainDeviceXML.hotplugDisk(
                    attachment: attachment, target: target, readonly: readonly, volumeId: volumeId,
                    blockPolicy: blockPolicy, ioLimits: ioLimits)

                logger.info(
                    "Attaching disk to libvirt domain",
                    metadata: [
                        "strato.vm.id": .string(vmId), "volumeId": .string(volumeId),
                        "deviceName": .string(deviceName), "target": .string(target),
                        "attachment": .string(String(describing: attachment)),
                        "readonly": .stringConvertible(readonly),
                    ])
                do {
                    try await call("libvirt-attach-disk", vmId: vmId) { client, deadline in
                        try await client.domainAttachDeviceFlags(
                            dom: dom, xml: xml, flags: flags, deadline: deadline)
                    }
                } catch let error where LibvirtFailure.isPCISlotsExhausted(error) {
                    // libvirt's own text is accurate and completely unactionable:
                    // it names a full root complex without saying that the complex
                    // cannot be grown under a running guest, so the natural response
                    // — retry, or free something — is wasted. The remedy is a power
                    // cycle, and it is one only because `redefineVM` tops the spare
                    // ports back up before every boot (STR-187); before that the
                    // only remedy was recreating the VM. Every VM defined before
                    // STR-192 reserved no usable spares at all, so this is the
                    // fleet's error until each of those has been stopped once.
                    throw HypervisorServiceError.invalidConfiguration(
                        "VM \(vmId) has no free PCIe root port to attach volume \(volumeId) into. A running "
                            + "domain's ports cannot be added to, so this will not succeed on retry: stop and start "
                            + "the VM, which redefines it with fresh spare ports, or attach the volume while it is "
                            + "stopped.")
                }
                logger.info(
                    "Disk attached",
                    metadata: [
                        "strato.vm.id": .string(vmId), "volumeId": .string(volumeId),
                        "target": .string(target),
                    ])
            }

            // Replace both dimensions even on an idempotent attach. A retry
            // after the device landed but before its throttle did must repair
            // the same disk rather than report the attachment as complete.
            let attachedDisks = try await domainDisks(dom, vmId: vmId)
            guard let attached = DomainDiskInventory.disk(forVolume: volumeId, in: attachedDisks) else {
                throw HypervisorServiceError.diskError(
                    "volume \(volumeId) was not present after libvirt attached it to VM \(vmId)")
            }
            try await applyDiskIOLimits(
                dom: dom, vmId: vmId, target: attached.target, limits: ioLimits)

            // A live hot-plug cannot change what the guest already booted
            // from, so its device fragment intentionally carries no `<boot>`.
            // The CONFIG half above first makes the new disk durable; this
            // single redefine then renumbers the complete inactive disk set
            // atomically for the next boot. It also runs on idempotent retries,
            // repairing a prior attach whose redefine failed after the device
            // itself had already landed.
            guard
                let persistentXML = try DomainRedefinition.applyingBootOrder(
                    toInactiveDomainXML: try await inactiveDomainXML(dom, vmId: vmId),
                    orderedVolumeIds: orderedBootVolumeIds)
            else { return }
            _ = try await call(
                "libvirt-define-disk-boot-order", vmId: vmId,
                seconds: StageBudget.hypervisorSpawnSeconds
            ) { client, deadline in
                try await client.domainDefineXML(xml: persistentXML, deadline: deadline)
            }
            logger.info(
                "Updated the persistent libvirt disk boot order",
                metadata: [
                    "strato.vm.id": .string(vmId),
                    "orderedVolumeIds": .string(orderedBootVolumeIds.joined(separator: ",")),
                ])
        }
    }

    /// Replaces a disk's live and persistent throttle and proves the result by
    /// reading the values back from libvirt before returning to reconciliation.
    func setDiskIOLimits(vmId: String, volumeId: String, limits: VolumeIOLimits?) async throws {
        try await perform("set-disk-io-limits", vmId: vmId) {
            let dom = try await domain(vmId)
            let disks = try await domainDisks(dom, vmId: vmId)
            guard let disk = DomainDiskInventory.disk(forVolume: volumeId, in: disks) else {
                throw HypervisorServiceError.diskError(
                    "volume \(volumeId) is not attached to VM \(vmId)")
            }
            try await applyDiskIOLimits(
                dom: dom, vmId: vmId, target: disk.target, limits: limits)
        }
    }

    func diskBlockPolicy(vmId: String, volumeId: String, requestedMode: VolumeBlockMode)
        async throws -> AppliedBlockDevicePolicy
    {
        try await perform("read-disk-block-policy", vmId: vmId) {
            let dom = try await domain(vmId)
            return try DomainDiskInventory.blockPolicy(
                inDomainXML: try await domainXML(dom, vmId: vmId),
                volumeId: volumeId, requestedMode: requestedMode)
        }
    }

    func diskIOLimits(vmId: String, volumeId: String) async throws -> VolumeIOLimits {
        try await perform("read-disk-io-limits", vmId: vmId) {
            let dom = try await domain(vmId)
            let disks = try await domainDisks(dom, vmId: vmId)
            guard let disk = DomainDiskInventory.disk(forVolume: volumeId, in: disks) else {
                throw HypervisorServiceError.diskError(
                    "volume \(volumeId) is not attached to VM \(vmId)")
            }
            return try await readDiskIOLimits(dom: dom, vmId: vmId, target: disk.target)
        }
    }

    func diskIOCounterSample(vmId: String, volumeId: String) async -> VolumeIOCounterSample? {
        do {
            let dom = try await domain(vmId)
            guard LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId)) else {
                return nil
            }
            guard let incarnation = await qemuProcessIncarnation(vmId: vmId) else { return nil }
            let disks = try await domainDisks(dom, vmId: vmId)
            guard let disk = DomainDiskInventory.disk(forVolume: volumeId, in: disks) else { return nil }
            let stats = try await call("libvirt-disk-io-stats", vmId: vmId) { client, deadline in
                try await client.domainBlockStats(
                    dom: dom, path: disk.target, deadline: deadline)
            }
            // Pair the counters only with a process identity that remained
            // stable for the whole read. A restart on either side of the
            // libvirt call establishes a fresh baseline next time.
            let incarnationAfterRead = await qemuProcessIncarnation(vmId: vmId)
            guard incarnation == incarnationAfterRead,
                let counters = VolumeIOCounters(stats)
            else { return nil }
            return VolumeIOCounterSample(counters: counters, incarnation: incarnation)
        } catch {
            logger.debug(
                "Could not sample live disk I/O counters",
                metadata: [
                    "strato.vm.id": .string(vmId), "volumeId": .string(volumeId),
                    "error": .string(error.localizedDescription),
                ])
            return nil
        }
    }

    private func qemuProcessIncarnation(vmId: String) async -> String? {
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            guard
                let pidData = fileManager.contents(atPath: "/run/libvirt/qemu/\(vmId).pid")
            else { return nil }
            let pidFile = String(decoding: pidData, as: UTF8.self)
            guard let processID = LinuxProcessIncarnation.processID(fromPIDFile: pidFile),
                let statData = fileManager.contents(atPath: "/proc/\(processID)/stat")
            else { return nil }
            return LinuxProcessIncarnation.token(
                processID: processID,
                processStat: String(decoding: statData, as: UTF8.self))
        }.value
    }

    private func applyDiskIOLimits(
        dom: Domain, vmId: String, target: String, limits: VolumeIOLimits?
    ) async throws {
        let flags = try await deviceFlags(dom, vmId: vmId)
        let parameters = DomainBlockIOTune.parameters(for: limits)
        try await call("libvirt-set-disk-io-limits", vmId: vmId) { client, deadline in
            try await client.domainSetBlockIOTune(
                dom: dom, disk: target, params: parameters,
                flags: flags, deadline: deadline)
        }

        let applied = try await readDiskIOLimits(dom: dom, vmId: vmId, target: target)
        let appliedIOPS = applied.optionalIopsTotal
        let appliedBPS = applied.optionalBpsTotal
        let requestedIOPS = limits.flatMap { $0.optionalIopsTotal }
        let requestedBPS = limits.flatMap { $0.optionalBpsTotal }
        guard appliedIOPS == requestedIOPS, appliedBPS == requestedBPS else {
            throw HypervisorServiceError.diskError(
                "libvirt read back volume target \(target) with IOPS/BPS limits "
                    + "\(String(describing: appliedIOPS))/\(String(describing: appliedBPS)); "
                    + "requested \(String(describing: requestedIOPS))/\(String(describing: requestedBPS))")
        }
    }

    private func readDiskIOLimits(
        dom: Domain, vmId: String, target: String
    ) async throws -> VolumeIOLimits {
        let result = try await call("libvirt-read-disk-io-limits", vmId: vmId) { client, deadline in
            try await client.domainGetBlockIOTune(
                dom: dom, disk: target,
                nparams: Int32(RemoteProtocolConstants.domainBlockIOTuneParametersMax),
                flags: 0, deadline: deadline)
        }
        return DomainBlockIOTune.limits(from: result.params)
    }

    /// Detach from each definition independently, then prove the disk is gone.
    /// A successful hot-unplug request can precede the guest releasing it.
    func detachDisk(vmId: String, volumeId: String, deviceName: String) async throws {
        let seedPath = VMDirectoryLayout.cloudInitISO(
            vmDirectory: VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId))
        try await perform("detach-disk", vmId: vmId) {
            let dom = try await domain(vmId)
            let isLive = LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId))
            let scopes: [UInt32] =
                isLive
                ? [LibvirtDomain.affectLive, LibvirtDomain.affectConfig]
                : [LibvirtDomain.affectConfig]
            for scope in scopes {
                let xml =
                    scope == LibvirtDomain.affectLive
                    ? try await domainXML(dom, vmId: vmId)
                    : try await inactiveDomainXML(dom, vmId: vmId)
                let disks = try DomainDiskInventory.disks(inDomainXML: xml)
                guard let disk = DomainDiskInventory.disk(forVolume: volumeId, in: disks) else {
                    // Seed media is not a volume. Any other disk with no
                    // identity, however, cannot prove that this volume is
                    // absent.
                    let anonymous = DomainDiskInventory.unidentifiedDisks(in: disks, seedPath: seedPath)
                    guard anonymous.isEmpty else {
                        throw HypervisorServiceError.diskError(
                            "Cannot prove volume \(volumeId) is detached: VM \(vmId) has disks without serial identities"
                        )
                    }
                    continue
                }
                try await call("libvirt-detach-disk", vmId: vmId) { client, deadline in
                    try await client.domainDetachDeviceFlags(
                        dom: dom, xml: DomainDeviceXML.detachDisk(disk), flags: scope, deadline: deadline)
                }
                try await Self.waitForDiskRemoval(volumeId: volumeId, vmId: vmId) {
                    if scope == LibvirtDomain.affectLive {
                        let stillLive = LibvirtDomain.holdsResources(
                            rawState: try await self.state(of: dom, vmId: vmId))
                        if !stillLive { return false }
                    }
                    let observedXML =
                        scope == LibvirtDomain.affectLive
                        ? try await self.domainXML(dom, vmId: vmId)
                        : try await self.inactiveDomainXML(dom, vmId: vmId)
                    let remaining = try DomainDiskInventory.disks(inDomainXML: observedXML)
                    return DomainDiskInventory.disk(forVolume: volumeId, in: remaining) != nil
                }
            }
        }
    }

    // MARK: - Online resize (issue #568)

    /// Converges a VM's vCPU count and memory size on `spec`, within the
    /// headroom the *domain* was defined with.
    ///
    /// The QEMU driver's `SpawnSizing`/`vmSpawnSizing` have no counterpart:
    /// that bookkeeping exists because a spawned process's `maxcpus`/`maxmem`
    /// are only knowable to whoever spawned it, while here the ceiling is in
    /// the domain's own `<vcpu>` and `<maxMemory>` — read back off the domain
    /// rather than predicted. A memory target *above* that ceiling is the one
    /// case libvirt does not report, because nothing reaches libvirt at all:
    /// virtio-mem's `<requested>` clamps to the region, so `resizeMemory` raises
    /// it here instead, naming the boot that would fix it.
    ///
    /// Semantics are the QEMU path's, with the persistent-domain correction
    /// this driver requires. A live change that succeeds must also reach
    /// `CONFIG`, because the next boot reads libvirt's definition rather than
    /// respawning from the agent's recorded spec. So:
    ///
    /// - **vCPU growth** applies live and to the definition.
    /// - **vCPU shrink** is rejected on a running domain. Guest support for
    ///   unplug is unreliable, and a config-only write is not an online resize.
    /// - **Memory** moves through the virtio-mem device's `<requested>` where
    ///   the VM has one, live and in the definition; a VM with no device gets
    ///   its new size written to the definition alone.
    /// - **The balloon target** is best-effort and live only: it is a request
    ///   the guest may ignore, and `domainMemoryStats`' `actualBalloon` on the
    ///   next poll is what says whether memory came back.
    func resizeVM(vmId: String, spec: VMSpec) async throws {
        try requireBurstableSupport(vmId: vmId, resourceClass: spec.optionalResourceClass)
        try await perform("resize", vmId: vmId) {
            let isBurstable = spec.optionalResourceClass?.policy.kind == .burstable
            if isBurstable { try beginBurstableTransition(vmId) }
            defer { if isBurstable { burstableTransitions.remove(vmId) } }
            let dom = try await domain(vmId)
            let info = try await call(
                "libvirt-domain-info", vmId: vmId, seconds: StageBudget.statusQuerySeconds
            ) { client, deadline in
                try await client.domainGetInfo(dom: dom, deadline: deadline)
            }
            let layout = try DomainMemoryInventory.memoryLayout(
                inDomainXML: try await domainXML(dom, vmId: vmId))
            // The reconciler also plans an offline vCPU shrink. State still
            // decides the flags: `AFFECT_LIVE` against an inactive domain is
            // `VIR_ERR_OPERATION_INVALID`.
            let live = LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId))
            // `layout` describes the running guest when there is one. What the
            // next boot reads is the persistent definition, and the two differ
            // after any change written to the definition alone (STR-499).
            let defined =
                live
                ? try DomainMemoryInventory.memoryLayout(
                    inDomainXML: try await inactiveDomainXML(dom, vmId: vmId))
                : layout
            let currentGuestMemory = layout.bootBytes + (layout.virtioMem?.requestedBytes ?? 0)
            let targetGuestMemory =
                layout.virtioMem.flatMap { _ in
                    layout.requestedBytes(forTotal: spec.memoryBytes)
                }.map { layout.bootBytes + $0 } ?? spec.memoryBytes
            // Without virtio-mem, a live memory resize is persistent-only. Its
            // live QEMU process keeps its old limit until that definition boots.
            let ceilingFlags =
                live && layout.virtioMem != nil
                ? LibvirtDomain.affectLiveAndConfig : LibvirtDomain.affectConfig
            // A definition-only ceiling is compared with the definition's own
            // size. Against the running guest's, a resize up and back down
            // would leave the larger ceiling behind.
            let ceilingBaseline =
                live && layout.virtioMem == nil && defined.virtioMem == nil
                ? defined.bootBytes : currentGuestMemory

            if let target = try burstableLimits(spec, guestBytes: targetGuestMemory) {
                if live && layout.virtioMem == nil && targetGuestMemory != currentGuestMemory {
                    throw ConvergenceError.blocked(
                        "Burstable memory changes require guest hotplug support or a stopped VM")
                }
                if live {
                    let priorXML = try await inactiveDomainXML(dom, vmId: vmId)
                    let priorClass = try DomainBurstableTuning.resourceClass(in: priorXML)
                    let priorGrant =
                        try DomainBurstableTuning.acknowledgedGuestGrant(in: priorXML) ?? currentGuestMemory
                    guard
                        let current = try BurstableResourceLimits.plan(
                            resourceClass: priorClass, guestGrantBytes: priorGrant,
                            backendOverheadBytes: try burstableOverhead(in: priorXML))
                    else {
                        throw ConvergenceError.blocked("Running QEMU has no admitted burstable runtime definition")
                    }
                    try await BurstableRuntimeTransition.apply(
                        current: current, target: target, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes,
                        setHigh: {
                            try await self.setBurstableMemory(
                                dom, vmId: vmId, field: "soft_limit", bytes: $0,
                                flags: LibvirtDomain.affectLiveAndConfig)
                        },
                        setMaximum: {
                            try await self.setBurstableMemory(
                                dom, vmId: vmId, field: "hard_limit", bytes: $0,
                                flags: LibvirtDomain.affectLiveAndConfig)
                        },
                        setWeight: { weight in
                            try await self.setBurstableWeight(
                                dom, vmId: vmId, weight: weight, flags: LibvirtDomain.affectLiveAndConfig)
                        },
                        resizeGuest: {
                            try await self.resizeCPUs(
                                dom, vmId: vmId, spec: spec, currentCPUs: Int(info.nrVirtCpu), live: live)
                            try await self.resizeMemory(
                                dom, vmId: vmId, spec: spec, layout: layout, defined: defined, live: live)
                        },
                        verify: { try await self.verifyBurstableControls(vmId: vmId, limits: $0) },
                        verifyExisting: {
                            try await self.verifyBurstableControls(vmId: vmId, limits: $0, alternativeLimits: $1)
                        })
                } else {
                    try await resizeCPUs(dom, vmId: vmId, spec: spec, currentCPUs: Int(info.nrVirtCpu), live: false)
                    try await resizeMemory(
                        dom, vmId: vmId, spec: spec, layout: layout, defined: defined, live: false)
                }
                try await defineBurstableControls(
                    dom, vmId: vmId, limits: target, resourceClass: spec.optionalResourceClass,
                    guestBytes: targetGuestMemory)
                if live { await applyBalloonTarget(dom, vmId: vmId, spec: spec, layout: layout) }
                return
            }
            if memoryControllerAvailable, spec.memoryBytes > ceilingBaseline {
                try await setMemoryCeiling(
                    dom, vmId: vmId, guestMemoryBytes: targetGuestMemory, flags: ceilingFlags)
            }

            try await resizeCPUs(
                dom, vmId: vmId, spec: spec, currentCPUs: Int(info.nrVirtCpu), live: live)
            try await resizeMemory(dom, vmId: vmId, spec: spec, layout: layout, defined: defined, live: live)
            if memoryControllerAvailable, spec.memoryBytes < ceilingBaseline {
                try await setMemoryCeiling(
                    dom, vmId: vmId, guestMemoryBytes: targetGuestMemory, flags: ceilingFlags)
            }
            if live {
                await applyBalloonTarget(dom, vmId: vmId, spec: spec, layout: layout)
            }
        }
    }

    func resourceEnforcementEvidence(
        vmId: String, application: ResourceEnforcementProducer.Application,
        desired: BurstableResourceLimits
    ) async -> WorkloadResourceLimitsEvidence {
        do {
            try requireBurstableSupport(vmId: vmId, resourceClass: application.resourceClass)
            return try await perform("verify resource enforcement", vmId: vmId) {
                let dom = try await domain(vmId)
                let persistent = try await inactiveDomainXML(dom, vmId: vmId)
                let live = try await domainXML(dom, vmId: vmId)
                let layout = try DomainMemoryInventory.memoryLayout(inDomainXML: live)
                let info = try await call("libvirt-enforcement-info", vmId: vmId) { client, deadline in
                    try await client.domainGetInfo(dom: dom, deadline: deadline)
                }
                guard try DomainBurstableTuning.resourceClass(in: persistent) == application.resourceClass,
                    try DomainBurstableTuning.acknowledgedGuestGrant(in: persistent) == application.guestBytes,
                    layout.bootBytes + (layout.virtioMem?.requestedBytes ?? 0) == application.guestBytes,
                    Int(info.nrVirtCpu) == application.cpuCount
                else {
                    throw ConvergenceError.blocked(
                        "Applied QEMU snapshot/grant differs from the convergence binding")
                }
                return await resourceLimitsEvidence(vmId: vmId, desired: desired)
            }
        } catch {
            return .sample(limits: desired, boundary: nil, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes)
        }
    }

    func resourceLimitsEvidence(vmId: String, desired: BurstableResourceLimits) async -> WorkloadResourceLimitsEvidence
    {
        let pageSize = BurstableCgroupEnforcement.hostPageSizeBytes
        do {
            let boundary = try await burstableBoundary(vmId)
            try BurstableQEMUOwnership.verify(
                vmID: vmId, boundary: boundary, limits: desired, pageSize: pageSize,
                pidFilePath: "/run/libvirt/qemu/\(vmId).pid", requireMatchingLimits: false)
            return .sample(limits: desired, boundary: boundary, pageSize: pageSize, ownershipVerified: true)
        } catch {
            return .sample(limits: desired, boundary: nil, pageSize: pageSize)
        }
    }

    private func requireBurstableSupport(vmId: String, resourceClass: WorkloadResourceClassSnapshot?) throws {
        try BurstableRuntimeGate.requireSupport(resourceClass: resourceClass, enforcement: burstableEnforcement)
        guard resourceClass?.policy.kind == .burstable else { return }
        guard memoryControllerAvailable else { throw ConvergenceError.blocked("Memory controller is unavailable") }
        try BurstableCgroupEnforcement.requireDelegatedControllers()
    }

    private func burstableLimits(_ spec: VMSpec, guestBytes: Int64) throws -> BurstableResourceLimits? {
        try BurstableResourceLimits.plan(
            spec: spec, guestGrantBytes: guestBytes, hostOverheadBytes: memoryOverheadBytes)
    }

    /// The allowance for QEMU itself that this definition's limits include.
    private func burstableOverhead(in xml: String) throws -> Int64 {
        try DomainBurstableTuning.acknowledgedOverhead(in: xml) ?? memoryOverheadBytes
    }

    private func persistedBurstableLimits(_ dom: Domain, vmId: String) async throws -> BurstableResourceLimits? {
        let xml = try await inactiveDomainXML(dom, vmId: vmId)
        let snapshot = try DomainBurstableTuning.resourceClass(in: xml)
        try requireBurstableSupport(vmId: vmId, resourceClass: snapshot)
        guard snapshot?.policy.kind == .burstable else { return nil }
        let layout = try DomainMemoryInventory.memoryLayout(inDomainXML: xml)
        return try BurstableResourceLimits.plan(
            resourceClass: snapshot,
            guestGrantBytes: layout.bootBytes + (layout.virtioMem?.requestedBytes ?? 0),
            backendOverheadBytes: try burstableOverhead(in: xml))
    }

    private static let burstableTransitionInFlight = ConvergenceError.blocked(
        "A libvirt resource operation is already in flight for this workload")

    private func beginBurstableTransition(_ vmId: String) throws {
        guard burstableTransitions.insert(vmId).inserted else { throw Self.burstableTransitionInFlight }
    }

    /// The cgroups of the domain's current run. Looked up each time, because the
    /// runtime id in the path changes whenever the domain starts.
    private func burstableBoundary(_ vmId: String) async throws -> BurstableCgroupBoundary {
        let dom = try await domain(vmId)
        guard let boundary = BurstableCgroupBoundary.libvirtQEMU(domainID: dom.id, name: dom.name) else {
            throw ConvergenceError.blocked("libvirt reports no running machine scope for this workload")
        }
        return boundary
    }

    /// Requires the kernel to show the admitted limits.
    ///
    /// libvirt hands the CPU weight to systemd, which may write it to the scope
    /// shortly after libvirt has answered, so a mismatch gets a short grace
    /// period before it counts.
    private func verifyBurstableControls(
        vmId: String, limits: BurstableResourceLimits, alternativeLimits: BurstableResourceLimits? = nil
    ) async throws {
        let boundary = try await burstableBoundary(vmId)
        let deadline = ContinuousClock.now + Self.burstableReadbackGrace
        while true {
            do {
                return try BurstableQEMUOwnership.verify(
                    vmID: vmId, boundary: boundary, limits: limits,
                    pageSize: BurstableCgroupEnforcement.hostPageSizeBytes,
                    pidFilePath: "/run/libvirt/qemu/\(vmId).pid", alternativeLimits: alternativeLimits)
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private static let burstableReadbackGrace: Duration = .seconds(2)

    private func defineBurstableControls(
        _ dom: Domain, vmId: String, limits: BurstableResourceLimits, resourceClass: WorkloadResourceClassSnapshot?,
        guestBytes: Int64
    ) async throws {
        guard
            let xml = try DomainBurstableTuning.updating(
                in: try await inactiveDomainXML(dom, vmId: vmId), limits: limits,
                pageSize: BurstableCgroupEnforcement.hostPageSizeBytes, resourceClass: resourceClass,
                guestGrantBytes: guestBytes)
        else { return }
        _ = try await call("libvirt-burstable-define", vmId: vmId, seconds: StageBudget.hypervisorSpawnSeconds) {
            client, deadline in
            try await client.domainDefineXML(xml: xml, deadline: deadline)
        }
    }

    private func setBurstableMemory(_ dom: Domain, vmId: String, field: String, bytes: Int64, flags: UInt32)
        async throws
    {
        try await call("libvirt-burstable-memory", vmId: vmId) { client, deadline in
            try await client.domainSetMemoryParameters(
                dom: dom, params: [TypedParam(field: field, value: .ullong(UInt64(bytes / 1024)))], flags: flags,
                deadline: deadline)
        }
    }

    private func setBurstableWeight(_ dom: Domain, vmId: String, weight: Int, flags: UInt32) async throws {
        try await call("libvirt-burstable-weight", vmId: vmId) { client, deadline in
            try await client.domainSetSchedulerParametersFlags(
                dom: dom, params: [TypedParam(field: "cpu_shares", value: .ullong(UInt64(weight)))],
                flags: flags, deadline: deadline)
        }
    }

    private func setMemoryCeiling(
        _ dom: Domain, vmId: String, guestMemoryBytes: Int64, flags: UInt32
    ) async throws {
        let hardLimit = QEMUMemoryCeiling.kibibytes(
            guestMemoryBytes: guestMemoryBytes, overheadBytes: memoryOverheadBytes)
        try await call("libvirt-memory-ceiling", vmId: vmId) { client, deadline in
            try await client.domainSetMemoryParameters(
                dom: dom,
                params: [TypedParam(field: "hard_limit", value: .ullong(hardLimit))],
                flags: flags,
                deadline: deadline)
        }
    }

    private func resizeCPUs(
        _ dom: Domain, vmId: String, spec: VMSpec, currentCPUs: Int, live: Bool
    ) async throws {
        guard
            let flags = try LibvirtDomain.vcpuResizeFlags(
                current: currentCPUs, target: Int(spec.cpus), domainIsLive: live)
        else { return }
        let growing = spec.cpus > currentCPUs
        try await call("libvirt-resize-cpus", vmId: vmId) { client, deadline in
            try await client.domainSetVCPUSFlags(
                dom: dom, nvcpus: UInt32(clamping: spec.cpus), flags: flags, deadline: deadline)
        }
        logger.info(
            live
                ? "Hot-added vCPUs"
                : "vCPU \(growing ? "grow" : "shrink") written to the stopped domain definition",
            metadata: [
                "strato.vm.id": .string(vmId), "from": .stringConvertible(currentCPUs),
                "to": .stringConvertible(spec.cpus),
            ])
    }

    private func resizeMemory(
        _ dom: Domain, vmId: String, spec: VMSpec, layout: DomainMemoryLayout, defined: DomainMemoryLayout,
        live: Bool
    ) async throws {
        guard let requested = layout.requestedBytes(forTotal: spec.memoryBytes),
            let virtioMem = layout.virtioMem
        else {
            // No memory device: nothing can move on the live guest, so the new
            // size is written to the definition for the next boot to read. The
            // definition is also what it is compared with: an earlier resize
            // may have left it at a size the running guest does not have.
            guard defined.virtioMem == nil else {
                logger.warning(
                    "The persistent definition has a memory device its running guest lacks; left as it is",
                    metadata: ["strato.vm.id": .string(vmId)])
                return
            }
            try await setDefinedMemory(dom, vmId: vmId, bytes: spec.memoryBytes, layout: defined)
            return
        }

        // Past the ceiling this domain was defined with, `requestedBytes` clamps
        // to the whole region, which makes "at the ceiling" and "beyond it" the
        // same answer — so the shortfall is asked for separately, and it is the
        // one thing here the caller can act on: a power cycle rewrites the
        // region (`redefineVM`, STR-187). The arithmetic is
        // `DomainMemoryLayout`'s so that it can be tested; only the sentence is
        // this driver's.
        //
        // The vCPU half of the resize has already been applied and committed by
        // the time this throws. That is correct level-triggered behaviour — a
        // partial convergence is not one to undo — but it does mean an operator
        // reads "cannot reach N bytes" on a VM whose CPU count did move.
        if let shortfall = layout.shortfall(forTotal: spec.memoryBytes) {
            throw HypervisorServiceError.invalidConfiguration(
                "VM \(vmId) cannot reach \(spec.memoryBytes) bytes: its domain was defined with a ceiling of "
                    + "\(layout.maximumBytes) bytes, \(shortfall) short, and a virtio-mem region is fixed "
                    + "until the definition is rewritten. \(live ? "Stop and start" : "Start") the VM — a "
                    + "boot redefines it with the headroom its current size range asks for.")
        }
        // `layout` describes the running guest when there is one, so the
        // definition's own size is read separately. A definition with no device
        // has nothing to update: the next boot redefines it.
        let persistent = live ? defined.virtioMem?.requestedBytes ?? requested : virtioMem.requestedBytes
        let updates = LibvirtDomain.memoryUpdateFlags(
            target: requested, live: live ? virtioMem.requestedBytes : nil, persistent: persistent)
        // `<currentMemory>` sets the balloon for boot memory only, and libvirt
        // refuses more. It stays at the boot size unless the grant is below
        // it, which no `<requested>` can express: then it is the one record
        // the next boot has of the smaller size. Written before the no-op
        // return below, because that shrink changes no device.
        if let allocation = defined.definedAllocationUpdate(forGrant: spec.memoryBytes) {
            try await setDefinedAllocation(dom, vmId: vmId, bytes: allocation)
        }
        guard !updates.isEmpty else { return }

        func update(requestedBytes: Int64, flags: UInt32) async throws {
            let xml = try DomainDeviceXML.memoryDevice(virtioMem, requestedBytes: requestedBytes)
            try await call("libvirt-resize-memory", vmId: vmId) { client, deadline in
                try await client.domainUpdateDeviceFlags(
                    dom: dom, xml: xml, flags: flags, deadline: deadline)
            }
        }
        for flags in updates {
            do {
                try await update(requestedBytes: requested, flags: flags)
            } catch {
                // Put the definition back. If the caller now gives up on this
                // size, nothing else would notice it before the next boot.
                if flags == LibvirtDomain.affectLive {
                    try? await update(
                        requestedBytes: virtioMem.requestedBytes, flags: LibvirtDomain.affectConfig)
                }
                throw error
            }
        }

        logger.info(
            "Requested virtio-mem resize",
            metadata: [
                "strato.vm.id": .string(vmId), "targetBytes": .stringConvertible(spec.memoryBytes),
                "requestedSize": .stringConvertible(requested),
            ])
    }

    /// Writes the domain's persistent allocation (`<currentMemory>`, libvirt's
    /// `cur_balloon`) without touching its ceiling.
    private func setDefinedAllocation(_ dom: Domain, vmId: String, bytes: Int64) async throws {
        try await call("libvirt-resize-allocation", vmId: vmId) { client, deadline in
            try await client.domainSetMemoryFlags(
                dom: dom, memory: UInt64(clamping: (bytes + 1023) / 1024),
                flags: LibvirtDomain.affectConfig, deadline: deadline)
        }
    }

    /// Writes a new memory size into the domain definition only.
    ///
    /// `layout` is the **persistent** definition's: this writes `CONFIG` alone,
    /// so comparing with the running guest would skip the write that puts a
    /// definition back to the size the guest still has.
    ///
    /// Reached exactly for a VM defined with no hot-plug headroom, where the
    /// ceiling and the allocation are the same number — `bootBytes` derives
    /// from `<memory>` minus the memory devices, and there are none — so both
    /// have to move. The order is the load-bearing part: libvirt validates the
    /// pair on every write and refuses an allocation above the ceiling, so the
    /// ceiling goes up first when growing and comes down last when shrinking.
    /// The other way round fails a request that is perfectly valid as a whole,
    /// with a message about a bound the caller never asked to cross.
    private func setDefinedMemory(
        _ dom: Domain, vmId: String, bytes: Int64, layout: DomainMemoryLayout
    ) async throws {
        guard bytes != layout.maximumBytes else { return }

        func setMaximum() async throws {
            try await call("libvirt-resize-max-memory", vmId: vmId) { client, deadline in
                try await client.domainSetMemoryFlags(
                    dom: dom, memory: UInt64(clamping: (bytes + 1023) / 1024),
                    flags: LibvirtDomain.affectConfig | LibvirtDomain.affectMaximum,
                    deadline: deadline)
            }
        }

        if bytes > layout.maximumBytes {
            try await setMaximum()
            try await setDefinedAllocation(dom, vmId: vmId, bytes: bytes)
        } else {
            try await setDefinedAllocation(dom, vmId: vmId, bytes: bytes)
            try await setMaximum()
        }
        logger.info(
            "Memory resize written to the domain definition; it lands at the next boot",
            metadata: [
                "strato.vm.id": .string(vmId), "fromBytes": .stringConvertible(layout.bootBytes),
                "toBytes": .stringConvertible(bytes),
            ])
    }

    /// Drives the guest's balloon to `spec.balloonTargetBytes`, or back to its
    /// full grant when the spec carries no target (issue #567 phase 2).
    ///
    /// Never fatal to the caller: a
    /// guest that ignores the request is not a convergence failure the agent
    /// can act on, and a VM created before the balloon device existed has
    /// nothing to drive. Live only, and for a VM with no memory device that is
    /// load-bearing: there `<currentMemory>` in the definition *is* the boot
    /// size — `<memory>` minus no devices — so writing a balloon target to it
    /// would quietly change what the VM boots with.
    ///
    /// The size asked for comes from `DomainMemoryLayout.balloonBytes`, because
    /// libvirt's number covers boot memory only and refuses anything above it.
    ///
    /// `layout` is the **live** domain as it was read before the resize, and that
    /// is the correct reading rather than a stale one: `setDefinedMemory` writes
    /// `CONFIG` alone and so cannot have raised the live ceiling. Asking the
    /// balloon for a size the running guest cannot hold would fail every resize
    /// of a no-headroom VM with a warning about a bound the operator did not set.
    private func applyBalloonTarget(
        _ dom: Domain, vmId: String, spec: VMSpec, layout: DomainMemoryLayout
    ) async {
        let target = layout.balloonBytes(
            forTotal: spec.hasBalloonTargetBytes ? spec.balloonTargetBytes : spec.memoryBytes,
            granted: spec.memoryBytes)
        do {
            try await call("libvirt-balloon-target", vmId: vmId) { client, deadline in
                try await client.domainSetMemory(
                    dom: dom, memory: UInt64(clamping: (target + 1023) / 1024), deadline: deadline)
            }
            logger.info(
                "Requested balloon target",
                metadata: ["strato.vm.id": .string(vmId), "targetBytes": .stringConvertible(target)])
        } catch {
            logger.warning(
                "Balloon target could not be applied",
                metadata: [
                    "strato.vm.id": .string(vmId), "targetBytes": .stringConvertible(target),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    // MARK: - Full-VM checkpoints (issue #564)

    /// Captures guest RAM, device state and the disks at one instant as a
    /// libvirt **system checkpoint** — an internal snapshot inside the VM's own
    /// qcow2 files, with the guest left running.
    ///
    /// The block-node selection a QMP-driven capture has to compute has no
    /// counterpart: naming no disks in the document lets libvirt capture every
    /// disk it can, which is the selection those rules arrived at. Two host
    /// preconditions make this work at all, and both are established elsewhere
    /// — a qcow2 NVRAM varstore (`DomainXMLBuilder`) and libvirt ≥ 11.5
    /// (`LibvirtProbe.minimumVersion`, gating). See `DomainSnapshotXML`.
    func checkpointVM(vmId: String, snapshotId: String) async throws -> VMCheckpointReport {
        // A disk that cannot hold an internal snapshot refuses the whole
        // checkpoint, and no retry changes that, so it is reported as a
        // permanent `ConvergenceError` (STR-161).
        let blockers = try await perform("checkpoint", vmId: vmId) { () -> [DomainDisk] in
            let dom = try await domain(vmId)
            let blockers = DomainSnapshotXML.internalSnapshotBlockers(in: try await domainDisks(dom, vmId: vmId))
            // A checkpoint already captured — a create whose reply was lost,
            // then a disk attached — is still the user's checkpoint.
            guard !blockers.isEmpty,
                await !snapshotExists(dom, vmId: vmId, name: VMSnapshotTag.tag(for: snapshotId))
            else { return [] }
            return blockers
        }
        guard blockers.isEmpty else {
            throw ConvergenceError.unsupported(DomainSnapshotXML.refusalReason(vmId: vmId, blockers: blockers))
        }
        return try await perform("checkpoint", vmId: vmId) {
            let dom = try await domain(vmId)
            let name = VMSnapshotTag.tag(for: snapshotId)
            let running = LibvirtDomain.isRunningOrPaused(rawState: try await state(of: dom, vmId: vmId))

            logger.info(
                "Checkpointing libvirt domain",
                metadata: [
                    "strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId), "name": .string(name),
                    "includesMemory": .stringConvertible(running),
                ])

            do {
                // The budget scales with guest RAM, so it uses the checkpoint
                // envelope rather than the control-call one, and
                // `.cancelAndWait`: a save job abandoned mid-write would leave
                // a half-written snapshot a retry could mistake for a
                // checkpoint.
                _ = try await call(
                    "libvirt-snapshot-create", vmId: vmId, seconds: StageBudget.checkpointSeconds
                ) { client, deadline in
                    try await client.domainSnapshotCreateXML(
                        dom: dom,
                        xmlDesc: DomainSnapshotXML.document(name: name, includesMemory: running),
                        flags: 0, deadline: deadline)
                }
            } catch {
                // A create whose reply was lost after the snapshot landed would
                // otherwise fail on every retry, and STR-150 will keep retrying
                // — a capture is read while the artifact is absent from the
                // host. Asking the daemon whether the checkpoint exists turns
                // that into a fact.
                guard await snapshotExists(dom, vmId: vmId, name: name) else { throw error }
                logger.warning(
                    "Checkpoint create failed but the checkpoint is present; treating it as captured",
                    metadata: [
                        "strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId),
                        "error": .string(error.localizedDescription),
                    ])
            }

            let report = await checkpointReport(dom, vmId: vmId, name: name)
            logger.info(
                "libvirt domain checkpoint captured",
                metadata: [
                    "strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId),
                    "vmStateSizeBytes": .string(report.vmStateSizeBytes.map(String.init) ?? "unknown"),
                ])
            return report
        }
    }

    /// Loads one of the VM's checkpoints back into it and leaves it running.
    ///
    /// Simpler than the QEMU path, which has to respawn a process that exited
    /// before it has anywhere to load into: reverting a `SHUTOFF` domain to a
    /// system checkpoint starts it, so "checkpoint → stop → restart the agent →
    /// restore" needs nothing remembered here either.
    func restoreVM(vmId: String, snapshotId: String) async throws {
        try await perform("restore", vmId: vmId) {
            let dom = try await domain(vmId)
            let definition = try await inactiveDomainXML(dom, vmId: vmId)
            let expectedClass = try DomainBurstableTuning.resourceClass(in: definition)
            let overheadBytes = try burstableOverhead(in: definition)
            let burstable = try await persistedBurstableLimits(dom, vmId: vmId)
            if burstable != nil { try beginBurstableTransition(vmId) }
            defer { if burstable != nil { burstableTransitions.remove(vmId) } }
            let name = VMSnapshotTag.tag(for: snapshotId)
            logger.info(
                "Restoring libvirt domain from checkpoint",
                metadata: ["strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId)])

            let snapshot: DomainSnapshot
            do {
                snapshot = try await lookupSnapshot(dom, vmId: vmId, name: name)
            } catch let error where LibvirtFailure.isSnapshotMissing(error) {
                throw HypervisorServiceError.invalidConfiguration(
                    "VM \(vmId) has no checkpoint \(snapshotId); it was deleted, or captured on another host")
            }

            if let burstable {
                let checkpointXML = try await call("libvirt-burstable-checkpoint-xml", vmId: vmId) { client, deadline in
                    try await client.domainSnapshotGetXMLDesc(snap: snapshot, flags: 0, deadline: deadline)
                }
                let recorded = try DomainBurstableTuning.snapshotDomainXML(in: checkpointXML)
                guard try DomainBurstableTuning.resourceClass(in: recorded) == expectedClass,
                    try DomainBurstableTuning.updating(
                        in: recorded, limits: burstable, pageSize: BurstableCgroupEnforcement.hostPageSizeBytes,
                        resourceClass: expectedClass, guestGrantBytes: burstable.memoryMaxBytes - overheadBytes)
                        == nil
                else {
                    throw ConvergenceError.blocked(
                        "Checkpoint does not contain the current admitted burstable controls")
                }
                let recordedLayout = try DomainMemoryInventory.memoryLayout(inDomainXML: recorded)
                let currentLayout = try DomainMemoryInventory.memoryLayout(
                    inDomainXML: try await inactiveDomainXML(dom, vmId: vmId))
                guard
                    recordedLayout.bootBytes + (recordedLayout.virtioMem?.requestedBytes ?? 0)
                        == currentLayout.bootBytes + (currentLayout.virtioMem?.requestedBytes ?? 0)
                else {
                    throw ConvergenceError.blocked("Checkpoint guest grant differs from the current burstable grant")
                }
            }
            try await call("libvirt-snapshot-revert", vmId: vmId, seconds: StageBudget.checkpointSeconds) {
                client, deadline in
                try await client.domainRevertToSnapshot(
                    snap: snapshot,
                    flags: burstable == nil ? LibvirtDomain.snapshotRevertRunning : LibvirtDomain.snapshotRevertPaused,
                    deadline: deadline)
            }
            if let burstable {
                try await verifyBurstableControls(vmId: vmId, limits: burstable)
                try await call("libvirt-burstable-restore-resume", vmId: vmId) { client, deadline in
                    try await client.domainResume(dom: dom, deadline: deadline)
                }
            }
            logger.info(
                "libvirt domain restored from checkpoint",
                metadata: ["strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId)])
        }
    }

    /// Sets a running guest's clock through its QEMU guest agent.
    func setGuestClock(vmId: String) async -> GuestClockSync.Outcome {
        await GuestClockSync.run {
            let dom = try await domain(vmId)
            return try await GuestClockSync.setThroughQEMUAgent {
                try await call(
                    "libvirt-set-guest-time", vmId: vmId, seconds: StageBudget.guestClockSeconds
                ) { client, deadline in
                    let now = Date()
                    let seconds = now.timeIntervalSince1970
                    try await client.domainSetTime(
                        dom: dom, seconds: Int64(seconds),
                        nseconds: UInt32(seconds.truncatingRemainder(dividingBy: 1) * 1e9), flags: 0,
                        deadline: deadline)
                    return now
                }
            } guestTime: {
                let time = try await call(
                    "libvirt-get-guest-time", vmId: vmId, seconds: StageBudget.guestClockSeconds
                ) { client, deadline in
                    try await client.domainGetTime(dom: dom, flags: 0, deadline: deadline)
                }
                return Date(timeIntervalSince1970: TimeInterval(time.seconds) + TimeInterval(time.nseconds) / 1e9)
            } runCommand: { argv in
                try await GuestCommand.runThroughQEMUAgent(
                    argv, timeout: .seconds(StageBudget.guestAgentSeconds)
                ) { command in
                    try await call(
                        "libvirt-guest-agent-command", vmId: vmId, seconds: StageBudget.guestClockSeconds
                    ) { client, deadline in
                        try await client.qemuDomainAgentCommand(
                            dom: dom, cmd: command, timeout: Int32(StageBudget.guestAgentSeconds), flags: 0,
                            deadline: deadline)
                    }
                }
            }
        }
    }

    /// Removes a checkpoint's stored state.
    ///
    /// Idempotent, like the QEMU path: a checkpoint that is already gone is a
    /// success, since the post-condition holds either way. Unlike the QEMU path
    /// this works on a **stopped** VM — libvirt deletes an internal snapshot
    /// through the disks rather than through a live monitor — so a delete no
    /// longer waits for the operator to start the VM again.
    func deleteVMCheckpoint(vmId: String, snapshotId: String) async throws {
        try await perform("delete-checkpoint", vmId: vmId) {
            let name = VMSnapshotTag.tag(for: snapshotId)
            do {
                let dom = try await domain(vmId)
                let snapshot = try await lookupSnapshot(dom, vmId: vmId, name: name)
                try await call(
                    "libvirt-snapshot-delete", vmId: vmId, seconds: StageBudget.checkpointSeconds
                ) { client, deadline in
                    try await client.domainSnapshotDelete(snap: snapshot, flags: 0, deadline: deadline)
                }
            } catch let error where LibvirtFailure.isSnapshotMissing(error) || LibvirtFailure.isDomainMissing(error) {
                // No snapshot, or no domain to hold one: the checkpoint lives
                // inside the VM's own disks, so either way it is gone.
                logger.info(
                    "Checkpoint is already absent; delete is a no-op",
                    metadata: ["strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId)])
                return
            }
            logger.info(
                "libvirt domain checkpoint deleted",
                metadata: ["strato.vm.id": .string(vmId), "snapshotId": .string(snapshotId)])
        }
    }

    // MARK: - Helpers

    /// How long a guest gets to power itself off before the domain is
    /// destroyed.
    private static let gracefulShutdownSeconds = 60

    /// Stands in for a VM id in the log metadata of the two calls that are
    /// about the host rather than one VM.
    private static let hostScope = "(host)"

    /// How stale a cached inventory answer may get before the log stops calling
    /// it a hiccup. Several heartbeat intervals: one failed sweep is noise, but
    /// a host that has not answered in minutes is advertising fiction.
    private static let staleInventoryThreshold: Duration = .seconds(300)

    private var accelerator: DomainAccelerator {
        guard hardwareAccelerationEnabled else { return .tcg }
        #if os(Linux)
        return .kvm
        #else
        return .hvf
        #endif
    }

    /// The domain's current document.
    ///
    /// `flags: 0` asks for the *live* configuration of a running domain and the
    /// persistent one of an inactive domain — in both cases the description the
    /// next command will act against. Network detach deliberately reads this
    /// separately from `inactiveDomainXML` because those views may be split.
    private func domainXML(_ dom: Domain, vmId: String) async throws -> String {
        try await call("libvirt-dumpxml", vmId: vmId, seconds: StageBudget.statusQuerySeconds) {
            client, deadline in
            try await client.domainGetXMLDesc(dom: dom, flags: 0, deadline: deadline)
        }
    }

    /// The domain's **persistent** definition, whatever state it is in.
    ///
    /// `flags: 0` above answers with the live configuration of a running domain,
    /// which is the right description for a command about to act on that guest.
    /// A redefine is the opposite question — what the *next boot* will read — and
    /// asking for it explicitly is what keeps the answer from depending on a
    /// domain state that could change between the read and the define.
    private func inactiveDomainXML(_ dom: Domain, vmId: String) async throws -> String {
        try await call("libvirt-dumpxml-inactive", vmId: vmId, seconds: StageBudget.statusQuerySeconds) {
            client, deadline in
            try await client.domainGetXMLDesc(
                dom: dom, flags: LibvirtDomain.xmlInactive, deadline: deadline)
        }
    }

    /// A detach RPC is acceptance, not convergence. In particular, QEMU can
    /// still hold the TAP after libvirt has changed the persistent definition.
    /// Do not let the reconciler tear host networking down until readback says
    /// the addressed definition no longer contains the NIC.
    private func waitForNetworkInterfaceAbsent(
        macAddress: String,
        scope: DomainNetworkDetachScope,
        dom: Domain,
        vmId: String
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(StageBudget.hypervisorControlSeconds)
        while ContinuousClock.now < deadline {
            if scope == .live {
                let isLive = LibvirtDomain.holdsResources(
                    rawState: try await state(of: dom, vmId: vmId))
                if !isLive { return }
            }
            let xml: String
            switch scope {
            case .live:
                xml = try await domainXML(dom, vmId: vmId)
            case .config:
                xml = try await inactiveDomainXML(dom, vmId: vmId)
            }
            if try !DomainNetworkInventory.macAddresses(inDomainXML: xml)
                .contains(macAddress)
            {
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let definition = scope == .live ? "live" : "persistent"
        throw HypervisorServiceError.timeout(
            "network interface \(macAddress) remained in VM \(vmId)'s \(definition) domain XML after detach")
    }

    /// A seed that is blocked stays blocked until an operator acts, so the
    /// error has to say where.
    private static func seedError(_ message: String, cause: any Error) -> HypervisorServiceError {
        guard let blocked = cause as? SubprocessStagingBlockedError else { return .diskError(message) }
        return .diskError("\(message): \(blocked.localizedDescription)")
    }

    /// An unplug acknowledgement is not proof of removal. Keep observing until
    /// the guest releases the disk; errors and cancellation never imply absence.
    static func waitForDiskRemoval(
        volumeId: String, vmId: String,
        timeout: Duration = .seconds(StageBudget.hypervisorControlSeconds),
        pollInterval: Duration = .milliseconds(200),
        isPresent: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if try await !isPresent() { return }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining > .zero {
                try await Task.sleep(for: min(pollInterval, remaining))
            }
        }
        throw HypervisorServiceError.timeout(
            "waiting for volume \(volumeId) to disappear from VM \(vmId)'s domain definition")
    }

    /// What the running guest has, nil when there is none, and what its next
    /// boot will have. The two are separate documents and can disagree.
    private func definitions(
        _ dom: Domain, vmId: String
    ) async throws -> (live: String?, persistent: String) {
        let isLive = LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId))
        return (
            live: isLive ? try await domainXML(dom, vmId: vmId) : nil,
            persistent: try await inactiveDomainXML(dom, vmId: vmId)
        )
    }

    private func domainDisks(_ dom: Domain, vmId: String) async throws -> [DomainDisk] {
        try DomainDiskInventory.disks(inDomainXML: try await domainXML(dom, vmId: vmId))
    }

    /// The flags a combined device change should carry for this domain.
    ///
    /// `LIVE|CONFIG` for a domain that is up, `CONFIG` alone for one that is
    /// not: libvirt answers `VIR_ERR_OPERATION_INVALID` to a request that says
    /// it affects the live guest of an inactive domain. Both branches write the
    /// definition, which is the half that survives a power cycle. Network
    /// detach does not use this helper: it converges each flag independently so
    /// a half-applied operation is replayable.
    private func deviceFlags(_ dom: Domain, vmId: String) async throws -> UInt32 {
        LibvirtDomain.holdsResources(rawState: try await state(of: dom, vmId: vmId))
            ? LibvirtDomain.affectLiveAndConfig : LibvirtDomain.affectConfig
    }

    private func lookupSnapshot(_ dom: Domain, vmId: String, name: String) async throws -> DomainSnapshot {
        try await call("libvirt-snapshot-lookup", vmId: vmId, seconds: StageBudget.statusQuerySeconds) {
            client, deadline in
            try await client.domainSnapshotLookupByName(
                dom: dom, name: name, flags: 0, deadline: deadline)
        }
    }

    /// Whether the domain has a snapshot by that name, used to tell a create
    /// that really failed from one whose reply was lost. A lookup that fails
    /// for any *other* reason answers false, so the original error is the one
    /// reported.
    private func snapshotExists(_ dom: Domain, vmId: String, name: String) async -> Bool {
        do {
            _ = try await lookupSnapshot(dom, vmId: vmId, name: name)
            return true
        } catch {
            return false
        }
    }

    /// What a captured checkpoint recorded, for the control plane's snapshot
    /// row.
    ///
    /// Every field is best-effort and the whole thing is non-throwing on
    /// purpose: the checkpoint already exists at this point, and reporting it
    /// as failed because a follow-up query did not answer would leave an
    /// artifact on the host that no row describes.
    private func checkpointReport(_ dom: Domain, vmId: String, name: String) async -> VMCheckpointReport {
        let stats = try? await call(
            "libvirt-job-stats", vmId: vmId, seconds: StageBudget.statusQuerySeconds,
            { client, deadline in
                try await client.domainGetJobStats(
                    dom: dom, flags: LibvirtDomain.jobStatsCompleted, deadline: deadline)
            })

        let snapshotXML: String?
        if let snapshot = try? await lookupSnapshot(dom, vmId: vmId, name: name) {
            snapshotXML = try? await call(
                "libvirt-snapshot-dumpxml", vmId: vmId, seconds: StageBudget.statusQuerySeconds,
                { client, deadline in
                    try await client.domainSnapshotGetXMLDesc(
                        snap: snapshot, flags: 0, deadline: deadline)
                })
        } else {
            snapshotXML = nil
        }

        let packedVersion = try? await call(
            "libvirt-hypervisor-version", vmId: vmId, seconds: StageBudget.statusQuerySeconds,
            { client, deadline in
                try await client.connectGetVersion(deadline: deadline)
            })

        return VMCheckpointReport(
            vmStateSizeBytes: stats.flatMap { DomainSnapshotXML.vmStateSizeBytes(fromJobStats: $0.params) },
            deviceNodes: snapshotXML.map(DomainSnapshotXML.deviceNodes(inSnapshotXML:)) ?? [],
            hypervisorVersion: packedVersion.flatMap(DomainSnapshotXML.hypervisorVersion(packed:)))
    }

    /// Destroys the domain, treating an already-inactive one as success.
    ///
    /// Both callers reach here as an *escalation* — a guest that ignored its
    /// whole shutdown budget, or a delete tearing the VM down for good — so the
    /// flags must be the ones that can force. See `LibvirtDomain.destroyFlags`
    /// for why that is `DEFAULT` and emphatically not `GRACEFUL`.
    private func destroy(_ dom: Domain, vmId: String) async throws {
        do {
            try await call("libvirt-destroy", vmId: vmId) { client, deadline in
                try await client.domainDestroyFlags(
                    dom: dom, flags: LibvirtDomain.destroyFlags, deadline: deadline)
            }
        } catch let error where LibvirtFailure.isOperationInvalid(error) {
            guard try await satisfied(dom, vmId: vmId, by: { !LibvirtDomain.holdsResources(rawState: $0) })
            else { throw error }
        }
    }

    private func existingPath(_ path: String) -> String? {
        FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Removes socket files a previous, unclean QEMU left behind. QEMU cannot
    /// bind over one, and the paths are ours (the document names them), so
    /// nothing else unlinks them.
    private func clearStaleSockets(vmId: String) {
        let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: vmStoragePath, vmId: vmId)
        for path in [
            VMDirectoryLayout.serialSocket(vmDirectory: vmDirectory),
            VMDirectoryLayout.consoleSocket(vmDirectory: vmDirectory),
            VMDirectoryLayout.guestAgentSocket(vmDirectory: vmDirectory),
            QEMUGraphicsDevice.socketPath(vmDirectory: vmDirectory),
        ] {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func makeVMDirectory(_ path: String, vmId: String) throws {
        do {
            try ManagedStatePermissions.prepareVMDirectory(at: path)
        } catch {
            throw HypervisorServiceError.diskError(
                "failed to create VM directory \(path) for VM \(vmId): \(error.localizedDescription)")
        }
    }

    /// The firmware set to name explicitly, or nil to let libvirt autoselect.
    ///
    /// Naming it is the normal case (STR-188): autoselection cannot produce the
    /// qcow2 varstore VM checkpoints need on any host whose EDK2 descriptors
    /// declare a raw nvram template, which is every host Debian and Ubuntu
    /// ship. `FirmwareResolver.domainFirmware` carries the reasoning; this is
    /// only where its verdict is logged, because an autoselect fallback is the
    /// one outcome whose consequences land later, on a define this method
    /// cannot see.
    private func resolveFirmware(spec: VMSpec, machine: MachineProfile) -> FirmwareSet? {
        guard case .disk(let disk) = spec.boot.value else { return nil }
        let perVMPath = disk.optionalFirmware
        switch FirmwareResolver.domainFirmware(
            secureBoot: machine.secureBoot, perVMPath: perVMPath, overrides: firmware)
        {
        case .explicit(let set):
            return set
        case .autoselect(let unresolved):
            logger.warning(
                "No UEFI firmware resolved on this host; falling back to libvirt's own autoselection",
                metadata: [
                    "reason": .string(unresolved.description),
                    "detail": .string(
                        "the domain will ask for a qcow2 variable store, which libvirt can only satisfy from a "
                            + "descriptor that declares one — the define fails with \"Unable to find 'efi' "
                            + "firmware that is compatible with the current configuration\" where none does. "
                            + "Set firmware_code_path and firmware_vars_template in the agent configuration to "
                            + "name this host's EDK2 build."),
                ])
            return nil
        }
    }

    /// Seeds the VM's UEFI variable store, for the firmware sets whose document
    /// names one.
    ///
    /// Sequenced before the define rather than left to libvirt because libvirt
    /// will not convert a raw VARS template into the qcow2 varstore checkpoints
    /// require; `UEFIVarstore` explains the bind in full. Failing the create is
    /// deliberate — without the file the define still succeeds and only the
    /// *boot* fails, with an error naming a format rather than the VM.
    private func materializeVarstore(
        _ firmwareSet: FirmwareSet?, vmId: String, vmDirectory: String
    ) async throws {
        guard case .pflash(_, let varsTemplate) = firmwareSet else { return }
        let path = VMDirectoryLayout.nvram(vmDirectory: vmDirectory)
        let varstore = self.varstore
        do {
            _ = try await StageBudget.run(
                seconds: StageBudget.varstoreMaterializationSeconds, stage: "UEFI varstore materialization"
            ) {
                try await varstore.materialize(at: path, from: varsTemplate)
            }
        } catch let error as UEFIVarstoreError {
            // Rethrown as itself, not wrapped: it is a `ClassifiableError` and
            // preserves the distinction between a stable varstore failure and
            // blocked destination ENOSPC. Its message already names the
            // varstore path, which carries the VM id, and `perform` logs the id.
            throw error
        } catch {
            throw HypervisorServiceError.diskError(
                "could not create the UEFI variable store for VM \(vmId) at \(path): \(error)")
        }
    }

    /// The VM's disks, in the order the domain document will present them.
    ///
    /// Every disk comes from a managed volume reference. Image bytes are
    /// materialized by the volume reconciler before VM creation; the
    /// hypervisor never invents a second, path-only boot disk.
    private func resolveDisks(vmId: String, spec: VMSpec, imageInfo _: ImageInfo?) async throws -> [ResolvedDisk] {
        var disks: [ResolvedDisk] = []
        var seen: [DiskAttachment] = []
        for volume in spec.volumes.values {
            guard volume.hasAttachment else {
                throw HypervisorServiceError.diskError(
                    "managed volume \(volume.volumeID) for VM \(vmId) has no realized disk attachment")
            }
            let attachment = volume.attachment
            guard !seen.contains(attachment) else {
                throw HypervisorServiceError.diskError(
                    "managed volumes for VM \(vmId) resolve to the same disk attachment \(attachment)")
            }
            seen.append(attachment)
            // Checked here rather than left to libvirt: a define accepts a
            // missing local source and only the *start* fails. Native RBD has
            // no local path to probe and is deliberately left to libvirt.
            switch attachment.value {
            case .file(let file):
                guard FileManager.default.fileExists(atPath: file.path) else {
                    throw HypervisorServiceError.diskError("Managed volume file is missing")
                }
            case .blockDevice(let device):
                let path = device.path
                guard FileManager.default.fileExists(atPath: path) else {
                    throw HypervisorServiceError.diskError(
                        "volume \(volume.volumeID) for VM \(vmId) has no source at \(path) on this host")
                }
            case .rbd:
                break
            case .none: throw HypervisorServiceError.diskError("Missing disk attachment kind")
            }
            disks.append(
                ResolvedDisk(
                    attachment: attachment, readonly: volume.readonly,
                    bootOrder: volume.optionalBootOrder.map(Int.init),
                    // Written into the document as `<serial>`, so a detach can
                    // resolve this disk by managed identity after a restart.
                    volumeId: volume.volumeID,
                    blockPolicy: volume.optionalAppliedBlockPolicy,
                    ioLimits: volume.optionalIoLimits))
        }

        if disks.isEmpty {
            throw HypervisorServiceError.diskError(
                "no managed volumes resolved for VM \(vmId)")
        }
        return disks
    }
}

extension LibvirtService {
    func backupDomainID(vm: UUID) async throws -> Int32 {
        let id = vm.uuidString
        let dom = try await domain(id)
        guard dom.id > 0, try await state(of: dom, vmId: id) == LibvirtDomain.State.running.rawValue else {
            throw ConvergenceError.blocked("a live backup requires a running domain")
        }
        return dom.id
    }

    func planBackup(_ job: VolumeBackup, source: String, format: String, destination: String) async throws
        -> DomainVolumeBackup
    {
        let id = job.vm.uuidString
        let dom = try await domain(id)
        guard dom.id == job.domainID else { throw ConvergenceError.blocked("backup domain changed") }
        return try DomainVolumeBackup(
            domainXML: try await domainXML(dom, vmId: id), vm: job.vm, volumeID: job.volume.uuidString,
            path: source, format: format, destination: destination)
    }

    /// A stopped persistent domain has lost its numeric ID and cannot have
    /// a live QEMU writer. Never infer shutdown from a failed lookup.
    func backupWriterStopped(_ job: VolumeBackup) async throws -> Bool {
        let id = job.vm.uuidString
        let dom = try await domain(id)
        guard dom.id == -1 else { return false }
        let xml = try await domainXML(dom, vmId: id)
        let state = try await state(of: dom, vmId: id)
        return try DomainVolumeBackup.confirmsStoppedWriter(
            vm: job.vm, domainID: dom.id, shutoff: state == LibvirtDomain.State.shutoff.rawValue, domainXML: xml)
    }

    func requireBackupIdle(_ job: VolumeBackup, plan: DomainVolumeBackup) async throws {
        let id = job.vm.uuidString
        let dom = try await domain(id)
        guard dom.id == job.domainID, try await state(of: dom, vmId: id) == LibvirtDomain.State.running.rawValue else {
            throw ConvergenceError.blocked("backup domain is no longer running")
        }
        try await call("libvirt-job", vmId: id) { client, deadline in
            guard try await client.domainGetJobStats(dom: dom, flags: 0, deadline: deadline).type == 0 else {
                throw ConvergenceError.blocked("a domain job prevents backup")
            }
            for target in plan.targets {
                let block = try await client.domainGetBlockJobInfo(dom: dom, path: target, flags: 0, deadline: deadline)
                guard block.found == 0 else { throw ConvergenceError.blocked("a disk job prevents backup") }
            }
        }
    }

    func beginBackup(_ job: VolumeBackup, plan: DomainVolumeBackup) async throws {
        let id = job.vm.uuidString
        let dom = try await domain(id)
        guard dom.id == job.domainID else { throw ConvergenceError.blocked("backup domain changed") }
        try await call("libvirt-backup-begin", vmId: id) { client, deadline in
            // Clear any previous terminal receipt before submitting. Strato
            // must be the sole job manager on a lab domain.
            _ = try await client.domainGetJobStats(
                dom: dom, flags: LibvirtDomain.jobStatsCompleted, deadline: deadline)
            try await client.domainBackupBegin(
                dom: dom, backupXML: plan.xml, checkpointXML: nil, flags: 0, deadline: deadline)
        }
    }

    /// Reconnect only to an active push naming this attempt's unique destination.
    /// Completed stats identify the operation but not the target file, so an
    /// idle domain on first observation after a crash cannot prove success.
    func backupProgress(_ job: VolumeBackup, plan: DomainVolumeBackup, witnessed: Bool) async throws
        -> DomainVolumeBackup.Progress
    {
        let id = job.vm.uuidString
        let dom = try await domain(id)
        guard dom.id == job.domainID else { throw ConvergenceError.blocked("backup domain changed") }
        return try await call("libvirt-job", vmId: id) { client, deadline in
            let current = try await client.domainGetJobStats(dom: dom, flags: 0, deadline: deadline)
            if current.type != 0 {
                guard (current.type == 1 || current.type == 2), DomainVolumeBackup.isBackup(current.params),
                    try plan.owns(await client.domainBackupGetXMLDesc(dom: dom, flags: 0, deadline: deadline))
                else { throw ConvergenceError.blocked("another or unrecognized job owns the domain") }
                return .running
            }
            guard witnessed else { return .unknown }
            // KEEP_COMPLETED leaves the receipt available for diagnosis.
            let done = try await client.domainGetJobStats(
                dom: dom, flags: LibvirtDomain.jobStatsCompleted | 2, deadline: deadline)
            return DomainVolumeBackup.terminal(type: done.type, params: done.params, witnessed: witnessed)
        }
    }
}
