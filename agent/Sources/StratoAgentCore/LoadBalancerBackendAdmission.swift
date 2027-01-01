import StratoShared

/// Keeps a new backend away from connections until OVN has checked it.
///
/// OVN 26.03 sends connections to a backend from the moment it is in `vips`, and
/// stops when the first check has failed. It also checks only backends that are in
/// `vips`. So a new backend first goes on a port of the load balancer's address that
/// no listener uses, and OVN checks it there. Once OVN has a result, good or bad, the
/// backend joins the listeners, and from then on OVN itself goes by the result.
///
/// The load balancer's row names the waiting backends, so an agent that restarts
/// knows them too.
public struct LoadBalancerBackendAdmission: Sendable, Equatable {
    /// The load balancer's row in the northbound database, as far as it matters here.
    public struct Row: Sendable, Equatable {
        let vips: [String: String]
        let portMappings: [String: String]
        let waiting: Set<String>

        public init(vips: [String: String], portMappings: [String: String], waiting: String?) {
            self.vips = vips
            self.portMappings = portMappings
            self.waiting = Set((waiting ?? "").split(separator: ",").map(String.init))
        }

        /// Whether connections already reach this backend. That includes one whose
        /// load balancer had no health checks until now: taking it away until its
        /// first check would be an outage.
        func serves(_ backend: DesiredLoadBalancerBackend) -> Bool {
            guard !waiting.contains(backend.ipAddress),
                vips.values.contains(where: { endpoints in
                    endpoints.split(separator: ",").contains { $0.hasPrefix("\(backend.ipAddress):") }
                })
            else { return false }
            // Another VM can have taken over the address.
            guard let mapping = portMappings[backend.ipAddress] else { return true }
            return mapping.hasPrefix("\(OVNNaming.vmPortName(vmId: backend.vmID, nicIndex: Int(backend.nicIndex))):")
        }
    }

    /// The addresses of the backends that wait for their first result.
    public private(set) var waiting: Set<String>

    /// Nobody waits.
    public static let open = LoadBalancerBackendAdmission(waiting: [])

    private init(waiting: Set<String>) {
        self.waiting = waiting
    }

    /// Everything that `row` doesn't serve yet waits. Follow it with `admit`.
    public init(desired: DesiredLoadBalancer, row: Row?) {
        guard desired.healthCheck.enabled, !desired.listeners.values.isEmpty else {
            self = .open
            return
        }
        waiting = Set(
            desired.backends.values
                // OVN can't check a backend that isn't one of its ports.
                .filter { $0.hasVmID && $0.hasNicIndex && $0.hasHealthCheckSourceIp }
                .filter { row?.serves($0) != true }
                .map(\.ipAddress))
    }

    /// Lets in the backends for which OVN has a result on every port. Returns them.
    @discardableResult
    public mutating func admit(
        _ desired: DesiredLoadBalancer, checkedBy monitors: [LoadBalancerServiceMonitorObservation]
    ) -> Set<String> {
        let ports = Set(desired.listeners.values.map(\.backendPort))
        let checked = desired.backends.values.filter { backend in
            guard waiting.contains(backend.ipAddress) else { return false }
            let results = LoadBalancerBackendHealthMapper.monitors(monitors, of: backend, in: desired)
                .filter { $0.status?.isEmpty == false }
            return ports.isSubset(of: results.map { Int64($0.port) })
        }
        let admitted = Set(checked.map(\.ipAddress))
        waiting.subtract(admitted)
        return admitted
    }

    /// The row's note of who waits. Nil when nobody does.
    public var note: String? {
        waiting.isEmpty ? nil : waiting.sorted().joined(separator: ",")
    }

    /// What the load balancer's own address needs in `vips` for the waiting backends
    /// to be checked: one port for each port of theirs, from the top of the range.
    public func checkVIPs(for desired: DesiredLoadBalancer) -> [String: String] {
        guard !waiting.isEmpty else { return [:] }
        let used = Set(desired.listeners.values.map(\.port))
        // All backend ports count, so that a port keeps its place as backends leave.
        let backendPorts = Set(desired.listeners.values.map(\.backendPort)).sorted()
        let free = (1...65_535).reversed().lazy.map(Int64.init).filter { !used.contains($0) }
        return Dictionary(
            uniqueKeysWithValues: zip(free, backendPorts).map { port, backendPort in
                (
                    "\(desired.vip):\(port)",
                    waiting.sorted().map { "\($0):\(backendPort)" }.joined(separator: ",")
                )
            })
    }
}
