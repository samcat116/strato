import Crypto
import Foundation

/// One existing `Gateway_Chassis` row referenced by a router's external port,
/// reduced to what the reconcile decision needs. SwiftOVN's row types are
/// Linux-only, so the actuator maps them into this shape and the decision
/// logic stays testable everywhere.
public struct GatewayChassisBinding: Equatable, Sendable {
    public let uuid: String
    /// Whether the row carries the Strato ownership marker.
    public let managed: Bool
    public let target: GatewayChassisTarget

    public init(uuid: String, managed: Bool, target: GatewayChassisTarget) {
        self.uuid = uuid
        self.managed = managed
        self.target = target
    }
}

/// A host that a router's external port is bound to, or should be.
public struct GatewayChassisTarget: Equatable, Sendable {
    /// The southbound `Chassis` name (the OVS `system-id`).
    public let chassisName: String
    /// OVN uses the reachable host with the highest one.
    public let priority: Int
    /// Whether it comes from the site's gateway hosts, rather than from this
    /// host's own `[ovn_uplink]`.
    public let isFromSite: Bool

    public init(chassisName: String, priority: Int, isFromSite: Bool) {
        self.chassisName = chassisName
        self.priority = priority
        self.isFromSite = isFromSite
    }
}

/// Decides which hosts carry the outbound traffic of a project's router, and in
/// which order (STR-438).
///
/// OVN only programs centralized SNAT on the chassis holding the router's
/// distributed gateway port, and that requires a `Gateway_Chassis` row on the
/// external port (issue #372). With three rows OVN moves the port by itself when
/// the host that holds it stops answering. With two hosts it can't, so the port
/// gets one row, and `GatewayHostWatch` says when to change it.
public enum GatewayChassisPlan {
    /// OVN covers the loss of one of them. The last one left doesn't take over.
    public static let maxHosts = 3

    /// The hosts for one router, first choice first.
    ///
    /// Every router ranks the hosts in an order of its own, from a hash of both
    /// names. That spreads the first choices, and a host that comes or goes moves
    /// only the routers it is, or was, the first choice of.
    ///
    /// The network controller's host comes last. OVN's databases run there, and a
    /// host that has lost its connection to them can't take a gateway over. A
    /// normal reboot of that host would cut its projects off until it is back.
    ///
    /// - Parameter routerKey: Nil for a router without an uplink address of its
    ///   own. Such routers share one address and MAC address, so they all have to
    ///   be on one host.
    public static func order(routerKey: String?, hosts: Set<String>, networkController: String) -> [String] {
        let ranked = hosts.subtracting([networkController])
            .map { host in (host, Array(SHA256.hash(data: Data("\(routerKey ?? "")/\(host)".utf8)))) }
            .sorted { $0.1.lexicographicallyPrecedes($1.1) }
            .map(\.0)
        return Array((ranked + hosts.intersection([networkController])).prefix(maxHosts))
    }

    /// The bindings that the router's port should have. Nil leaves what it has.
    ///
    /// - Parameters:
    ///   - siteHosts: The site's usable gateway hosts. Nil at a site without
    ///     uplink settings, where only the network controller's host is known to
    ///     have an uplink.
    ///   - current: The host that is the router's gateway now, if it is known.
    ///   - unreachable: The hosts that don't answer. Only matters with two hosts.
    public static func targets(
        routerKey: String?, siteHosts: Set<String>?, networkController: String, existing: [GatewayChassisBinding],
        current: String? = nil, unreachable: Set<String> = []
    ) -> [GatewayChassisTarget]? {
        guard let siteHosts, !siteHosts.isEmpty else {
            // With settings but no usable host, moving the gateway can't help.
            if siteHosts != nil, !existing.isEmpty { return nil }
            return [.init(chassisName: networkController, priority: 1, isFromSite: false)]
        }
        var order = order(routerKey: routerKey, hosts: siteHosts, networkController: networkController)
        if needsWatch(siteHosts) {
            let bound = existing.filter { order.contains($0.target.chassisName) }
                .max { $0.target.priority < $1.target.priority }?.target.chassisName
            // The watch moves it from there if need be.
            let host =
                current.flatMap { order.contains($0) ? $0 : nil } ?? bound
                ?? order.first { !unreachable.contains($0) } ?? order[0]
            order = [host]
        }
        return order.enumerated().map { rank, host in
            // From the top, so that losing the last host changes no other row.
            .init(chassisName: host, priority: maxHosts - rank, isFromSite: true)
        }
    }

    /// Whether these gateway hosts need Strato to fail over between them.
    public static func needsWatch(_ siteHosts: Set<String>?) -> Bool { siteHosts?.count == 2 }

    public enum Step: Equatable, Sendable {
        case delete(uuid: String)
        case update(uuid: String, GatewayChassisTarget)
        case create(GatewayChassisTarget)
    }

    /// The writes that lead from `existing` to `targets`.
    ///
    /// Rows that Strato didn't create belong to the operator. They are never
    /// changed, and a host that has one gets no second row.
    ///
    /// Each step is a transaction of its own, and OVN acts on every one. The new
    /// gateway therefore gets its priority first, and the old one goes last. In
    /// between no third host has the highest priority, so the gateway moves at
    /// most once.
    public static func steps(targets: [GatewayChassisTarget], existing: [GatewayChassisBinding]) -> [Step] {
        if targets.count == 1, existing.count == 1, existing[0].managed {
            // One step, so that OVN never has two hosts to choose from. It would
            // take neither if they don't reach each other.
            return existing[0].target == targets[0] ? [] : [.update(uuid: existing[0].uuid, targets[0])]
        }
        let operators = Set(existing.filter { !$0.managed }.map(\.target.chassisName))
        var rows: [String: GatewayChassisBinding] = [:]
        var stale: [Step] = []
        for binding in existing.sorted(by: { $0.target.priority < $1.target.priority }) where binding.managed {
            let name = binding.target.chassisName
            if rows[name] == nil, targets.contains(where: { $0.chassisName == name }), !operators.contains(name) {
                rows[name] = binding
            } else {
                stale.append(.delete(uuid: binding.uuid))
            }
        }
        let writes = targets.filter { !operators.contains($0.chassisName) }
            .sorted { $0.priority > $1.priority }
            .compactMap { target -> Step? in
                guard let row = rows[target.chassisName] else { return .create(target) }
                return row.target == target ? nil : .update(uuid: row.uuid, target)
            }
        return writes + stale
    }

    /// Whether a chassis other than `localChassis` is a gateway for the port on
    /// its own account, so traffic can leave through that host whatever this one
    /// is configured with. The site's gateway hosts don't count: this is asked
    /// when the site has no uplink settings anymore.
    public static func isServedElsewhere(localChassis: String, existing: [GatewayChassisBinding]) -> Bool {
        existing.contains { $0.target.chassisName != localChassis && !$0.target.isFromSite }
    }
}
