import Fluent
import SQLKit
import Vapor
import StratoShared

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class Agent: Model, Content, @unchecked Sendable {
    static let schema = "agents"

    /// String placement keys have no foreign key. Take the equivalent lock
    /// until the placement transaction commits, paired with deregistration.
    static func requirePlacementTarget(_ key: String, on db: any Database) async throws {
        let sql = try db.requireSQL()
        guard let id = UUID(uuidString: key) else { throw Abort(.conflict, reason: "Invalid placement target") }
        // Do not wait for an external SPIRE call. Ordinary row writers, such
        // as health reports, must still be allowed to finish without a refusal.
        guard try await AdvisoryLock.tryAcquireSharedTransactionLock(.object(.agentPlacement, id: id), on: db)
        else { throw Abort(.conflict, reason: "The selected agent is being deregistered") }
        guard try await sql.raw("SELECT id FROM agents WHERE id = \(bind: id) FOR KEY SHARE").first() != nil
        else { throw Abort(.conflict, reason: "The selected agent no longer exists") }
    }

    /// `requirePlacementTarget` for work that could also go elsewhere. False when
    /// the host has stopped taking new work, or is about to, since it was chosen.
    static func acceptsNewWork(_ key: String, on db: any Database) async throws -> Bool {
        let sql = try db.requireSQL()
        guard let id = UUID(uuidString: key) else { return false }
        guard try await AdvisoryLock.tryAcquireSharedTransactionLock(.object(.agentPlacement, id: id), on: db)
        else { return false }
        return try await sql.raw("SELECT id FROM agents WHERE id = \(bind: id) AND NOT cordoned FOR KEY SHARE").first()
            != nil
    }

    static let stoppedTakingNewWork = Abort(
        .conflict, reason: "The selected host has just stopped taking new work. Try again.")

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    /// SPIFFE trust domain the agent's SVID is issued in. `(trust_domain,
    /// name)` is the agent's unique identity (issue #613).
    @Field(key: "trust_domain")
    var trustDomain: String

    @Field(key: "hostname")
    var hostname: String

    @Field(key: "version")
    var version: String

    @Enum(key: "status")
    var status: AgentStatus

    /// Operator intent; only the explicit resume action clears it.
    @Field(key: "administratively_offline")
    var administrativelyOffline: Bool

    /// Operator intent: nothing new is placed here. What is here already goes on.
    @Field(key: "cordoned")
    var cordoned: Bool

    /// See `AgentDrainService`.
    @OptionalEnum(key: "drain_status")
    var drainStatus: AgentDrainStatus?

    /// In whose name the VMs are moved. Nil for a machine.
    @OptionalField(key: "drain_requested_by_id")
    var drainRequestedByID: UUID?

    @OptionalField(key: "drain_started_at")
    var drainStartedAt: Date?

    @OptionalField(key: "drain_ended_at")
    var drainEndedAt: Date?

    @Field(key: "total_cpu")
    var totalCPU: Int

    @Field(key: "total_memory")
    var totalMemory: Int64

    @Field(key: "total_disk")
    var totalDisk: Int64

    @Field(key: "available_cpu")
    var availableCPU: Int

    @Field(key: "available_memory")
    var availableMemory: Int64

    @Field(key: "available_disk")
    var availableDisk: Int64

    /// Physical filesystem headroom, distinct from provisioned capacity.
    @Field(key: "physical_free_disk")
    var physicalFreeDisk: Int64

    @Timestamp(key: "last_heartbeat", on: .none)
    var lastHeartbeat: Date?

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    /// Host CPU architecture, nil for agents that registered before it was reported
    @OptionalField(key: "architecture")
    var architecture: String?

    /// Host operating system ("linux"/"macos"), nil for agents that registered
    /// before it was reported. The update endpoint needs it to resolve the
    /// per-OS/arch release artifact and refuses to guess when absent.
    @OptionalField(key: "operating_system")
    var operatingSystem: String?

    /// Every hypervisor on the host with probed availability and capabilities
    @Field(key: "hypervisors")
    var hypervisors: [HypervisorSupport]

    /// Host networking capability, nil for agents that registered before it was reported
    @OptionalField(key: "network_capability")
    var networkCapability: String?

    /// Descriptive hardware/platform/OS details (CPU model, kernel version,
    /// distribution, physical core count, boot time, ...) the agent reports at
    /// registration, for operator display. Purely informational — nothing in
    /// scheduling or reconciliation reads it. Nil for agents that registered
    /// before host-info reporting.
    @OptionalField(key: "host_info")
    var hostInfo: HostInfo?

    /// The site (availability zone) this agent belongs to. Enrollment assigns
    /// this immutable placement before the row is first persisted.
    @Parent(key: "site_id")
    var site: Site

    /// Whether the agent advertised the sandbox runtime at its last
    /// registration (issue #415): Firecracker + KVM usable and the sandbox
    /// guest base image present on its disk. The scheduler gates sandbox
    /// placement on this explicit signal.
    @Field(key: "sandbox_capable")
    var sandboxCapable: Bool

    /// Whether the agent advertised that it can realize a **sandbox NIC** at
    /// its last registration (STR-103): OVN networking, the jailer barrier, and
    /// an installed guest image that brings the interface up from the config
    /// drive. Strictly stronger than `sandboxCapable`, and separately reported
    /// because the guest image is distributed separately. The scheduler refuses
    /// new networked sandboxes on a host without it, and desired-state assembly
    /// withholds `SandboxSpec.network` from existing workloads there.
    @Field(key: "sandbox_networking_capable")
    var sandboxNetworkingCapable: Bool

    /// Whether the agent advertised a usable `swtpm` at its last registration
    /// (issue #565), which is what lets it give a guest a TPM 2.0. The scheduler
    /// gates vTPM placement on this signal.
    @Field(key: "tpm_capable")
    var tpmCapable: Bool

    /// Whether the agent advertised a usable CoreDNS at its last registration
    /// (STR-40), which is what lets it answer on a network's resolver address.
    ///
    /// Unlike `sandboxCapable` and `tpmCapable` this does not gate *placement*
    /// — a host without CoreDNS still runs VMs perfectly well. It gates whether
    /// a network's resolver may be enabled at all, and it does so **site-wide**:
    /// the DHCP option that points guests at the resolver is authored once per
    /// network by the topology authority, while the listener is per chassis, so
    /// one incapable host in a site would give that network DNS that works
    /// until a VM lands somewhere else. Defaults false so an unreported
    /// capability never enables DNS.
    @Field(key: "resolver_capable")
    var resolverCapable: Bool

    /// Whether the agent initialized its guest-facing instance metadata
    /// service at its last registration. Independent of overlay networking:
    /// an OVN host may have the service disabled or lack a required host tool.
    /// Defaults false so agents that have not advertised the capability cannot
    /// receive an IMDS-backed VM.
    @Field(key: "metadata_service_capable")
    var metadataServiceCapable: Bool

    /// Latest dependency-health snapshot from registration or heartbeat.
    @Field(key: "dependency_observations")
    var dependencyObservations: [NodeDependencyObservation]

    /// Control-plane time at which the latest dependency snapshot arrived.
    /// Agent clocks are not authoritative for placement freshness.
    @OptionalField(key: "dependency_observations_received_at")
    var dependencyObservationsReceivedAt: Date?

    /// What OVN calls the host (its `system-id`). Nil until the agent has
    /// reported it.
    @OptionalField(key: "ovn_chassis_name")
    var ovnChassisName: String?

    /// Whether the host's connection to the site's outside network worked when
    /// the agent last checked. A host is a gateway only if it did (STR-438).
    @OptionalField(key: "uplink_ready")
    var uplinkReady: Bool?

    @OptionalField(key: "nat64_ready")
    var nat64Ready: Bool?

    /// The addresses of the host's network devices with their prefixes. Nil until
    /// the agent has reported them.
    @OptionalField(key: "host_addresses")
    var hostAddresses: [String]?

    /// The site that the OVN northbound database the host is configured with
    /// belongs to, as recorded there. Nil until the agent has reported one. It
    /// isn't the host's own site while a host that was moved between sites still
    /// uses the database of the old one.
    @OptionalField(key: "network_database_site_id")
    var networkDatabaseSiteID: UUID?

    /// The network ports of the host's cards, for operators to look at. Nil until
    /// the agent has reported them.
    @OptionalField(key: "network_ports")
    var networkPorts: [HostNetworkPort]?

    /// How the host's setup compares with what the agent's release would set up.
    /// Nil until this version of the agent has looked, and on hosts that Strato's
    /// installer didn't set up.
    @OptionalField(key: "host_setup")
    var hostSetup: HostSetupReport?

    /// What an update would do to the host, if somebody asked. Written only by
    /// `HostUpdatePreview`.
    @OptionalField(key: "update_preview")
    var updatePreview: HostUpdatePreview?

    /// How the certificates of the host's guests are doing. Nil while the agent
    /// has nothing to say about them.
    @OptionalField(key: "guest_certificate_health")
    var guestCertificateHealth: GuestCertificateHealth?

    /// Latest pressure/reclaim/swap snapshot reported by the agent. Every
    /// signal embeds availability, so nil is reserved for "no v59 sample has
    /// arrived yet" rather than overloading zero.
    @OptionalField(key: "resource_telemetry")
    var resourceTelemetry: HostResourceTelemetry?

    @OptionalField(key: "memory_accounting")
    var memoryAccounting: HostMemoryAccounting?

    @OptionalField(key: "available_cpu_micro_units")
    var availableCPUMicroUnits: Int64?

    @OptionalField(key: "resource_class_enforcement")
    var resourceClassEnforcement: [WorkloadResourceClassEnforcement]?

    /// Control-plane receipt time for `resourceTelemetry`; placement must not
    /// trust the agent's wall clock when evaluating freshness.
    @OptionalField(key: "resource_telemetry_received_at")
    var resourceTelemetryReceivedAt: Date?

    /// Owning organization (exactly one of organization / organizational unit;
    /// see `organizationScope`). Agents are dedicated capacity: placement only
    /// considers those that serve the workload's project (`serving(projectID:on:)`).
    /// Assigned via the registration token, durable on the row afterwards.
    @OptionalParent(key: "organization_id")
    var organization: Organization?

    @OptionalParent(key: "organizational_unit_id")
    var organizationalUnit: OrganizationalUnit?

    /// Whether this agent is enrolled in declarative auto-update (issue
    /// #434): the fleet rollout may assign it the deployment's target version
    /// and the agent converges on its own. Default off — an update restarts
    /// the agent, so enrollment is an explicit operator decision.
    @Field(key: "auto_update")
    var autoUpdate: Bool

    /// The version this agent has been assigned, carried on its desired-state
    /// syncs as `desiredAgentUpdate` until the agent re-registers at it. Nil
    /// when nobody has an opinion (not enrolled, not reached, or already
    /// converged). Assigned either by the fleet rollout sweep or by an
    /// operator's "update now" — `updateAssignmentSource` says which.
    @OptionalField(key: "update_desired_version")
    var updateDesiredVersion: String?

    /// Who assigned `updateDesiredVersion` (STR-145). Nil exactly when there is
    /// no assignment; a row written before this column existed reads as
    /// `.rollout`, which is what it was. The distinction is load-bearing in one
    /// place: the sweep resets a *rollout* assignment the deployment target has
    /// moved past, and must not do that to an operator's explicitly chosen
    /// version.
    @OptionalField(key: "update_assignment_source")
    var updateAssignmentSourceRaw: String?

    var updateAssignmentSource: AgentUpdateAssignmentSource? {
        get {
            guard updateDesiredVersion != nil else { return nil }
            return updateAssignmentSourceRaw.flatMap(AgentUpdateAssignmentSource.init(rawValue:)) ?? .rollout
        }
        set { updateAssignmentSourceRaw = newValue?.rawValue }
    }

    /// The artifact an operator pinned to a manual assignment (`artifactUrl` +
    /// `sha256`, system-admin only). Nil for the release path, which is
    /// re-resolved at every sync assembly instead of stored — an override has no
    /// release to re-resolve from, so it rides the row.
    ///
    /// **The URL may be a credential.** Everything else that touches an artifact
    /// URL redacts it (`DesiredAgentUpdate.redactURL`) precisely because a
    /// presigned query token or userinfo is often the only way to authenticate a
    /// private mirror — and none of that redaction reaches a database column, a
    /// backup, or a read replica. So the assignment is the credential's lifetime:
    /// `clearUpdateAssignment()` drops it on convergence and withdrawal, and a
    /// terminal failure drops it too, rather than leaving a live token on a row
    /// whose update is never going to finish.
    @OptionalField(key: "update_artifact_override")
    var updateArtifactOverride: ResolvedAgentArtifact?

    /// When `updateDesiredVersion` was assigned — the health-budget clock: an
    /// assigned agent that neither converges nor reports a blocker within the
    /// budget halts the rollout.
    @Timestamp(key: "update_attempted_at", on: .none)
    var updateAttemptedAt: Date?

    /// The agent's most recent self-reported reason for not converging on
    /// its assigned update (running Firecracker VMs, containerized install,
    /// reconcile work in flight). Cleared when the agent reports clean.
    @OptionalField(key: "update_blocked_reason")
    var updateBlockedReason: String?

    /// The version at which the agent last passed the check after an update. The
    /// first agent of a release proves it for the others (`AgentUpdateWindow`).
    @OptionalField(key: "update_verified_version")
    var updateVerifiedVersion: String?

    /// A terminal update failure for the assigned version — either reported
    /// by the agent (download/checksum/swap failure) or recorded by the sweep
    /// when the agent went silent past its health budget. Any non-nil value
    /// for the current target halts the fleet rollout until an operator
    /// intervenes (or the target moves on).
    @OptionalField(key: "update_failure_reason")
    var updateFailureReason: String?

    /// Assignment-time working capabilities and inventory state (STR-333).
    @OptionalField(key: "update_health_baseline")
    var updateHealthBaseline: AgentUpdateHealthBaseline?

    @OptionalField(key: "update_target_registered_at")
    var updateTargetRegisteredAt: Date?

    @OptionalField(key: "update_verification_started_at")
    var updateVerificationStartedAt: Date?

    /// Receipt of an observed inventory report, distinct from registration/heartbeat.
    @OptionalField(key: "update_inventory_received_at")
    var updateInventoryReceivedAt: Date?

    /// Why this agent last refused to converge a sync's workload teardowns
    /// (STR-98 phase 2), as reported. Non-nil means the host is holding
    /// workloads the control plane authorized it to remove, because removing
    /// them all at once looked more like a control-plane failure than an
    /// intention. Cleared by the first report that carries no refusal.
    @OptionalField(key: "teardown_refusal_reason")
    var teardownRefusalReason: String?

    /// When that refusal was last reported.
    @Timestamp(key: "teardown_refused_at", on: .none)
    var teardownRefusedAt: Date?

    /// What the agent last said about its durable workload manifest — its only
    /// memory of what it is running (STR-138). Non-nil means either that the
    /// manifest is unreadable (see `manifestInventoryComplete`) or that some
    /// entries in it are unroutable by the running build. Cleared by the first
    /// report that carries no manifest status.
    @OptionalField(key: "manifest_status_reason")
    var manifestStatusReason: String?

    /// When that status was last reported.
    @Timestamp(key: "manifest_status_at", on: .none)
    var manifestStatusAt: Date?

    /// False while the agent cannot enumerate its own workloads, which makes
    /// its observed-state reports carry no inventory at all: nothing may be
    /// concluded from a workload's absence from them. Nil is the steady state
    /// (and every pre-STR-138 agent), meaning reports are complete as they
    /// always were.
    @OptionalField(key: "manifest_inventory_complete")
    var manifestInventoryComplete: Bool?

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        trustDomain: String = PlatformTrustDomain.current,
        hostname: String,
        version: String,
        siteID: UUID,
        status: AgentStatus = .offline,
        resources: AgentResources,
        architecture: CPUArchitecture? = nil,
        hypervisors: [HypervisorSupport] = [],
        networkCapability: NetworkCapability? = nil,
        sandboxCapable: Bool = false,
        sandboxNetworkingCapable: Bool = false,
        tpmCapable: Bool = false,
        resolverCapable: Bool = false,
        metadataServiceCapable: Bool = false,
        dependencyObservations: [NodeDependencyObservation] = [],
        dependencyObservationsReceivedAt: Date? = nil,
        resourceTelemetry: HostResourceTelemetry? = nil,
        resourceTelemetryReceivedAt: Date? = nil,
        lastHeartbeat: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.trustDomain = trustDomain
        self.hostname = hostname
        self.version = version
        self.$site.id = siteID
        self.status = status
        self.administrativelyOffline = false
        self.cordoned = false
        self.totalCPU = Int(resources.totalCpu)
        self.totalMemory = resources.totalMemory
        self.memoryAccounting = resources.optionalMemoryAccounting
        self.availableCPUMicroUnits = resources.optionalAvailableCpuMicroUnits
        self.totalDisk = resources.totalDisk
        self.availableCPU = Int(resources.availableCpu)
        self.availableMemory = resources.availableMemory
        self.availableDisk = resources.availableDisk
        self.physicalFreeDisk = resources.physicalFreeDisk
        self.architecture = architecture?.protocolValue
        self.hypervisors = hypervisors
        self.networkCapability = networkCapability?.protocolValue
        self.sandboxCapable = sandboxCapable
        self.sandboxNetworkingCapable = sandboxNetworkingCapable
        self.tpmCapable = tpmCapable
        self.resolverCapable = resolverCapable
        self.metadataServiceCapable = metadataServiceCapable
        self.dependencyObservations = dependencyObservations
        self.dependencyObservationsReceivedAt = dependencyObservationsReceivedAt
        self.resourceTelemetry = resourceTelemetry
        self.resourceTelemetryReceivedAt = resourceTelemetryReceivedAt
        self.autoUpdate = false
        self.lastHeartbeat = lastHeartbeat
        self.labels = [:]
        self.annotations = [:]
    }

    /// Applies the mutable capacity fields from a periodic report and returns
    /// whether the row actually changed. Liveness timestamp policy belongs to
    /// `AgentService`, which can coalesce the heartbeat and observed-state
    /// messages that arrive on the same cadence.
    @discardableResult
    func updateAvailableResources(_ resources: AgentResources) -> Bool {
        // A heartbeat or reconnect from an older agent must not undo a
        // server-side inventory refusal and resume placement on a blind host.
        let cpu = manifestInventoryComplete == false ? 0 : Int(resources.availableCpu)
        let memory: Int64 = manifestInventoryComplete == false ? 0 : resources.availableMemory
        let disk: Int64 = manifestInventoryComplete == false ? 0 : resources.availableDisk
        guard
            availableCPU != cpu
                || availableMemory != memory
                || availableDisk != disk
                || physicalFreeDisk != resources.physicalFreeDisk
                || memoryAccounting != resources.optionalMemoryAccounting
                || availableCPUMicroUnits
                    != resources.optionalAvailableCpuMicroUnits
        else { return false }
        availableCPU = cpu
        availableMemory = memory
        availableDisk = disk
        physicalFreeDisk = resources.physicalFreeDisk
        availableCPUMicroUnits = resources.optionalAvailableCpuMicroUnits
        memoryAccounting = resources.optionalMemoryAccounting
        return true
    }

    var resources: AgentResources {
        return AgentResources(
            totalCPU: totalCPU,
            availableCPU: availableCPU,
            totalMemory: totalMemory,
            availableMemory: availableMemory,
            totalDisk: totalDisk,
            availableDisk: availableDisk,
            physicalFreeDisk: physicalFreeDisk,
            memoryAccounting: memoryAccounting,
            availableCPUMicroUnits: availableCPUMicroUnits
        )
    }
}

enum AgentStatus: String, Codable, CaseIterable, Sendable {
    case online = "online"
    case offline = "offline"
    case connecting = "connecting"
    case error = "error"
}

/// Who assigned an agent's `updateDesiredVersion` (STR-145). Both sources feed
/// the same declarative field but differ in who may reset the assignment.
enum AgentUpdateAssignmentSource: String, Codable, Sendable {
    /// The fleet auto-update sweep, advancing enrolled agents to the
    /// deployment's target version.
    case rollout = "rollout"
    /// An operator's `POST /api/agents/:id/actions/update`. Needs no
    /// auto-update enrollment, may carry an explicit artifact, and is never
    /// reset as "stale" — the version was chosen deliberately.
    case manual = "manual"
}

extension Agent {
    /// Assigns an update, writing every field the assignment consists of at
    /// once. Both assigners go through here rather than setting the fields
    /// themselves, because `updateAssignmentSource` reads as nil without a
    /// version: written in the other order, a manual assignment would read back
    /// as `.rollout` and be swept away as stale — silently, at the next tick.
    /// Callers save.
    func assignUpdate(
        version: String,
        source: AgentUpdateAssignmentSource,
        artifact: ResolvedAgentArtifact? = nil,
        at now: ClusterInstant
    ) {
        updateDesiredVersion = version
        updateAssignmentSource = source
        updateArtifactOverride = artifact
        updateHealthBaseline = AgentUpdateHealthBaseline(
            assignedAt: now.date,
            capabilities: workingUpdateCapabilities(at: now).sorted(),
            inventoryHealthy: manifestInventoryComplete != false && manifestStatusReason == nil)
        updateTargetRegisteredAt = nil
        updateVerificationStartedAt = nil
        updateInventoryReceivedAt = nil
        updateAttemptedAt = now.date
        updateBlockedReason = nil
        updateFailureReason = nil
    }

    /// Tells one assignment, or one retry of it, from the next in the messages
    /// with the agent (`DesiredAgentUpdate.assigned_at_ms`). Not the clock of the
    /// health budget: that one stops and restarts without anybody asking for
    /// another try.
    var updateAssignedAtMs: Int64? {
        guard updateDesiredVersion != nil, let baseline = updateHealthBaseline else { return nil }
        let requested = baseline.requestedAgainAt ?? baseline.assignedAt
        return Int64((requested.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// Clears every update-assignment field: the version, who assigned it, any
    /// pinned artifact, the health-budget clock, and the reported
    /// blocker/failure. Used when the assignment converges, when its target
    /// goes stale, when an operator cancels it, and when an operator withdraws
    /// auto-update. Callers save.
    func clearUpdateAssignment() {
        updateDesiredVersion = nil
        updateAssignmentSource = nil
        updateArtifactOverride = nil
        updateAttemptedAt = nil
        updateHealthBaseline = nil
        updateTargetRegisteredAt = nil
        updateVerificationStartedAt = nil
        updateInventoryReceivedAt = nil
        updateBlockedReason = nil
        updateFailureReason = nil
    }

    /// Records a terminal failure for the current assignment. The assignment
    /// itself stays for operator inspection and explicit recovery, but the
    /// pinned artifact goes, because it may carry a presigned credential and
    /// this update is not finishing on its own. Re-issuing the update supplies
    /// a fresh one. Callers save.
    func recordUpdateFailure(_ reason: String, cause: AgentUpdateFailureCause = .other) {
        updateFailureReason = reason
        updateHealthBaseline?.failureCause = cause
        updateBlockedReason = nil
        updateArtifactOverride = nil
    }

    /// Whether this version may stay, for the agent that runs it. Only what the
    /// new version did wrong sends it back; an update that failed for another
    /// reason is an operator's to look at.
    var updateReview: AgentUpdateReview {
        guard let assigned = updateDesiredVersion,
            !AgentVersionTarget.updateAvailable(agentVersion: version, target: assigned)
        else { return AgentUpdateReview(verdict: .keep) }
        guard let reason = updateFailureReason else { return AgentUpdateReview(verdict: .pending) }
        guard updateHealthBaseline?.failureCause == .unhealthy else { return AgentUpdateReview(verdict: .keep) }
        return AgentUpdateReview(verdict: .goBack, reason: reason)
    }

    /// Lets this agent make the changes to its host that nobody notices (#2134),
    /// while the rollout waits for it and for no other host. Only where automatic
    /// updates are on: a manual update of another agent changes only the agent.
    var hostSetupPermission: HostSetupPermission? {
        guard autoUpdate, updateFailureReason == nil,
            updateHealthBaseline?.hasHostSetupTurn ?? (updateAttemptedAt != nil), let assignedAt = updateAssignedAtMs
        else { return nil }
        return HostSetupPermission(assignedAtMs: assignedAt)
    }

    /// Whether an update of this agent makes those changes first. One that was
    /// parked goes on without them while another host has its turn.
    var updateSetsUpHost: Bool { autoUpdate && updateHealthBaseline?.hasHostSetupTurn != false }

    /// Whether this host still lacks changes that its agent makes by itself. The
    /// agent looks a few seconds after it starts, and again after it made them. An
    /// update that has no turn for them doesn't wait, and the host gets one later.
    var awaitsHostSetup: Bool {
        updateSetsUpHost
            && hostSetup?.automaticChanges.isEmpty == false
    }

    /// Gives an agent that already runs `version` its turn to set its host up, as
    /// after an update by an agent that couldn't do it. Callers save.
    func assignHostSetup(at now: ClusterInstant) {
        assignUpdate(version: version, source: .rollout, at: now)
        // It runs the target already, so nothing else would start the checks.
        updateTargetRegisteredAt = now.date
    }

    /// The new version is here, after nobody could tell what became of it. That
    /// says nothing against it: its checks start over with their full time.
    private func resumeUpdateVerification(at receivedAt: Date) {
        let isReturning =
            updateTargetRegisteredAt == nil
            || lastHeartbeat.map { receivedAt.timeIntervalSince($0) >= Self.onlineWindow } ?? true
        guard isReturning else { return }
        if updateHealthBaseline?.failureCause == .lostContact {
            updateFailureReason = nil
            updateHealthBaseline?.failureCause = nil
        }
        if updateFailureReason == nil { updateAttemptedAt = receivedAt }
    }
}

// MARK: - Agent Extensions for Registration

extension Agent {
    /// Applies every mutable field carried by an agent registration. Existing
    /// and newly enrolled agents share this path so capability and resource
    /// additions cannot drift between create and reconnect.
    func apply(
        registration: AgentRegisterMessage,
        dependencyObservations: [NodeDependencyObservation],
        receivedAt: Date
    ) {
        if let target = updateDesiredVersion {
            let isTarget = !AgentVersionTarget.updateAvailable(agentVersion: registration.version, target: target)
            if isTarget { resumeUpdateVerification(at: receivedAt) }
            updateTargetRegisteredAt = isTarget ? receivedAt : nil
            // Registration can carry a cached probe. Require a later check on this socket.
            let cached = dependencyObservations.first { $0.id == .cephCluster }
            updateHealthBaseline?.cephProbeAt = cached?.checkedAt.date
            updateHealthBaseline?.cephProbeSequence = cached?.optionalProbeSequence
            updateVerificationStartedAt = nil
            updateInventoryReceivedAt = nil
        }
        hostname = registration.hostname
        version = registration.version
        architecture = registration.architecture.protocolValue
        operatingSystem = registration.operatingSystem.protocolValue
        hypervisors = registration.hypervisors.values
        networkCapability = registration.optionalNetworkCapability?.protocolValue
        if registration.hasHostInfo { self.hostInfo = registration.hostInfo }
        resourceClassEnforcement =
            registration.optionalResourceClassEnforcement?.values
        sandboxCapable = registration.sandboxCapable
        sandboxNetworkingCapable = registration.sandboxNetworkingCapable
        tpmCapable = registration.tpmCapable
        resolverCapable = registration.resolverCapable
        metadataServiceCapable = registration.metadataServiceCapable
        self.dependencyObservations = dependencyObservations
        dependencyObservationsReceivedAt = receivedAt
        totalCPU = Int(registration.resources.totalCpu)
        totalMemory = registration.resources.totalMemory
        availableCPUMicroUnits =
            registration.resources.optionalAvailableCpuMicroUnits
        memoryAccounting = registration.resources.optionalMemoryAccounting
        totalDisk = registration.resources.totalDisk
        _ = updateAvailableResources(registration.resources)
        lastHeartbeat = receivedAt
        status = administrativelyOffline ? .offline : .online
    }

    /// Create an agent from a registration message.
    static func from(
        registration: AgentRegisterMessage,
        name: String,
        siteID: UUID,
        dependencyObservations: [NodeDependencyObservation] = [],
        at instant: ClusterInstant,
        trustDomain: String = PlatformTrustDomain.current
    ) -> Agent {
        let receivedAt = instant.date
        let agent = Agent(
            name: name,
            trustDomain: trustDomain,
            hostname: registration.hostname,
            version: registration.version,
            siteID: siteID,
            status: .online,
            resources: registration.resources,
            lastHeartbeat: receivedAt
        )
        agent.apply(
            registration: registration,
            dependencyObservations: dependencyObservations,
            receivedAt: receivedAt)
        return agent
    }

    /// The agent's identity — the key its socket, presence and route are stored
    /// under. Never key agent state by `name` alone.
    var identity: AgentIdentity {
        AgentIdentity(trustDomain: trustDomain, name: name)
    }

    /// Check whether the agent is considered online using the same cluster
    /// clock that stamped its heartbeat.
    func isOnline(at instant: ClusterInstant) -> Bool {
        Self.isOnline(lastHeartbeat: lastHeartbeat, administrativelyOffline: administrativelyOffline, at: instant)
    }

    static func isOnline(lastHeartbeat: Date?, administrativelyOffline: Bool, at instant: ClusterInstant) -> Bool {
        guard !administrativelyOffline else { return false }
        guard let lastHeartbeat = lastHeartbeat else { return false }
        let heartbeatAge = instant.date.timeIntervalSince(lastHeartbeat)
        return heartbeatAge >= 0 && heartbeatAge < Self.onlineWindow
    }

    static let onlineWindow: TimeInterval = 60

    /// Host CPU architecture as a typed value; nil for agents that registered
    /// before architecture reporting (or an unrecognized raw value).
    var cpuArchitecture: CPUArchitecture? {
        architecture.flatMap(CPUArchitecture.init(rawValue:))
    }

    /// Host operating system as a typed value; nil for agents that registered
    /// before OS reporting (or an unrecognized raw value).
    var hostOperatingSystem: OperatingSystem? {
        operatingSystem.flatMap(OperatingSystem.init(rawValue:))
    }

    /// Dependency samples older than three heartbeat intervals fail closed for
    /// new work even while the WebSocket and agent row remain online.
    static let dependencyObservationStaleAfter: TimeInterval = 60

    /// Whether every fresh dependency affecting `capability` permits new work.
    func dependencyAllows(_ capability: NodeCapability, at instant: ClusterInstant) -> Bool {
        let relevant = dependencyObservations.filter { $0.affectedCapabilities.values.contains(capability) }
        guard !relevant.isEmpty, let receivedAt = dependencyObservationsReceivedAt else { return false }
        return relevant.allSatisfy {
            $0.allowsNewWork(
                receivedAt: receivedAt,
                at: instant.date,
                staleAfter: Self.dependencyObservationStaleAfter)
        }
    }

    /// Gate for the capabilities only host-runtime dependencies affect
    /// (`firecracker_placement`, `sandbox_placement`; STR-343).
    ///
    /// Unlike `dependencyAllows`, absence is not refusal: an agent that did
    /// not negotiate `node-dependency/host-runtime-v1` never reports these,
    /// and its registration-time probe (`hypervisors`, `sandboxCapable`) stays
    /// the authority, as it always was. Once any observation affecting the
    /// capability is on record, it must be fresh and healthy — a stale report
    /// fails closed exactly like the libvirt one does.
    func hostRuntimeAllows(_ capability: NodeCapability, at instant: ClusterInstant) -> Bool {
        guard dependencyObservations.contains(where: { $0.affectedCapabilities.values.contains(capability) }) else {
            return true
        }
        return dependencyAllows(capability, at: instant)
    }

    /// Whether new sandboxes may be placed here: the registration-time probe,
    /// the host memory fence, and fresh host-runtime health (STR-343). The
    /// raw `sandboxCapable` is only the first of these.
    func effectiveSandboxCapable(at instant: ClusterInstant) -> Bool {
        sandboxCapable && hostMemoryProfileAllowsPlacement(at: instant)
            && hostRuntimeAllows(.sandboxPlacement, at: instant)
    }

    /// Memory profile failures (especially KSM unmerging) fence every backend,
    /// including Firecracker VMs and sandboxes without networking.
    func hostMemoryProfileAllowsPlacement(at instant: ClusterInstant) -> Bool {
        guard let profile = dependencyObservations.first(where: { $0.id == .hostMemoryProfile }) else {
            return resourceTelemetry?.hasMemoryProfile != true
        }
        guard let receivedAt = dependencyObservationsReceivedAt else { return false }
        return profile.allowsNewWork(
            receivedAt: receivedAt, at: instant.date,
            staleAfter: Self.dependencyObservationStaleAfter)
    }

    /// Hypervisor backends this agent can actually run. Agents probe each
    /// backend before reporting it, so an empty list means the agent cannot
    /// run VMs at all — it stays registered but is never eligible for
    /// placement. No QEMU fallback here: assuming QEMU for an empty list
    /// would defeat the agent-side probe in exactly the case it exists for.
    func supportedHypervisors(at instant: ClusterInstant) -> [HypervisorType] {
        guard hostMemoryProfileAllowsPlacement(at: instant) else { return [] }
        return hypervisors.filter { support in
            guard support.available else { return false }
            switch support.type {
            case .qemu: return dependencyAllows(.qemuPlacement, at: instant)
            case .firecracker: return hostRuntimeAllows(.firecrackerPlacement, at: instant)
            default: return true
            }
        }.map(\.type)
    }

    /// Whether this agent proved that its usable QEMU backend can attach a
    /// host-backed virtio-vsock device. Missing capability is fail-closed so
    /// registrations persisted before the probe do not attract guest-agent
    /// VMs.
    var supportsVsock: Bool {
        hypervisors.contains {
            $0.type == .qemu && $0.available && $0.supportsVsock == true
        }
    }

    /// The address at which this agent receives live migrations, or nil when it
    /// takes part in none (STR-13). An agent without an endpoint cannot be a
    /// target, and advertising is what makes it able to be a source.
    var liveMigrationEndpoint: String? {
        liveMigrationHypervisor.flatMap(\.optionalLiveMigrationEndpoint)
    }

    var supportsLiveMigration: Bool { liveMigrationHypervisor != nil }

    private var liveMigrationHypervisor: HypervisorSupport? {
        hypervisors.first { $0.type == .qemu && $0.available && $0.supportsLiveMigration == true }
    }

    /// Whether the agent explicitly advertised a node-agent guest-exec bridge
    /// for the requested VM backend. Vsock support is necessary but not
    /// sufficient: until STR-82 lands, current agents attach the device but
    /// deliberately reject `.virtualMachine` exec messages.
    func supportsGuestExec(for hypervisor: HypervisorType) -> Bool {
        hypervisors.contains {
            $0.type == hypervisor && $0.available && $0.supportsGuestExec == true
        }
    }

    /// Whether this registration explicitly proves that its QEMU/libvirt path
    /// can apply and read back per-volume I/O ceilings. Missing is fail-closed
    /// so a pre-STR-270 registration cannot accept an unenforceable policy.
    func supportsVolumeIOLimits(at instant: ClusterInstant) -> Bool {
        hypervisors.contains {
            $0.type == .qemu && $0.available && $0.supportsVolumeIoLimits == true
                && dependencyAllows(.qemuPlacement, at: instant)
        }
    }

    /// Only OVN-backed agents can provide VM-to-VM networking; user-mode
    /// (SLIRP) agents cannot. Absence is not capability.
    func supportsInterVMNetworking(at instant: ClusterInstant) -> Bool {
        networkCapability.flatMap(NetworkCapability.init(rawValue:)) == .overlay
            && dependencyAllows(.overlayNetworking, at: instant)
    }

    func effectiveSandboxNetworkingCapable(at instant: ClusterInstant) -> Bool {
        sandboxNetworkingCapable && dependencyAllows(.sandboxNetworking, at: instant)
    }

    /// `ResolverCapability` asks the same of a whole site in SQL, about each
    /// agent's last report; change the two together.
    func effectiveResolverCapable(at instant: ClusterInstant) -> Bool {
        resolverCapable && dependencyAllows(.networkResolver, at: instant)
    }

    /// Whether the structured registration report proves that this agent can
    /// capture and restore one snapshot artifact family.
    ///
    /// QEMU owns VM checkpoints and volume overlays. Sandbox checkpoints need
    /// both Firecracker snapshot support and the separately probed sandbox
    /// runtime; a Firecracker binary alone cannot load Strato's guest image.
    func supportsSnapshotArtifact(_ kind: SnapshotArtifactKind, at instant: ClusterInstant) -> Bool {
        guard hostMemoryProfileAllowsPlacement(at: instant) else { return false }
        let backend: HypervisorType
        switch kind {
        case .volumeSnapshot, .vmCheckpoint:
            backend = .qemu
        case .sandboxSnapshot:
            guard effectiveSandboxCapable(at: instant) else { return false }
            backend = .firecracker
        case .unspecified, .UNRECOGNIZED:
            return false
        }

        return hypervisors.contains {
            $0.type == backend && $0.available && $0.supportsSnapshots
                && (backend != .qemu || dependencyAllows(.qemuPlacement, at: instant))
                && (backend != .firecracker || hostRuntimeAllows(.firecrackerPlacement, at: instant))
        }
    }

    /// The status clients should see after accounting for heartbeat age.
    ///
    /// This is deliberately non-mutating: GET endpoints use it when building
    /// response DTOs, while registration/heartbeat handling and the stale-agent
    /// monitor own durable status transitions.
    func statusBasedOnHeartbeat(at instant: ClusterInstant) -> AgentStatus {
        Self.heartbeatStatus(status, administrativelyOffline: administrativelyOffline, online: isOnline(at: instant))
    }

    static func heartbeatStatus(_ status: AgentStatus, administrativelyOffline: Bool, online: Bool) -> AgentStatus {
        guard !administrativelyOffline else { return .offline }
        if online && status == .offline { return .online }
        if !online && status == .online { return .offline }
        return status
    }

    /// The agent's org-or-OU owner; nil only for rows that predate mandatory
    /// scoping and were never backfilled (a fresh install has none).
    var organizationScope: OrganizationScope? {
        get {
            if let orgID = self.$organization.id { return .organization(orgID) }
            if let ouID = self.$organizationalUnit.id { return .organizationalUnit(ouID) }
            return nil
        }
        set {
            self.$organization.id = newValue?.organizationID
            self.$organizationalUnit.id = newValue?.organizationalUnitID
        }
    }

    /// The root organization the agent is dedicated to (OU scope resolves to
    /// its owning org).
    func rootOrganizationID(on db: Database) async throws -> UUID? {
        try await organizationScope?.rootOrganizationID(on: db)
    }

    /// Whether this agent hosts, or is about to receive, a VM, sandbox, or
    /// volume whose project belongs to a different organization than the agent
    /// itself.
    ///
    /// Until the scheduler and volume placement enforce org-scoped placement
    /// (phase 2 of the hierarchy overhaul), an agent may host workloads from
    /// another tenant: cross-org placements from before scoping, or new ones
    /// the still-unscoped placement paths make. A delegated org admin must not
    /// be able to take down another tenant's workloads or strand its detached
    /// volumes, which is what the tier-1 `platform-agent-foreign-workloads`
    /// forbid keys on.
    ///
    /// Projects are resolved once each rather than once per workload: a busy
    /// agent hosts many VMs from few projects.
    func hostsForeignWorkloads(on db: Database) async throws -> Bool {
        let agentOrg = try await rootOrganizationID(on: db)
        let agentIDString = try requireID().uuidString

        var projectIDs: Set<UUID> = []
        projectIDs.formUnion(
            try await VM.query(on: db).filter(\.$hypervisorId == agentIDString).all().map { $0.$project.id })
        projectIDs.formUnion(
            try await Sandbox.query(on: db).filter(\.$hypervisorId == agentIDString).all().map { $0.$project.id })
        // A VM on its way here still belongs to the source, but this agent is
        // already told how to run it.
        projectIDs.formUnion(
            try await VM.query(on: db)
                .join(VMMigration.self, on: \VMMigration.$vm.$id == \VM.$id)
                .filter(VMMigration.self, \.$targetAgentID == requireID())
                .filter(VMMigration.self, \.$status ~~ VMMigrationStatus.active)
                .all().map { $0.$project.id })
        let volumeIDs = try await VolumeReplica.query(on: db)
            .filter(\.$agentId == agentIDString)
            .filter(\.$state ~~ VolumeService.authoritativeReplicaStates)
            .all()
            .map(\.$volume.id)
        if !volumeIDs.isEmpty {
            projectIDs.formUnion(
                try await Volume.query(on: db).filter(\.$id ~~ Array(Set(volumeIDs))).all()
                    .map { $0.$project.id })
        }

        for projectID in projectIDs {
            guard let project = try await Project.find(projectID, on: db) else { continue }
            let projectOrg = try await project.getRootOrganizationId(on: db)
            if projectOrg != agentOrg { return true }
        }
        return false
    }
}

// MARK: - DTO for API responses

struct AgentResponse: Content {
    let id: UUID
    let name: String
    let hostname: String
    let version: String
    let status: AgentStatus
    let administrativelyOffline: Bool
    let cordoned: Bool
    let drainStatus: AgentDrainStatus?
    let resources: AgentResources
    let architecture: CPUArchitecture?
    let operatingSystem: OperatingSystem?
    let hypervisors: [HypervisorSupport]
    let networkCapability: NetworkCapability?
    let sandboxCapable: Bool
    /// Whether a sandbox on this host can have a NIC (STR-103) — it advertised
    /// OVN, the jailer barrier, and a networking-capable guest image at its
    /// last registration. Always false when `sandboxCapable` is.
    let sandboxNetworkingCapable: Bool
    /// Whether this host can back a guest TPM 2.0 (issue #565) — it advertised
    /// a usable swtpm at its last registration.
    let tpmCapable: Bool
    /// Whether this host can run the per-network DNS resolver (STR-40).
    let resolverCapable: Bool
    /// Whether this host initialized the guest-facing instance metadata
    /// service. IMDS-backed VMs only place on nodes reporting true.
    let metadataServiceCapable: Bool
    /// Fresh dependency health used for feature-scoped placement gates.
    let dependencyObservations: [NodeDependencyObservation]
    /// Control-plane receipt time used to determine snapshot freshness.
    let dependencyObservationsReceivedAt: Date?
    /// Latest host PSI, reclaim, swap, OOM, and MGLRU snapshot.
    let resourceTelemetry: HostResourceTelemetry?
    let memoryAccounting: HostMemoryAccounting?
    /// Control-plane receipt time for the snapshot above.
    let resourceTelemetryReceivedAt: Date?
    /// Descriptive hardware/platform/OS details for operator display; nil for
    /// agents that registered before host-info reporting.
    let hostInfo: HostInfo?
    /// The network ports of the host's cards. Nil until the agent has reported
    /// them, as with one too old to do it.
    let networkPorts: [HostNetworkPort]?
    /// How the host's setup compares with what the agent's release would set up.
    /// Nil until the agent has looked, and on hosts that Strato's installer
    /// didn't set up.
    let hostSetup: HostSetupReport?
    /// The addresses of the host's own network devices, with their prefixes.
    let hostAddresses: [String]?
    /// Whether the host's connection to the site's outside network worked when
    /// the agent last checked.
    let uplinkReady: Bool?
    let siteId: UUID
    let organizationId: UUID?
    let organizationalUnitId: UUID?
    let lastHeartbeat: Date?
    let labels: [String: String]
    let annotations: [String: String]
    let createdAt: Date?
    let isOnline: Bool
    /// The version this agent should be running (see `AgentVersionTarget`);
    /// nil when the deployment has no meaningful target (dev builds).
    let targetVersion: String?
    let updateAvailable: Bool
    /// Declarative auto-update enrollment and rollout state (issue #434).
    let autoUpdate: Bool
    /// The version this agent has been assigned, while it is converging; nil
    /// once converged (or never assigned). Present for an operator's "update
    /// now" as much as for the fleet rollout — since STR-145 both assign this
    /// same field — so it is not conditional on `autoUpdate`.
    let updateDesiredVersion: String?
    /// Who assigned it: `rollout` or `manual`. Nil exactly when there is no
    /// assignment.
    let updateAssignmentSource: String?
    let updateAttemptedAt: Date?
    /// The agent's blocker or the evidence still needed for update verification.
    let updateBlockedReason: String?
    /// Terminal failure that halted the rollout at this agent, if any.
    let updateFailureReason: String?
    /// Why the agent last refused to converge a sync's workload teardowns
    /// (STR-98); nil in the steady state.
    let teardownRefusalReason: String?
    let teardownRefusedAt: Date?
    /// What the agent last reported about its workload manifest (STR-138); nil
    /// in the steady state. Non-nil is always operator-actionable: either the
    /// host is quarantined because it cannot read the manifest, or it is
    /// holding workloads this agent build cannot route.
    let manifestStatusReason: String?
    let manifestStatusAt: Date?
    /// False while this agent cannot enumerate its own workloads. Its capacity
    /// reads as zero and it converges nothing until the manifest is repaired.
    let manifestInventoryComplete: Bool?
    /// Workloads this agent holds that no desired-state sync accounts for and
    /// whose teardown the control plane refused to authorize, because a row
    /// still exists for them. Non-empty means the control plane is describing
    /// this host incorrectly — most often that the node re-enrolled under a
    /// new agent record and its workloads are still placed on the old one, in
    /// which case `placedOnAgentId` names it and the workloads can be adopted.
    ///
    /// Populated by the detail endpoint only; nil (not empty) in list
    /// responses, which don't pay for the query.
    let heldWorkloads: [HeldWorkloadSummary]?

    /// One workload an agent holds that the control plane will not authorize
    /// tearing down.
    struct HeldWorkloadSummary: Content, Sendable {
        let kind: String
        let id: UUID
        /// The workload's observed status on the agent.
        let status: String?
        /// `row_present_here` or `row_on_agent:<uuid>`.
        let reason: String?
        /// The agent record the workload's row is currently placed on, when
        /// that is a different record than the one holding it.
        let placedOnAgentId: String?
        let firstSeenAt: Date?

        init(from claim: AgentWorkloadClaim) throws {
            self.kind = claim.resourceKind.rawValue
            self.id = claim.resourceID
            self.status = claim.observedStatus
            self.reason = claim.reason
            self.placedOnAgentId = claim.placedOnAgentId
            self.firstSeenAt = claim.firstSeenAt
        }
    }

    init(
        from agent: Agent,
        targetVersion: String?,
        heldWorkloads: [HeldWorkloadSummary]? = nil,
        at instant: ClusterInstant
    ) throws {
        guard let id = agent.id else {
            throw Abort(.internalServerError, reason: "Agent missing ID")
        }

        self.id = id
        self.name = agent.name
        self.hostname = agent.hostname
        self.version = agent.version
        self.status = agent.statusBasedOnHeartbeat(at: instant)
        self.administrativelyOffline = agent.administrativelyOffline
        self.cordoned = agent.cordoned
        self.drainStatus = agent.drainStatus
        self.resources = agent.resources
        self.architecture = agent.architecture.flatMap(CPUArchitecture.init(rawValue:))
        self.operatingSystem = agent.hostOperatingSystem
        self.hypervisors = agent.hypervisors
        self.networkCapability = agent.networkCapability.flatMap(NetworkCapability.init(rawValue:))
        self.sandboxCapable = agent.effectiveSandboxCapable(at: instant)
        self.sandboxNetworkingCapable = agent.effectiveSandboxNetworkingCapable(at: instant)
        self.tpmCapable = agent.tpmCapable
        self.resolverCapable = agent.effectiveResolverCapable(at: instant)
        self.metadataServiceCapable = agent.metadataServiceCapable
        self.dependencyObservations = agent.dependencyObservations
        self.dependencyObservationsReceivedAt = agent.dependencyObservationsReceivedAt
        self.resourceTelemetry = agent.resourceTelemetry
        self.memoryAccounting = agent.memoryAccounting
        self.resourceTelemetryReceivedAt = agent.resourceTelemetryReceivedAt
        self.hostInfo = agent.hostInfo
        self.networkPorts = agent.networkPorts
        self.hostSetup = agent.hostSetup
        self.hostAddresses = agent.hostAddresses
        self.uplinkReady = agent.uplinkReady
        self.siteId = agent.$site.id
        self.organizationId = agent.$organization.id
        self.organizationalUnitId = agent.$organizationalUnit.id
        self.lastHeartbeat = agent.lastHeartbeat
        self.labels = agent.labels
        self.annotations = agent.annotations
        self.createdAt = agent.createdAt
        self.isOnline = agent.isOnline(at: instant)
        self.targetVersion = targetVersion
        self.updateAvailable = AgentVersionTarget.updateAvailable(
            agentVersion: agent.version,
            target: targetVersion
        )
        self.autoUpdate = agent.autoUpdate
        self.updateDesiredVersion = agent.updateDesiredVersion
        self.updateAssignmentSource = agent.updateAssignmentSource?.rawValue
        self.updateAttemptedAt = agent.updateAttemptedAt
        self.updateBlockedReason = agent.updateBlockedReason ?? agent.updateClusterEvidence(at: instant).pending
        self.updateFailureReason = agent.updateFailureReason
        self.teardownRefusalReason = agent.teardownRefusalReason
        self.teardownRefusedAt = agent.teardownRefusedAt
        self.manifestStatusReason = agent.manifestStatusReason
        self.manifestStatusAt = agent.manifestStatusAt
        self.manifestInventoryComplete = agent.manifestInventoryComplete
        self.heldWorkloads = heldWorkloads
    }
}

struct AgentUpdateHealthBaseline: Codable, Sendable {
    let assignedAt: Date
    let capabilities: [String]
    let inventoryHealthy: Bool
    /// Compare sequences only within a registration. Timestamps are the
    /// compatibility fallback for agents that have never sent a sequence.
    var cephProbeSequence: Int64?
    var cephProbeAt: Date?
    /// When somebody asked for another try of the same assignment.
    var requestedAgainAt: Date?
    /// Whether the agent was changing its host when last seen. Setup has its own
    /// budget, and the health budget starts over after it.
    var isSettingUpHost: Bool?
    /// Set once the assignment was parked. The rollout goes on without a parked
    /// agent, so it may change its host only while no other agent does. Nil until
    /// then, because the rollout waits for this one.
    var hasHostSetupTurn: Bool?
    /// Set with the reason of the failure. A name that this version doesn't know
    /// must not keep the row from loading.
    private var failureCauseName: String?

    init(assignedAt: Date, capabilities: [String], inventoryHealthy: Bool) {
        self.assignedAt = assignedAt
        self.capabilities = capabilities
        self.inventoryHealthy = inventoryHealthy
    }

    var failureCause: AgentUpdateFailureCause? {
        get { failureCauseName.map { AgentUpdateFailureCause(rawValue: $0) ?? .other } }
        set { failureCauseName = newValue?.rawValue }
    }
}

/// What a failed update says about the new version.
enum AgentUpdateFailureCause: String, Sendable {
    /// The new version is connected and doesn't work as the one before it did.
    case unhealthy
    /// Nobody knows how the new version is doing.
    case lostContact
    /// The agent reported it, or there was nothing to compare the version with.
    case other
}

struct AgentUpdateFailure: Sendable {
    let reason: String
    let cause: AgentUpdateFailureCause
}

extension Agent {
    func workingUpdateCapabilities(at instant: ClusterInstant) -> Set<String> {
        var result = Set<String>()
        for capability in NodeCapability.knownCases where dependencyAllows(capability, at: instant) {
            result.insert("dependency:" + capability.protocolValue)
        }
        for backend in hypervisors where supportedHypervisors(at: instant).contains(backend.type) {
            let prefix = "hypervisor:" + backend.type.protocolValue
            result.insert(prefix)
            if backend.accelerated { result.insert(prefix + ":accelerated") }
            if backend.supportsSnapshots { result.insert(prefix + ":snapshots") }
            if backend.supportsVsock == true { result.insert(prefix + ":vsock") }
            if backend.supportsGuestExec == true { result.insert(prefix + ":guest_exec") }
            if backend.supportsVolumeIoLimits == true { result.insert(prefix + ":volume_io_limits") }
        }
        if effectiveSandboxCapable(at: instant) { result.insert("sandbox") }
        if effectiveSandboxNetworkingCapable(at: instant) { result.insert("sandbox_networking") }
        if supportsInterVMNetworking(at: instant) {
            result.insert("overlay_networking")
            result.insert("networking")
        }
        if networkCapability == NetworkCapability.userMode.protocolValue { result.insert("networking") }
        if tpmCapable { result.insert("tpm") }
        if effectiveResolverCapable(at: instant) { result.insert("resolver") }
        if metadataServiceCapable { result.insert("metadata_service") }
        return result
    }
}

extension Agent {
    func hasFreshUpdateHealth(at instant: ClusterInstant) -> Bool {
        guard let assignedAt = updateHealthBaseline?.assignedAt,
            let registeredAt = updateTargetRegisteredAt, registeredAt >= assignedAt,
            let inventoryAt = updateInventoryReceivedAt, inventoryAt >= registeredAt,
            inventoryAt >= (updateAttemptedAt ?? assignedAt),
            let dependenciesAt = dependencyObservationsReceivedAt, dependenciesAt >= registeredAt,
            dependenciesAt >= (updateAttemptedAt ?? assignedAt),
            isOnline(at: instant)
        else { return false }
        return [registeredAt, inventoryAt, dependenciesAt].allSatisfy { $0 <= instant.date }
            && instant.date.timeIntervalSince(inventoryAt) < Self.dependencyObservationStaleAfter
            && instant.date.timeIntervalSince(dependenciesAt) < Self.dependencyObservationStaleAfter
    }

    /// The cause of a missing report. An agent that still sends heartbeats could
    /// have sent it; from any other, nothing gets through. A heartbeat comes
    /// every 20 seconds, so this knows about a lost connection before the reports
    /// count as stale.
    func missingUpdateReportCause(at instant: ClusterInstant) -> AgentUpdateFailureCause {
        guard let lastHeartbeat, isOnline(at: instant), instant.date.timeIntervalSince(lastHeartbeat) < 30 else {
            return .lostContact
        }
        return .unhealthy
    }

    private static let cephCapability = "dependency:" + NodeCapability.cephClusterHost.protocolValue

    /// A disabled cluster is always reported healthy, even before the first sync.
    /// Only a required probe establishes that this host has loaded its cluster role.
    /// The sweep consumes each probe once, under the assignment row lock.
    struct ClusterEvidence {
        let probeAt: Date?
        var sequence: Int64? = nil
        let pending: String?
    }

    func updateClusterEvidence(at instant: ClusterInstant) -> ClusterEvidence {
        guard let baseline = updateHealthBaseline, baseline.capabilities.contains(Self.cephCapability),
            updateTargetRegisteredAt != nil, updateFailureReason == nil
        else { return ClusterEvidence(probeAt: nil, pending: nil) }
        guard hasFreshUpdateHealth(at: instant) else {
            return ClusterEvidence(probeAt: nil, pending: "Waiting for fresh target inventory and dependency reports")
        }
        guard let probe = dependencyObservations.first(where: { $0.id == .cephCluster }) else {
            return ClusterEvidence(probeAt: nil, pending: "Waiting for the managed Ceph cluster probe")
        }
        let checkedAt = probe.checkedAt.date
        let sequence = probe.optionalProbeSequence
        let newer: Bool
        if let previous = baseline.cephProbeSequence {
            // A legacy or replayed heartbeat cannot downgrade the ordering
            // guarantee once this session has provided a sequence.
            newer = sequence.map { $0 > previous } ?? false
        } else {
            newer = sequence != nil || baseline.cephProbeAt.map { checkedAt > $0 } ?? true
        }
        if !newer {
            return ClusterEvidence(probeAt: nil, pending: "Waiting for a newer managed Ceph cluster probe")
        }
        if updateVerificationStartedAt == nil, probe.desiredState == .disabled, probe.functionalState == .healthy {
            return ClusterEvidence(
                probeAt: checkedAt, sequence: sequence, pending: "Waiting for the agent to apply its managed Ceph role")
        }
        return ClusterEvidence(probeAt: checkedAt, sequence: sequence, pending: nil)
    }

    func updateHealthVerificationFailure(
        at instant: ClusterInstant, cluster: ClusterEvidence
    ) -> AgentUpdateFailure? {
        guard let baseline = updateHealthBaseline else {
            return AgentUpdateFailure(
                reason:
                    "missing pre-update health baseline; review agent health and explicitly cancel this assignment after any needed recovery",
                cause: .other)
        }
        guard baseline.inventoryHealthy else {
            return AgentUpdateFailure(
                reason:
                    "inventory was degraded at assignment; recover inventory, review agent health, and explicitly cancel this assignment",
                cause: .other)
        }
        if updateVerificationStartedAt != nil && !hasFreshUpdateHealth(at: instant) {
            return AgentUpdateFailure(
                reason:
                    "agent disappeared or target-version health became stale during verification; check agent and inventory reports",
                cause: missingUpdateReportCause(at: instant))
        }
        return regression(from: baseline, at: instant, cluster: cluster).map {
            AgentUpdateFailure(reason: $0, cause: .unhealthy)
        }
    }

    private func regression(
        from baseline: AgentUpdateHealthBaseline, at instant: ClusterInstant, cluster: ClusterEvidence
    ) -> String? {
        guard hasFreshUpdateHealth(at: instant) else { return nil }
        if manifestInventoryComplete == false || manifestStatusReason != nil {
            return "target-version inventory is incomplete or degraded: "
                + (manifestStatusReason ?? "inventory enumeration failed")
        }
        // Unresolved Ceph evidence must neither pass verification nor mask unrelated losses.
        var required = Set(baseline.capabilities)
        if cluster.pending != nil { required.remove(Self.cephCapability) }
        for observation in dependencyObservations where observation.desiredState == .required {
            let requiredFeature = observation.affectedCapabilities.values.contains {
                required.contains("dependency:" + $0.protocolValue)
            }
            if (requiredFeature || observation.id == .hostMemoryProfile), observation.functionalState != .healthy {
                return "target-version required dependency is degraded or unhealthy: " + observation.id.protocolValue
            }
        }
        let lost = required.subtracting(workingUpdateCapabilities(at: instant)).sorted()
        if !lost.isEmpty {
            return "target-version lost required working capabilities: " + lost.joined(separator: ", ")
        }
        guard hostMemoryProfileAllowsPlacement(at: instant) else {
            return "target-version host memory dependency is unhealthy"
        }
        return nil
    }
}
