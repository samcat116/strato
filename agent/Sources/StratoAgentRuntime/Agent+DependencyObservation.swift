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

/// Owns ongoing observation of node-local service dependencies.
extension Agent {
    // MARK: - Node dependency observation (STR-237)

    func startDependencyObservation() async throws {
        let modules: [any NodeDependencyModule]
        if isSimulationMode {
            modules = [
                SimulatedNodeDependencyModule(
                    id: .spire, role: .identity, affectedCapabilities: [.workloadIdentity]),
                SimulatedNodeDependencyModule(
                    id: .libvirt, role: .compute, affectedCapabilities: [.qemuPlacement]),
                SimulatedNodeDependencyModule(
                    id: .ovnOvs, role: .networking,
                    affectedCapabilities: [.overlayNetworking, .sandboxNetworking, .networkResolver]),
            ]
        } else {
            let systemd = SystemdHostAdapter()
            let spireBinaries = [
                "/opt/spire/bin/spire-agent", "/usr/local/bin/spire-agent", "/usr/bin/spire-agent",
            ]
            guard let svidManager else {
                throw AgentError.spiffeConfigurationError(
                    "dependency observation started before the SVID manager")
            }
            var registry: [any NodeDependencyModule] = [
                SPIRENodeDependencyModule(
                    systemd: systemd,
                    source: configuration.spiffeConfig?.sourceType == "files" ? .files : .workloadAPI,
                    installMode: configuration.installMode,
                    version: {
                        await DependencyVersionProbe.version(candidates: spireBinaries, arguments: ["-version"])
                    },
                    runningVersion: {
                        await DependencyDaemonVersionProbe.systemdVersion(
                            unit: "spire-agent.service", candidates: spireBinaries, arguments: ["-version"])
                    },
                    svid: {
                        do {
                            return .ready(expiresAt: try await svidManager.getSVID().expiresAt)
                        } catch {
                            return .unavailable(
                                "SPIFFE identity source did not provide a usable X.509 SVID: \(error.localizedDescription)"
                            )
                        }
                    })
            ]

            #if os(Linux)
            registry.append(
                HostMemoryProfileDependencyModule(
                    observation: {
                        await Task.detached(priority: .utility) {
                            ResourceTelemetryProbe.live.memoryProfileObservation()
                        }.value
                    },
                    warnings: { [weak self] in
                        await self?.hostResourceTelemetry?.memoryWarnings.values ?? []
                    }))
            let libvirtVersionCache = NodeDependencyProbeCache<String>()
            registry.append(
                LibvirtNodeDependencyModule(
                    systemd: systemd,
                    installedVersion: {
                        await libvirtVersionCache.value(maxAge: 300) {
                            await DependencyVersionProbe.version(
                                candidates: ["/usr/bin/virsh", "/usr/local/bin/virsh"])
                        }
                    },
                    probe: { await LibvirtProbe.probe() }))

            let cephVersionCache = NodeDependencyProbeCache<String>()
            registry.append(
                CephClientNodeDependencyModule(
                    version: {
                        await cephVersionCache.value(maxAge: 300) {
                            await DependencyVersionProbe.version(
                                candidates: [CephRBDStorageBackend.defaultRBDPath],
                                arguments: ["--version"])
                        }
                    },
                    libvirt: { await LibvirtProbe.probe() },
                    qemuAttachmentsEnabled: configuration.hypervisorType == .qemu,
                    functional: {
                        let files = FileManager.default
                        guard files.isExecutableFile(atPath: CephRBDStorageBackend.defaultRBDPath) else {
                            return .unhealthy(
                                "Ceph RBD client is not executable",
                                code: .missingBinary)
                        }
                        return .healthy
                    }))
            registry.append(contentsOf: hostRuntimeDependencyModules())
            registry.append(startCephCluster(systemd: systemd))
            registry.append(alloyDependencyModule(systemd: systemd))
            #endif

            if effectiveNetworkMode == .ovn {
                let service = networkService
                registry.append(
                    OVNOVSNodeDependencyModule(
                        systemd: systemd,
                        ovsVersion: {
                            await DependencyVersionProbe.version(candidates: DependencyVersionProbe.ovsCandidates)
                        },
                        ovnVersion: {
                            await DependencyVersionProbe.version(candidates: DependencyVersionProbe.ovnCandidates)
                        },
                        ovsRunningVersion: { await DependencyDaemonVersionProbe.appctlVersion(.ovs) },
                        ovnRunningVersion: { await DependencyDaemonVersionProbe.appctlVersion(.ovn) },
                        centralVersion: { try? await service?.centralOVNVersion() },
                        functional: {
                            guard let service else {
                                return .unhealthy("OVN networking is configured but no network service exists")
                            }
                            return await service.inspectDependencyHealth()
                        }))
                #if os(Linux)
                registry.append(frrDependencyModule(systemd: systemd))
                registry.append(coreDNSDependencyModule())
                if let service {
                    registry.append(
                        TaygaDependencyModule(
                            status: { await service.translatorHealth() ?? .notNeeded },
                            version: {
                                await DependencyVersionProbe.version(
                                    candidates: [NAT64.binary], arguments: ["--help"])
                            }))
                }
                #endif
                if let service {
                    registry.append(SiteUplinkDependencyModule { await service.hostUplinkHealth() })
                }
            }
            modules = registry
        }

        let manager = try NodeDependencyManager(modules: modules, logger: logger)
        dependencyManager = manager
        // Registration carries this initial authoritative snapshot, avoiding a
        // placement window before the first heartbeat.
        await manager.refresh()
        await refreshUplinkFacts()
        loops.dependencyObservation.start { [weak self] in
            await self?.runDependencyObservationLoop()
        }
        loops.upstreamWatch.start { [weak self] in
            await self?.runUpstreamWatch()
        }
        // An image has nothing to set up, and a container can't see the host.
        if configuration.installMode == .supervisedBinary {
            loops.hostSetup.start { [weak self] in
                await self?.runHostSetupInspection()
            }
        }
    }

    #if os(Linux)
    func frrDependencyModule(systemd: any SystemdControlling) -> FRRDependencyModule {
        let host = FRRHost()
        return FRRDependencyModule(
            systemd: systemd,
            version: {
                await DependencyVersionProbe.version(candidates: DependencyVersionProbe.frrCandidates)
            },
            runningVersion: { await host.runningVersion() },
            expectation: { [weak self] in
                await self?.frrExpectation() ?? FRRDependencyModule.Expectation(isRequired: false)
            },
            sessions: { try await host.sessions() },
            vrrpGroups: { try await host.vrrpGroups() })
    }

    func frrExpectation() async -> FRRDependencyModule.Expectation {
        let links = configuration.hostUplink?.links ?? []
        var failure: String?
        if case .failed(let reason) = await frrConfigurator?.status { failure = reason }
        if let peeredHosts {
            return FRRDependencyModule.Expectation(
                isRequired: true, peers: peeredHosts, arePeersHosts: true, configurationFailure: failure)
        }
        return FRRDependencyModule.Expectation(
            // Only a BGP site uses these links, so they tell until the first sync.
            isRequired: isAtBGPSite ?? !links.isEmpty,
            peers: frrConfigurator == nil ? [] : links.map(\.peer),
            configurationFailure: failure)
    }

    func coreDNSDependencyModule() -> CoreDNSDependencyModule {
        let configured = configuration.resolverConfig?.corednsBinaryPath
        return CoreDNSDependencyModule(
            version: {
                guard let path = NetworkResolverDefaults.resolveBinaryPath(configured: configured) else {
                    return nil
                }
                return await DependencyVersionProbe.version(candidates: [path], arguments: ["-version"])
            },
            runningVersion: { [weak self] in await self?.resolverRunningVersion(configured: configured) },
            status: { [weak self] in await self?.resolverStatus() ?? .notNeeded })
    }

    private func resolverRunningVersion(configured: String?) async -> String? {
        guard let supervisor = resolverSupervisor,
            let pid = await supervisor.dependencyProcessID(),
            let path = NetworkResolverDefaults.resolveBinaryPath(configured: configured),
            let version = await DependencyDaemonVersionProbe.processVersion(
                pid: pid, candidates: [path], arguments: ["-version"]),
            await supervisor.dependencyProcessID() == pid
        else { return nil }
        return version
    }

    func resolverStatus() async -> CoreDNSDependencyModule.Status {
        guard configuration.resolverConfig?.enabled ?? true else { return .notNeeded }
        guard
            NetworkResolverDefaults.resolveBinaryPath(configured: configuration.resolverConfig?.corednsBinaryPath)
                != nil
        else { return .missing }
        guard let resolverSupervisor else { return .unusable }
        return await resolverSupervisor.dependencyStatus()
    }

    func alloyDependencyModule(systemd: any SystemdControlling) -> AlloyDependencyModule {
        return AlloyDependencyModule(
            systemd: systemd,
            isOldServiceOurs: {
                let path = "/etc/systemd/system/\(AlloyDependencyModule.oldService)"
                guard let unitFile = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
                return AlloyDependencyModule.isOurs(unitFile: unitFile)
            },
            version: { service in
                await DependencyVersionProbe.version(
                    candidates: [
                        service == AlloyDependencyModule.service
                            ? "/usr/local/lib/strato/alloy" : "/usr/local/bin/alloy"
                    ])
            },
            runningVersion: { service in
                await DependencyDaemonVersionProbe.systemdVersion(
                    unit: service,
                    candidates: [
                        service == AlloyDependencyModule.service
                            ? "/usr/local/lib/strato/alloy" : "/usr/local/bin/alloy"
                    ], arguments: ["--version"])
            })
    }

    /// Storage and runtime prerequisites the startup preflight checks once,
    /// re-checked on every observation pass (STR-343).
    ///
    /// Each module withdraws only the placement it affects. Firecracker and
    /// the sandbox guest image are observed only where the agent built the
    /// runtime that needs them, so a QEMU-only host never reports them.
    func hostRuntimeDependencyModules() -> [any NodeDependencyModule] {
        var modules: [any NodeDependencyModule] = [
            HostStorageDependencyModule(locations: [
                HostStorageLocation(path: configuration.vmStoragePath, configKey: "vm_storage_dir"),
                HostStorageLocation(path: configuration.volumeStoragePath, configKey: "volume_storage_dir"),
                HostStorageLocation(
                    path: configuration.imageCachePath ?? ImageCacheService.defaultCachePath,
                    configKey: "image_cache_dir"),
            ]),
            QemuImgDependencyModule(path: FileSystemStorageBackend.defaultQemuImgPath),
        ]
        if hypervisorServices[.firecracker] != nil || sandboxRuntime != nil {
            let versionCache = NodeDependencyProbeCache<String>()
            let binaryPath = configuration.firecrackerBinaryPath
            modules.append(
                FirecrackerDependencyModule(
                    binaryPath: binaryPath,
                    socketDirectory: configuration.firecrackerSocketDir,
                    version: {
                        await versionCache.value(maxAge: 300) {
                            await HypervisorProbe.firecrackerVersion(binaryPath: binaryPath)
                        }
                    }))
        }
        if sandboxRuntime != nil, let guestImagePath = configuration.sandboxGuestImagePath {
            modules.append(SandboxGuestImageDependencyModule(path: guestImagePath))
        }
        return modules
    }
    #endif

    func runDependencyObservationLoop() async {
        while !Task.isCancelled, !shutdownRequested {
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            guard !shutdownRequested, let dependencyManager else { return }
            // Delivery 1 is observation-only. Even a future module accidentally
            // registered as repair-capable receives no lifecycle authority here.
            await refreshUplinkFacts()
            await dependencyManager.refresh()
            await refreshNetworkPorts()
        }
    }

    /// A host can lose its BGP sessions or its NAT64 translator and keep its tunnels,
    /// and then only the control plane can move its gateways. This doesn't wait for
    /// the next round.
    func runUpstreamWatch() async {
        while !Task.isCancelled, !shutdownRequested {
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard let networkService else { continue }
            if isAtBGPSite == true, uplinkReady == true, await networkService.uplinkReady() == false {
                await setUplinkReady(false)
            }
            if nat64Ready == true, await networkService.translatorReady() == false {
                await setNAT64Ready(false)
            }
        }
    }

    private func setUplinkReady(_ ready: Bool?) async {
        let before = uplinkReady
        uplinkReady = ready
        await reportChange(of: "uplink", from: before, to: ready)
    }

    private func setNAT64Ready(_ ready: Bool?) async {
        let before = nat64Ready
        nat64Ready = ready
        await reportChange(of: "NAT64 translator", from: before, to: ready)
    }

    /// The control plane chooses gateways by this, so it doesn't wait for the next
    /// heartbeat. Hosts that recover together would otherwise report one by one.
    private func reportChange(of part: String, from before: Bool?, to now: Bool?) async {
        guard let now, now != before, !shutdownRequested else { return }
        if now {
            logger.info("This host has a working \(part); telling the control plane")
        } else if before == true {
            logger.warning("This host has no working \(part) anymore; telling the control plane")
        }
        await sendHeartbeat()
    }

    /// Every few minutes, because only operators and updates change a host's
    /// setup, and each look starts a dozen programs.
    func runHostSetupInspection() async {
        while !Task.isCancelled, !shutdownRequested {
            hostSetup = await inspectHostSetup()
            // Its turn may have come before the first look was done.
            startHostSetupTurn()
            do {
                try await Task.sleep(for: .seconds(600))
            } catch {
                return
            }
        }
    }

    /// What the control plane needs to know to make this host a gateway (STR-438)
    /// or a peer of the site's other hosts (STR-447).
    private func refreshUplinkFacts() async {
        guard effectiveNetworkMode == .ovn, let networkService else { return }
        // Kept when it can't be read: the host doesn't lose its name in OVN.
        if let name = try? await networkService.chassisName() { chassisName = name }
        networkDatabaseSite = await networkService.networkDatabaseSite()
        if let addresses = await networkService.hostAddresses() {
            // Sorted, or the same addresses could look like a change.
            hostAddresses = Set(addresses.map(\.cidr)).sorted()
        }
        // One at a time, or the watch could find a loss that this then takes back.
        await setUplinkReady(networkService.uplinkReady())
        await setNAT64Ready(networkService.translatorReady())
    }

    private func refreshNetworkPorts() async {
        let use = effectiveNetworkMode == .ovn ? await networkService?.hostNetworkUse() : nil
        let probe = networkPortProbe
        // The reads are synchronous, and a driver can take its time to answer.
        let (ports, next) = await Task.detached(priority: .utility) {
            var probe = probe
            return (probe.sample(use: use), probe)
        }.value
        networkPortProbe = next
        if let ports { networkPorts = ports }
    }
}
