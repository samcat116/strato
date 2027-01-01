import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN
#endif

/// A load balancer as the last pass wrote it, with backends that OVN hasn't checked yet.
struct WatchedLoadBalancer: Sendable {
    let desired: DesiredLoadBalancer
    let outsideAddresses: [String]
    let networkID: UUID
    let rowUUID: String
    var admission: LoadBalancerBackendAdmission
}

/// Lets new backends in soon after their first health check (see
/// `LoadBalancerBackendAdmission`). Passes are up to a minute apart, so a pass alone
/// would be late.
///
/// It runs only between two passes over the load balancers. The pass stops it first
/// and waits for it, so the two never write the same row.
extension NetworkServiceLinux {
    func stopBackendWatch() async {
        backendWatchTask?.cancel()
        await backendWatchTask?.value
        backendWatchTask = nil
        loadBalancersWithWaitingBackends = [:]
    }

    #if os(Linux)
    func startBackendWatch() {
        guard !loadBalancersWithWaitingBackends.isEmpty else { return }
        backendWatchTask = Task { [weak self] in
            let start = ContinuousClock.now
            var failure: String?
            while !Task.isCancelled {
                // A backend whose VM is stopped has no result until the VM starts.
                let isRecent = ContinuousClock.now - start < .seconds(30)
                try? await Task.sleep(for: .seconds(isRecent ? 1 : 5))
                guard !Task.isCancelled, let self else { return }
                do {
                    guard try await self.admitCheckedBackends() else { return }
                    failure = nil
                } catch {
                    guard !Task.isCancelled, failure != error.localizedDescription else { continue }
                    failure = error.localizedDescription
                    self.logger.warning(
                        "Could not look for health checks of new load balancer backends; retrying",
                        metadata: ["error": .string(error.localizedDescription)])
                }
            }
        }
    }

    /// Returns whether backends still wait.
    func admitCheckedBackends() async throws -> Bool {
        guard isConnected, topologyAuthority else { return false }
        return try await admitBackends(checkedBy: try await serviceMonitors())
    }

    func admitBackends(checkedBy monitors: [LoadBalancerServiceMonitorObservation]) async throws -> Bool {
        for (id, watched) in loadBalancersWithWaitingBackends {
            var next = watched
            let admitted = next.admission.admit(watched.desired, checkedBy: monitors)
            guard !admitted.isEmpty, let ovnManager else { continue }
            // Whether this is still the site's network controller is up to the database.
            try await withTopologyFence(topologyEpoch) {
                try await writeLoadBalancer(next, over: nil, manager: ovnManager)
            }
            loadBalancersWithWaitingBackends[id] = next.admission.waiting.isEmpty ? nil : next
            logger.info(
                "New load balancer backends had their first health check",
                metadata: [
                    "loadBalancerId": .string(id.uuidString),
                    "backends": .string(admitted.sorted().joined(separator: ", ")),
                ])
        }
        return !loadBalancersWithWaitingBackends.isEmpty
    }

    /// Which backends have to wait, going by the load balancer's current row.
    func backendAdmission(
        for desired: DesiredLoadBalancer, current: OVNLoadBalancer?
    ) async -> LoadBalancerBackendAdmission {
        var admission = LoadBalancerBackendAdmission(
            desired: desired,
            row: current.map {
                .init(
                    vips: $0.vips, portMappings: $0.ip_port_mappings ?? [:],
                    waiting: $0.external_ids?[Self.waitingBackendsKey])
            })
        guard !admission.waiting.isEmpty else { return admission }
        do {
            admission.admit(desired, checkedBy: try await serviceMonitors())
        } catch {
            // They go on waiting. The report of their health has the reason too.
            logger.warning(
                "Could not read health checks; new load balancer backends wait",
                metadata: ["loadBalancerId": .string(desired.id), "error": .string(error.localizedDescription)])
        }
        return admission
    }
    #endif
}
