import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
/// Owns this host's part in the Ceph cluster that Strato runs at its site.
extension Agent {
    // MARK: - Managed Ceph cluster (STR-157)

    /// Creates the reconciler, and the module that reports whether this host
    /// can run Ceph's daemons at all.
    func startCephCluster(systemd: any SystemdControlling) -> CephClusterDependencyModule {
        let prerequisites = CephHostPrerequisites(systemd: systemd, installMode: configuration.installMode)
        cephCluster = CephClusterReconciler(
            host: CephClusterHost(
                prerequisites: prerequisites,
                tunnelAddress: { [weak self] in await self?.tunnelAddress() }),
            logger: logger,
            onChange: { [weak self] in await self?.sendObservedStateReport() })
        cephObserver = CephObserver(logger: logger)
        let version = NodeDependencyProbeCache<String?>()
        return CephClusterDependencyModule(
            version: {
                await version.value(maxAge: 300) {
                    await DependencyVersionProbe.version(
                        candidates: [CephHostPrerequisites.cephadm], arguments: ["version"])
                }
            },
            problems: { await prerequisites.problems() },
            isNeeded: { [weak self] in await self?.cephCluster?.isNeeded ?? false })
    }

    private func tunnelAddress() async -> String? {
        guard effectiveNetworkMode == .ovn else { return nil }
        return try? await networkService?.overlayAddress()
    }
}
#endif
