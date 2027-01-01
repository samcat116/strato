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

/// One Southbound read for the entire controller per tick, shared with admission.
/// The next pass drains the writer before changing topology or replacing rows.
extension NetworkServiceLinux {
    func invalidateBackendWatch() {
        backendWatchRevision &+= 1
        backendWatchTask?.cancel()
    }

    func stopBackendWatch() async {
        invalidateBackendWatch()
        await backendWatchTask?.value
        backendWatchTask = nil
        loadBalancersWithWaitingBackends = [:]
        checkedLoadBalancers = [:]
    }

    func onBackendHealthChange(_ handler: (@Sendable (Set<String>) async -> Void)?) {
        backendHealthChanged = handler
    }

    func changedBackendHealth(since previous: [ObservedLoadBalancerState]) -> Set<String> {
        let prior = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        var changed = Set<String>()
        for state in lastObservedLoadBalancers ?? [] {
            guard let id = UUID(uuidString: state.id), checkedLoadBalancers[id] != nil else { continue }
            let old = prior[state.id]
            if old?.observedGeneration != state.observedGeneration
                || old?.backends.values.map(\.healthStatus) != state.backends.values.map(\.healthStatus)
            {
                changed.insert(state.id)
            }
        }
        return changed
    }

    #if os(Linux)
    func startBackendWatch() {
        let active = Set((lastObservedLoadBalancers ?? []).filter { $0.status == .active }.map(\.id))
        checkedLoadBalancers = checkedLoadBalancers.filter { active.contains($0.value.id) }
        loadBalancersWithWaitingBackends = loadBalancersWithWaitingBackends.filter {
            checkedLoadBalancers[$0.key] != nil
        }
        guard !checkedLoadBalancers.isEmpty else { return }
        let revision = backendWatchRevision
        backendWatchTask = Task { [weak self] in
            var failure: String?
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    guard let self, await self.watchIsCurrent(revision) else { return }
                    try await self.pollBackendHealth(revision) { try await self.serviceMonitors() }
                    failure = nil
                } catch {
                    guard !Task.isCancelled, failure != error.localizedDescription else { continue }
                    failure = error.localizedDescription
                    self?.logger.warning(
                        "Could not refresh load balancer health; retrying",
                        metadata: ["error": .string(error.localizedDescription)])
                }
            }
        }
    }

    private func watchIsCurrent(_ revision: UInt64) -> Bool {
        revision == backendWatchRevision && isConnected && topologyAuthority && !Task.isCancelled
    }

    func pollBackendHealth(
        _ revision: UInt64,
        deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(4)),
        read: @Sendable () async throws -> [LoadBalancerServiceMonitorObservation]
    ) async throws {
        guard watchIsCurrent(revision) else { return }
        // Expire the old evidence even when a read stalls. Never use a late
        // response for admission or let it undo the expiry.
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            try Task.checkCancellation()
            await publishBackendHealth(nil, revision: revision)
        }
        defer { expiry.cancel() }
        let monitors: [LoadBalancerServiceMonitorObservation]
        do {
            monitors = try await read()
        } catch {
            await publishBackendHealth(nil, revision: revision)
            throw error
        }
        guard watchIsCurrent(revision) else { return }
        if ContinuousClock.now < deadline {
            do {
                _ = try await admitBackends(checkedBy: monitors, deadline: deadline)
            } catch {
                // A failed Northbound write must not hide an outage on a
                // different load balancer. Health reflects OVN's probe verdict.
                await publishBackendHealth(ContinuousClock.now < deadline ? monitors : nil, revision: revision)
                throw error
            }
        }
        expiry.cancel()
        await publishBackendHealth(ContinuousClock.now < deadline ? monitors : nil, revision: revision)
    }

    private func publishBackendHealth(
        _ monitors: [LoadBalancerServiceMonitorObservation]?, revision: UInt64
    ) async {
        guard watchIsCurrent(revision), var observations = lastObservedLoadBalancers else { return }
        let changed = LoadBalancerBackendHealthMapper.refresh(
            &observations, watching: checkedLoadBalancers, monitors: monitors, observedAt: Date())
        lastObservedLoadBalancers = observations
        if !changed.isEmpty { await backendHealthChanged?(changed) }
    }

    func admitBackends(
        checkedBy monitors: [LoadBalancerServiceMonitorObservation], deadline: ContinuousClock.Instant? = nil
    ) async throws -> Bool {
        for (id, watched) in loadBalancersWithWaitingBackends {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { break }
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
