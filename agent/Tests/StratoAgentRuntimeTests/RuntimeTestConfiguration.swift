import StratoShared
import StratoAgentCore
@testable import StratoAgentRuntime

func runtimeTestConfiguration(
    path: String, volumeStoragePath: String = FileSystemStorageBackend.defaultStoragePath,
    simulation: SimulationConfig? = nil, hypervisorType: HypervisorType = .qemu,
    hostMemoryReserveBytes: Int64 = 1024 * 1024 * 1024, installMode: AgentInstallMode = .detect(),
    qemuMemoryOverheadBytes: Int64 = Int64(AgentConfig.defaultQEMUMemoryOverheadMB) * 1024 * 1024
) -> AgentRuntimeConfiguration {
    AgentRuntimeConfiguration(
        networkMode: nil,
        ovnChassisConfig: OVNChassisConfig(),
        hostUplink: nil,
        ovnUplink: nil,
        resolverConfig: nil,
        ovnNorthbound: nil,
        ovnNorthboundTLS: nil,
        imageCachePath: nil,
        imageCacheMaxSizeBytes: nil,
        sandboxImageCachePath: nil,
        sandboxImageCacheMaxSizeBytes: nil,
        vmStoragePath: path,
        volumeStoragePath: volumeStoragePath,
        firmware: FirmwareOverrides(),
        firecrackerBinaryPath: "/usr/bin/firecracker",
        firecrackerSocketDir: "/tmp/firecracker",
        sandboxGuestImagePath: nil,
        sandboxJailerMode: .auto,
        sandboxJailerBinaryPath: "/usr/local/bin/jailer",
        sandboxJailerChrootDir: "/var/lib/strato/vms/jailer",
        sandboxJailerUidBase: AgentConfig.defaultSandboxJailerUidBase,
        legacySandboxJailerUidBase: AgentConfig.defaultSandboxJailerUidBase,
        sandboxWarmStart: true,
        sandboxSuspensionRestoreTimeoutSeconds: 1200,
        sandboxIdlePolicy: SandboxIdlePolicy.defaults,
        sandboxWarmCacheMaxSizeBytes: nil,
        hypervisorType: hypervisorType,
        hardwareAccelerationEnabled: true,
        qemuMemoryOverheadBytes: qemuMemoryOverheadBytes,
        hostMemoryReserveBytes: hostMemoryReserveBytes,
        simulation: simulation,
        installMode: installMode,
        spiffeConfig: nil,
        teardownGuard: TeardownGuard(),
        desiredStateFullRefetchInterval: DesiredStatePoller<ContinuousClock>.defaultFullRefetchInterval,
        metadataServiceEnabled: true,
        metadataHopLimit: 1)
}
