import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import StratoShared
import StratoAgentCore
import StratoAgentSPIFFE

#if os(Linux)
// One shared Firecracker client backs both VMs and sandboxes (issue #421).
import SwiftFirecracker
// geteuid(): the jailer needs root, so the start-time jailer resolution
// (issue #425) checks the effective uid.
import Glibc
#endif

/// Owns SPIFFE clients, registration, desired-state polling, and control-plane identity.
extension Agent {
    // MARK: - SPIFFE Helpers

    func createSPIFFEClient(config: SPIFFEConfig) throws -> any SPIFFEClientProtocol {
        try Self.makeSPIFFEClient(config: config, agentName: initialAgentID, logger: logger)
    }

    static func makeSPIFFEClient(
        config: SPIFFEConfig, agentName: String, logger: Logger
    ) throws -> any SPIFFEClientProtocol {
        let trustDomain = config.trustDomain ?? SPIFFEConfig.defaultTrustDomain
        let agentName = agentName.replacingOccurrences(of: ".", with: "-")
        let spiffeID = SPIFFEIdentity(trustDomain: trustDomain, path: "/agent/\(agentName)")

        switch config.sourceType {
        case "files":
            guard let certPath = config.certificatePath,
                let keyPath = config.privateKeyPath,
                let bundlePath = config.trustBundlePath
            else {
                throw AgentError.spiffeConfigurationError(
                    "File-based SPIFFE requires certificate_path, private_key_path, and trust_bundle_path"
                )
            }

            logger.info(
                "Using file-based SPIFFE client",
                metadata: [
                    "certificatePath": .string(certPath),
                    "strato.agent.identity": .string(spiffeID.uri),
                ])

            return FileSPIFFEClient(
                certificatePath: certPath,
                privateKeyPath: keyPath,
                trustBundlePath: bundlePath,
                spiffeID: spiffeID,
                logger: logger
            )

        case "workload_api", nil:
            let socketPath = config.workloadAPISocketPath ?? SPIFFEConfig.defaultWorkloadAPISocketPath

            logger.info(
                "Using Workload API SPIFFE client",
                metadata: [
                    "socketPath": .string(socketPath),
                    "strato.agent.identity": .string(spiffeID.uri),
                ])

            return WorkloadAPISPIFFEClient(
                socketPath: socketPath,
                logger: logger
            )

        default:
            throw AgentError.spiffeConfigurationError(
                "Unknown SPIFFE source_type: \(config.sourceType ?? "nil"). Use 'files' or 'workload_api'"
            )
        }
    }

    /// Pinned control-plane identity built from the configured (or
    /// trust-domain-derived) control-plane SPIFFE ID and the roots the current
    /// SVID holds for *that identity's* trust domain — the SVID's own bundle
    /// in a single-domain deployment, its federated bundle for the platform
    /// domain once the agent lives in its org's domain (issue #600). Rebuilt
    /// on every rotation so rotated roots are picked up along with the SVID.
    func makeControlPlanePinning(spiffe: SPIFFEConfig) async throws -> SPIFFEPeerPinning {
        guard let svidManager else {
            throw AgentError.spiffeConfigurationError("SVID manager not initialized")
        }
        let svid = try await svidManager.getSVID()
        return try SPIFFEPeerPinning(
            expectedSPIFFEID: spiffe.resolvedControlPlaneSPIFFEID,
            svid: svid)
    }

    /// The current SVID-backed client TLS configuration, looked up fresh so
    /// rotated SVIDs are picked up without any re-wiring. Throws until the
    /// SVID manager has started.
    func currentSVIDTLSConfiguration() async throws -> TLSConfiguration {
        guard let svidManager else {
            throw AgentError.spiffeConfigurationError("no SVID is available yet for an mTLS download")
        }
        return try await svidManager.getTLSConfiguration()
    }

    /// The client for every HTTP request to the control plane (artifacts,
    /// update binaries it hosts, the desired-state poll, guest identities),
    /// authenticating with the agent's SVID over mTLS and accepting only the
    /// pinned control-plane identity as the server, like the WebSocket does
    /// (#552, STR-485).
    func makeMTLSArtifactDownloader(
        timeouts: MTLSArtifactDownloader.Timeouts = .production
    ) -> MTLSArtifactDownloader {
        let logger = logger
        let controlPlane = configuration.spiffeConfig?.resolvedControlPlaneSPIFFEID
        return MTLSArtifactDownloader(
            tlsConfigurationProvider: { [weak self] in
                guard let self else {
                    throw AgentError.spiffeConfigurationError("agent is shutting down")
                }
                return try await self.currentSVIDTLSConfiguration()
            },
            verifyServer: { channel in
                // Without a SPIFFE section there is no identity to hold the
                // server to, and so no server to accept.
                guard let controlPlane else {
                    return channel.close().flatMapThrowing {
                        throw AgentError.spiffeConfigurationError("no control-plane SPIFFE ID is configured")
                    }
                }
                return SPIFFETLSConfig.requirePeer(
                    controlPlane, on: channel, peerDescription: "control plane", logger: logger)
            },
            logger: logger,
            timeouts: timeouts
        )
    }

    /// Downloader for agent-update artifacts: URLs targeting the control
    /// plane's origin fetch over SVID mTLS (they sit behind the Envoy mTLS
    /// listener, issue #493); everything else — GitHub release URLs, `file://`
    /// overrides on air-gapped hosts — keeps the stock path.
    func makeUpdateArtifactDownload() -> AgentUpdater.Downloader {
        let mtlsDownloader = makeMTLSArtifactDownloader()
        let base = controlPlaneHTTPBase
        return { url, destination in
            if MTLSArtifactDownloader.targetsOrigin(url, of: base) {
                try await mtlsDownloader.downloadArtifact(url: url, to: destination)
            } else {
                try await AgentUpdater.defaultDownload(from: url, to: destination)
            }
        }
    }

    func handleSVIDRotation() async {
        logger.info("SVID rotated, updating WebSocket TLS configuration")

        do {
            guard let spiffe = configuration.spiffeConfig else {
                // Unreachable while SPIFFE is mandatory at startup; log rather
                // than return silently so a future refactor that loosens that
                // shows up as a rotation that stopped happening.
                logger.error("SVID rotated but no SPIFFE configuration is present; pinning not updated")
                return
            }
            let newTLSConfig = try await svidManager?.getTLSConfiguration()
            let newPinning = try await makeControlPlanePinning(spiffe: spiffe)
            if let client = websocketClient {
                await client.updateTLSConfiguration(newTLSConfig, spiffePinning: newPinning)
            }
            logger.info("WebSocket TLS configuration updated after SVID rotation")
        } catch {
            logger.error("Failed to update TLS configuration after SVID rotation: \(error)")
        }
    }

    func prepareForWorkloadRegistration(
        fetchBridge: (@Sendable () async throws -> AgentUpdateBridgeResponse?)? = nil,
        updater: AgentUpdater? = nil
    ) async throws {
        // Probe the frozen exchange before sending a workload registration DTO.
        // Failure is retryable; ordinary registration never resolves wire skew.
        guard let url = URL(string: controlPlaneHTTPBase + AgentUpdateBridgeResponse.path) else {
            throw AgentError.registrationFailed("Invalid update-only exchange URL")
        }
        let bridge: AgentUpdateBridgeResponse?
        if let fetchBridge {
            bridge = try await fetchBridge()
        } else {
            guard let svidManager, let spiffe = configuration.spiffeConfig else {
                throw AgentError.spiffeConfigurationError("no SPIFFE identity is available for the update bridge")
            }
            // One snapshot supplies both client credentials and expected peer
            // roots, including federation, across credential rotation.
            let svid = try await svidManager.getSVID()
            bridge = try await SPIFFEUpdateBridge.fetch(
                url: url, svid: svid,
                expectedSPIFFEID: spiffe.resolvedControlPlaneSPIFFEID,
                on: eventLoopGroup, logger: logger)
        }
        if let bridge {
            guard bridge.exchangeVersion == 1 else {
                throw AgentUpdateBridgeResponse.BridgeError.unsupportedExchange
            }
            if bridge.workloadWireVersion != Int(AgentProtocolCompatibility.major) {
                // Preserve the established workload session on a failed
                // probe. Only verified skew can withdraw its workload poller.
                await desiredStatePoller?.stop()
                let update = try bridge.skewUpdate(agentWireVersion: Int(AgentProtocolCompatibility.major))
                logger.notice("Wire skew: workload registration refused; using staged update-only assignment")
                // Hearing that the control plane isn't ready for this version is no
                // fault of this version.
                updateParticipant?.recordContact()
                await handleDesiredAgentUpdate(update, reportWorkloadStatus: false, updater: updater)
                throw AgentError.registrationFailed(
                    "Wire skew requires a staged bridge update or out-of-band installation")
            }
        }
    }

    func registerWithControlPlane() async throws {
        let resources = await getAgentResources()

        // A network service that failed to connect earlier may be fixable by
        // now (OVS installed, ovn-controller restarted); retry once before
        // computing the networking report so a fixed host reports overlay
        // support on reconnect instead of only after a restart.
        if networkService != nil, !networkServiceConnected {
            networkServiceConnected = await connectNetworkService()
        }

        // Probe on every registration (initial and reconnect) so the control
        // plane sees the host as it is now, not as it was at process start —
        // e.g. Firecracker installed or /dev/kvm permissions fixed since then.
        // The host preflight (storage directories, qemu-img, firmware,
        // OVN/OVS dependencies) runs on the same cadence and gates the
        // per-hypervisor probes: a host that cannot store VM disks must not
        // advertise any hypervisor, whatever the binary probes say.
        //
        // Simulation mode bypasses the probes and preflight entirely: there is
        // no real hypervisor to detect, so it advertises the mock backends as
        // available+accelerated to make the agent placement-eligible.
        var hypervisors: [HypervisorSupport]
        // Whether this host can back a guest TPM 2.0 (issue #565). Simulation
        // mode asserts it for the same reason it asserts the sandbox runtime:
        // the host fact it checks for is meaningless to a mock backend, and
        // withholding it would make simulated fleets unusable for scale-testing
        // Windows-shaped placement.
        var hostPreflightReport: HostPreflight.Report? = nil
        var tpmAvailable = isSimulationMode
        // Mock backends hold no cgroups to read back, so a simulated agent
        // reports none and only ever receives guaranteed workloads.
        var burstableSupport: [BurstableHostSupport] = []
        if isSimulationMode {
            hypervisors = Agent.simulatedHypervisorSupport()
        } else {
            // One `virsh` call answers reachability and version together; the
            // vTPM question is a second one, and it is only worth asking of a
            // daemon that answered the first. Skipping it on a broken host
            // saves a subprocess per reconnect and, more importantly, keeps the
            // preflight from printing an "install swtpm" remedy underneath the
            // gating "libvirt is not usable" one.
            let libvirt = await probeLibvirt()
            let preflight = runHostPreflight(
                libvirt: libvirt, tpmSupport: await probeTPMSupport(libvirt: libvirt))
            hostPreflightReport = preflight
            tpmAvailable = preflight.tpmAvailable
            logHostPreflight(preflight)
            // The domain builder refuses a `<tpm>` element this host cannot
            // back, and this is the only place that fact is known — it comes
            // from libvirt, on the same cadence as every other probe, so a host
            // that gains swtpm advertises it on the next reconnect rather than
            // after a restart.
            await libvirtService?.setTPMSupported(tpmAvailable)
            let probed = preflight.gate(
                HypervisorProbe.probeAll(
                    libvirt: libvirt, firecrackerBinaryPath: configuration.firecrackerBinaryPath))
            // Firecracker's binary version rides the registration (issue
            // #428): snapshot mobility keys cross-agent restore placement on
            // version equality, so the control plane needs to know every version
            // that a host can load snapshots with.
            let firecrackers = FirecrackerInstallations(
                main: FirecrackerInstallation(
                    binaryPath: configuration.firecrackerBinaryPath,
                    jailerPath: configuration.sandboxJailerBinaryPath))
            let versioned = HypervisorProbe.stampingFirecrackerVersion(
                probed,
                version: await HypervisorProbe.firecrackerVersion(binaryPath: configuration.firecrackerBinaryPath),
                installedVersions: await firecrackers.installedVersions())
            burstableSupport.append(
                .qemu(libvirtUsable: versioned.contains { $0.type == .qemu && $0.available }))
            let liveMigrationEndpoint = await refreshLiveMigrationEndpoint(
                qemuAvailable: versioned.contains { $0.type == .qemu && $0.available })
            let cpuTypes =
                versioned.contains { $0.type == .qemu && $0.available }
                ? await libvirtService?.supportedCPUTypes() : nil
            hypervisors = versioned.map { support in
                guard support.type == .qemu else { return support }
                return HypervisorSupport(
                    type: support.type,
                    available: support.available,
                    accelerated: support.accelerated,
                    unavailabilityReason: support.unavailabilityReason,
                    supportsSnapshots: support.supportsSnapshots,
                    supportsVsock: preflight.vhostVsockAvailable,
                    supportsGuestExec: preflight.vhostVsockAvailable,
                    supportsVolumeIOLimits: true,
                    version: support.version,
                    supportsLiveMigration: liveMigrationEndpoint != nil,
                    liveMigrationEndpoint: liveMigrationEndpoint,
                    cpuTypes: cpuTypes
                )
            }
        }

        #if os(macOS)
        if !isSimulationMode,
            let service = hypervisorServices[.appleVirtualization] as? AppleVirtualizationService
        {
            let support = await service.support()
            hypervisors =
                (hostPreflightReport?.gate([support]) ?? [support])
                + hypervisors.filter { $0.type != .appleVirtualization }
        }
        #endif

        // The identity range gates only jailed sandboxes, never trusted
        // Firecracker VMs. Refresh on every registration so fixing the host's
        // passwd/group/subordinate-id reservations recovers capability without
        // restarting the agent.
        if configuration.sandboxJailerMode == .required {
            sandboxJailerUIDRangeBlockedReason =
                hostPreflightReport?.sandboxJailerUIDRangeFailureDetail
        } else {
            sandboxJailerUIDRangeBlockedReason = nil
        }
        await sandboxRuntime?.updateJailerBlockedReason(sandboxJailCreationBlockedReason)
        if !isSimulationMode, sandboxRuntime != nil {
            burstableSupport.append(
                .jailedSandbox(
                    jailsNewSandboxes: sandboxJailNewSandboxes,
                    jailerBlockedReason: sandboxJailCreationBlockedReason))
        }
        await applyBurstableSupport(burstableSupport)
        let networkCapability = currentNetworkCapability()

        // Sandbox runtime: probed on the same cadence, gated on Firecracker
        // (binary + KVM, folded into its probe) plus the guest base image
        // present on disk. The typed flag is what the scheduler keys sandbox
        // placement and snapshot admission on (issue #415).
        //
        // Simulation mode bypasses the host probe, mirroring the hypervisor
        // bypass above: the host artifacts it checks for (a real Firecracker,
        // the guest base image on disk) are meaningless for the mock runtime
        // (issue #470). The "never advertise what we cannot serve" invariant
        // holds either way, because capability additionally requires this
        // agent to actually hold a runtime that will serve the workload —
        // the host probe alone is necessary but not sufficient.
        let sandboxProbe: SandboxRuntimeProbe.Report
        if isSimulationMode {
            // Networking included, on the same terms as the simulated overlay
            // report above: a simulated agent exists to model a full
            // Linux host to the *scheduler*, and withholding this would quietly
            // remove networked sandboxes from everything simulation covers
            // (placement, assembly, reconciliation). Nothing is realized —
            // `sandboxNICPlacement` short-circuits to the host namespace and the
            // orchestrator is a no-op — so the promise of "no real side effects"
            // holds.
            sandboxProbe = SandboxRuntimeProbe.Report(capable: true, networkingUnavailabilityReason: nil)
        } else {
            sandboxProbe = SandboxRuntimeProbe.probe(
                firecracker: hypervisors.first { $0.type == .firecracker },
                guestImagePath: configuration.sandboxGuestImagePath,
                jailerBlockedReason: sandboxJailCreationBlockedReason,
                jailsNewSandboxes: sandboxJailNewSandboxes,
                networkCapability: networkCapability
            )
        }
        let sandboxCapable = sandboxProbe.capable && sandboxRuntime != nil
        // Sandbox networking (STR-103) is a second, strictly stronger signal on
        // the same probe: OVN, the jailer, and a guest image that brings the
        // interface up. Reported separately because the control plane needs
        // both answers — it places NIC-less sandboxes on a host with only the
        // first, and withholds `SandboxSpec.network` from it.
        let sandboxNetworkingCapable = sandboxCapable && sandboxProbe.networkingCapable
        if !sandboxCapable && !isSimulationMode {
            #if os(Linux)
            // Only worth a log where the runtime could ever exist.
            let reason = sandboxProbe.unavailabilityReason ?? "sandbox runtime was not initialized"
            logger.info(
                "Sandbox runtime unavailable; not advertising sandbox capability",
                metadata: [
                    "reason": .string(reason)
                ])
            #endif
        }

        // Logged at warning, unlike the capability above: a host that runs no
        // sandboxes at all is an ordinary configuration, but one that runs them
        // and cannot network them will silently attract only NIC-less
        // placements, which is the kind of half-working state an operator
        // should be told about rather than have to infer from a scheduler
        // refusal elsewhere in the fleet.
        if !sandboxNetworkingCapable, sandboxCapable,
            let reason = sandboxProbe.networkingUnavailabilityReason
        {
            logger.warning(
                "This host runs sandboxes but cannot give them a NIC; not advertising sandbox networking",
                metadata: [
                    "reason": .string(reason)
                ])
        }

        // Refresh after every registration-time recovery attempt and host
        // probe. The capability report and dependency snapshot must describe
        // the same host state in this registration message.
        //
        // Registration goes out before the control plane answers with a
        // protocol agreement, so it carries only observations every major-1
        // control plane decodes. The host-runtime checks (STR-343) are covered
        // here by the preflight gate above, and reach the control plane on the
        // first heartbeat once the agreement says it understands them.
        let dependencyObservations: [NodeDependencyObservation]
        if let dependencyManager {
            dependencyObservations = NodeDependencyObservation.reportable(
                await dependencyManager.refresh(), agreedCapabilities: nil)
        } else {
            dependencyObservations = []
        }

        let message = AgentRegisterMessage(
            agentId: initialAgentID,
            hostname: ProcessInfo.processInfo.hostName,
            version: BuildInfo.version,
            resources: resources,
            architecture: CPUArchitecture.current,
            hypervisors: hypervisors,
            networkCapability: networkCapability,
            protocolOffer: configuration.protocolOffer,
            sandboxCapable: sandboxCapable,
            sandboxNetworkingCapable: sandboxNetworkingCapable,
            tpmCapable: tpmAvailable,
            operatingSystem: OperatingSystem.current,
            hostInfo: HostInfoProbe.gather(),
            // Speaking wire v37 is not the same as being able to answer on the
            // resolver address, so this is reported separately — the
            // `sandboxCapable`/`tpmCapable` shape. The control plane folds it
            // across the whole site before enabling any network's resolver,
            // because the DHCP option that points guests at it is authored once
            // per network while the listener is per chassis.
            resolverCapable: resolverBinaryPath != nil,
            // `startMetadataService` sets the supervisor only after the
            // service is enabled and the host passes its Linux, OVN, and `ip`
            // tool gates. Reporting the initialized supervisor rather than the
            // config bit makes every failure path ineligible by default.
            metadataServiceCapable: metadataServers != nil,
            resourceClassEnforcement: burstableSupport.map(\.enforcement),
            dependencyObservations: dependencyObservations
        )

        guard let client = websocketClient else { throw WebSocketClientError.notConnected }
        logger.info("Sending registration message and waiting for the control plane response")
        let assignedId = try await waitForRegistrationResponse {
            try await client.sendMessage(message)
        }

        self.assignedAgentID = assignedId
        logger.info("Registration complete, assigned ID: \(assignedId)")

        await replayRecordedExecSessionsAfterRegistration()

        // Give the control plane a fresh baseline right away — it will also
        // serve us its desired state on the first poll, and the two together
        // converge any drift accumulated while disconnected.
        _ = await storageDeviceInventory.refreshForRegistration()
        await sendObservedStateReport()

        // Registration could not carry the host-runtime observations (STR-343).
        // Deliver them now rather than on the next 20-second heartbeat, so the
        // control plane's view of storage and runtime health has no gap after
        // a reconnect.
        if protocolAgreement?.capabilities.contains(AgentProtocolCompatibility.hostRuntimeDependencies) == true {
            await sendHeartbeat()
        }
    }

    /// Arm the wait before sending: a response may arrive while the transport
    /// actor is still completing its send. Send failures own only this attempt,
    /// so a delayed failure cannot resume a successor's continuation.
    func waitForRegistrationResponse(
        sending send: @escaping @Sendable () async throws -> Void
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            armRegistrationWait(continuation)
            let generation = registrationGeneration
            guard registrationContinuation != nil else { return }
            Task {
                do {
                    try await send()
                } catch {
                    guard generation == registrationGeneration else { return }
                    takeRegistrationContinuation()?.resume(throwing: error)
                }
            }
        }
    }

    /// Parks the given continuation as the pending registration wait and arms a
    /// 30s timeout bound to *this* attempt. Each attempt gets its own generation
    /// so a timeout from a superseded attempt can't fail a newer one, and the
    /// timeout task is tracked so resolving the registration cancels it instead of
    /// leaving it to fire (and leak) later.
    func armRegistrationWait(_ continuation: CheckedContinuation<String, Error>) {
        // A prior attempt's continuation may still be parked — e.g. a reconnect
        // fired before the last attempt resolved. Fail it now (cancelling its
        // timeout) so it neither leaks its awaiter nor lets a stale timeout fire.
        if let stale = takeRegistrationContinuation() {
            stale.resume(throwing: AgentError.registrationSuperseded)
        }

        registrationGeneration &+= 1
        let generation = registrationGeneration
        registrationContinuation = continuation
        guard !reconnectState.connectionWasLostDuringStartup else {
            takeRegistrationContinuation()?.resume(
                throwing: AgentError.registrationFailed(
                    "control-plane connection closed during registration"))
            return
        }
        registrationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            await self?.failRegistrationOnTimeout(generation: generation)
        }
    }

    /// Fails the registration attempt identified by `generation`, but only if it
    /// is still the current one — a timeout inherited from a superseded attempt is
    /// ignored.
    func failRegistrationOnTimeout(generation: UInt64) {
        guard generation == registrationGeneration else { return }
        guard let continuation = takeRegistrationContinuation() else { return }
        continuation.resume(throwing: AgentError.registrationTimeout)
    }

    /// Clears the pending registration continuation and cancels its bound timeout,
    /// returning the continuation so the caller can resume it exactly once. Returns
    /// nil when no registration is currently pending.
    func takeRegistrationContinuation() -> CheckedContinuation<String, Error>? {
        guard let continuation = registrationContinuation else { return nil }
        registrationContinuation = nil
        registrationTimeoutTask?.cancel()
        registrationTimeoutTask = nil
        return continuation
    }

    /// Handle registration response from control plane
    func handleRegistrationResponse(
        _ response: AgentRegisterResponseMessage, registrationGeneration expectedGeneration: UInt64? = nil
    ) async {
        guard expectedGeneration == nil || expectedGeneration == registrationGeneration else { return }
        let generation = registrationGeneration
        do {
            guard response.hasAgreement else { throw AgentProtocolCompatibility.Failure.missingMajor }
            try AgentProtocolCompatibility.validate(
                response.agreement, offered: configuration.protocolOffer)
        } catch {
            let reason = "Control plane returned an incompatible Protobuf registration agreement"
            logger.error("Registration rejected: \(reason)")
            if let continuation = takeRegistrationContinuation() {
                continuation.resume(throwing: AgentError.registrationRejected(reason))
            }
            return
        }
        guard let continuation = takeRegistrationContinuation() else {
            logger.warning("Received registration response but no continuation waiting")
            return
        }
        protocolAgreement = response.agreement
        await startDesiredStatePoller()
        guard generation == registrationGeneration,
            protocolAgreement?.inventorySessionID == response.agreement.inventorySessionID
        else {
            continuation.resume(throwing: AgentError.registrationSuperseded)
            return
        }
        continuation.resume(returning: response.agentID)
    }

    /// Start a fresh desired-state long-poll loop for this registration's
    /// negotiated session. Reconnects fetch a complete snapshot before reusing
    /// conditional requests within the new session.
    func startDesiredStatePoller() async {
        guard let agreement = protocolAgreement else { return }
        // A registration owns its poll session. Never reuse an ETag or closure
        // captured by the superseded socket's agreement.
        let previousPoller = desiredStatePoller
        desiredStatePoller = nil
        await previousPoller?.stop()
        guard protocolAgreement?.inventorySessionID == agreement.inventorySessionID else { return }

        guard let url = URL(string: controlPlaneHTTPBase + Self.desiredStatePollPath) else {
            logger.error(
                "Could not build the desired-state poll URL; desired-state sync cannot start",
                metadata: ["base": .string(controlPlaneHTTPBase)])
            return
        }

        // The downloader is built per poller rather than per request, but it
        // still resolves the TLS configuration on every call, so a rotated SVID
        // is picked up by the next poll without restarting anything.
        let downloader = makeMTLSArtifactDownloader(timeouts: .longPoll)

        let poller = DesiredStatePoller(
            fetch: { ifNoneMatch in
                try await downloader.poll(
                    url: url, ifNoneMatch: ifNoneMatch, inventorySessionID: agreement.inventorySessionID)
            },
            deliver: { [weak self] envelope in
                // Straight onto the ordinary inbound path so the fetched sync
                // lands on the `.desiredState` serialization lane and inherits
                // the ordering guarantees the reconciler relies on.
                await self?.routeInboundMessage(envelope, inventorySessionID: agreement.inventorySessionID)
            },
            onUnchanged: { [weak self] in await self?.renewObjectStorage() },
            logger: logger,
            fullRefetchInterval: configuration.desiredStateFullRefetchInterval,
            protocolAgreement: agreement
        )
        desiredStatePoller = poller
        await poller.start()
        guard protocolAgreement?.inventorySessionID == agreement.inventorySessionID else {
            if desiredStatePoller === poller { desiredStatePoller = nil }
            await poller.stop()
            return
        }
        logger.info(
            "Desired state is now fetched by long-poll",
            metadata: [
                "url": .string(url.absoluteString),
                "fullRefetchSeconds": .stringConvertible(
                    configuration.desiredStateFullRefetchInterval.components.seconds),
            ])
    }

    /// The control-plane path serving the desired-state long-poll. Under
    /// `/agent/` because that is the prefix Envoy routes with no timeout.
    static var desiredStatePollPath: String { "/agent/desired-state" }

    /// Handle an `error` envelope from the control plane.
    ///
    /// Previously these fell through to the `default` case and were logged as
    /// "unknown message type: error", discarding the real reason (e.g. an
    /// unrecognized agent identity). Now the reason is surfaced.
    ///
    /// If registration is still pending — we're waiting on `registrationContinuation`
    /// — the control plane has rejected this connection (it sends such errors with an
    /// empty `requestId` and closes the socket). Fail the registration with the real
    /// reason instead of letting it time out after 30s; the caller (initial start or
    /// the reconnect loop) then surfaces it and retries as appropriate.
    func handleErrorResponse(_ message: ErrorMessage) async {
        let detailSuffix = message.hasDetails ? " (\(message.details))" : ""

        if let continuation = takeRegistrationContinuation() {
            logger.error("Registration failed: \(message.error)\(detailSuffix)")
            // Only an explicit terminal code — a credential rejection, or a
            // protocol version the control plane refuses to drive — should
            // stop the reconnect loop; retrying either can never succeed
            // without operator action. Anything else, including envelopes
            // from control planes that predate the code field, is treated as
            // transient so the reconnect loop keeps backing off instead of
            // exiting.
            if message.code == ErrorMessage.ErrorCode.invalidToken
                || message.code == ErrorMessage.ErrorCode.unsupportedProtocolVersion
            {
                continuation.resume(throwing: AgentError.registrationRejected(message.error))
            } else {
                continuation.resume(throwing: AgentError.registrationFailed(message.error))
            }
            return
        }

        logger.error(
            "Control plane reported an error: \(message.error)\(detailSuffix)",
            metadata: [
                "strato.request.id": .string(message.requestID)
            ])
    }

    /// The networking capability to report at registration, reflecting the
    /// backend selected at startup rather than the platform: a Linux agent
    /// configured for user-mode networking cannot provide OVN/VM-to-VM
    /// networking, and the scheduler relies on this to enforce the
    /// inter-VM-networking placement constraint.
    func currentNetworkCapability() -> NetworkCapability? {
        switch (effectiveNetworkMode, networkServiceConnected) {
        case (.ovn, true):
            return .overlay
        case (.ovn, false):
            // OVN was selected but the OVN/OVS connection failed at startup:
            // report no networking capability rather than claiming VM-to-VM
            // support the backend cannot currently provide (and user-mode
            // would be a lie — the agent is not running SLIRP either).
            logger.warning("OVN network service not connected; reporting no overlay networking support")
            return nil
        case (.user, _):
            // User-mode (SLIRP) networking is built into QEMU and needs no
            // external service, so it is not gated on connection state.
            return .userMode
        }
    }

    func unregisterFromControlPlane() async throws {
        let message = AgentUnregisterMessage(agentId: effectiveAgentID)

        if let client = websocketClient {
            try await client.sendMessage(message)
        }
        logger.info("Unregistration message sent to control plane")
    }

    /// The hypervisor support to advertise in simulation mode: the mock
    /// backends this agent actually registered, reported as available and
    /// hardware-accelerated so the scheduler can place workloads whose behavior
    /// the mock faithfully simulates. Per-volume I/O limits are deliberately not
    /// advertised: the mock has no live domain, so hot-attached limits cannot be
    /// applied or observed consistently.
    ///
    /// Derived from `HypervisorType.knownCases`, exactly like the mock registration
    /// in `start()`, so the two cannot drift apart and a new backend is simulated
    /// the moment it has an enum case.
    static func simulatedHypervisorSupport() -> [HypervisorSupport] {
        HypervisorType.knownCases.map { type in
            HypervisorSupport(
                type: type,
                available: true,
                accelerated: true,
                supportsVsock: type == .qemu ? true : nil,
                // The mock has no framework bounds; host capacity still limits placement.
                minimumMemoryBytes: type == .appleVirtualization ? 1 << 20 : nil,
                maximumMemoryBytes: type == .appleVirtualization ? Int64.max : nil,
                cpuTypes: type == .qemu && CPUArchitecture.current == .x86_64
                    ? VMCPUType.PortableLevel.allCases.map(\.rawValue) : nil
            )
        }
    }
}
