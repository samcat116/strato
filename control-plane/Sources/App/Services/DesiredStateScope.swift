import Fluent
import Foundation
import SQLKit

/// The hosts whose desired state a change may have altered, so that a change
/// wakes those and not the whole fleet.
///
/// Each woken host has its full state built again. A scope may name hosts that
/// turn out to be unaffected. One that leaves out an affected host delays the
/// change there until the host's next poll, up to 45 seconds later, just as a
/// lost doorbell does. `DesiredStateScopeTests` compares every host's state
/// before and after each kind of change to catch that.
enum DesiredStateScope: Sendable {
    /// What only a site's network controller writes for these networks: ACLs,
    /// load balancers, floating IPs.
    case networkControllers(ofNetworks: [UUID])

    /// Security group rules, which the network controllers of all sites with a
    /// workload of the project write.
    case securityGroups(ofProject: UUID)

    /// The security groups of one network interface. Besides those controllers,
    /// the workload's host is told them, and the host that its VM is moving to.
    case securityGroupMembership(ofInterface: UUID, inProject: UUID)

    /// Settings that also reach the workloads on these networks.
    case networks([UUID])

    /// The contents of these DNS zones, and of all zones that these networks are
    /// attached to. Every host with a workload on a network of a zone answers
    /// for the whole zone.
    case names(zones: [UUID], networks: [UUID])

    /// What every host of these sites is told.
    case sites([UUID])

    /// Nothing that any host is sent. The outside DNS exporter still looks again.
    case noHost

    func agentKeys(on db: any Database) async throws -> [String] {
        let agents: SQLQueryString
        switch self {
        case .networkControllers(ofNetworks: let networkIDs):
            agents = Self.controllers(ofNetworks: "ANY(\(bind: networkIDs))")
        case .securityGroups(ofProject: let projectID):
            agents = Self.controllers(ofProject: projectID)
        case .securityGroupMembership(ofInterface: let interfaceID, inProject: let projectID):
            agents = """
                \(Self.controllers(ofProject: projectID)) OR \(Self.hosts(ofInterfaces: "n.id = \(bind: interfaceID)"))
                """
        case .networks(let networkIDs):
            agents = Self.consumers(ofNetworks: "ANY(\(bind: networkIDs))")
        case .names(let zoneIDs, let networkIDs):
            agents = Self.consumers(
                ofNetworks: """
                    ANY(ARRAY(
                        SELECT logical_network_id FROM dns_zone_networks
                        WHERE zone_id = ANY(\(bind: zoneIDs)) OR zone_id IN (
                            SELECT zone_id FROM dns_zone_networks WHERE logical_network_id = ANY(\(bind: networkIDs)))
                        UNION SELECT unnest(\(bind: networkIDs))))
                    """)
        case .sites(let siteIDs):
            // A host that moved away still has its old site's OVN database, and
            // takes it over once that site is empty.
            agents = "a.site_id = ANY(\(bind: siteIDs)) OR a.network_database_site_id = ANY(\(bind: siteIDs))"
        case .noHost:
            return []
        }
        struct Row: Decodable {
            let trust_domain: String
            let name: String
        }
        return try await db.requireSQL().raw("SELECT a.trust_domain, a.name FROM agents a WHERE \(agents)")
            .all(decoding: Row.self)
            .map { AgentIdentity(trustDomain: $0.trust_domain, name: $0.name).key }
    }

    private static func controllers(ofNetworks networks: SQLQueryString) -> SQLQueryString {
        """
        a.id IN (SELECT s.network_controller_agent_id FROM sites s JOIN logical_networks l ON l.site_id = s.id
            WHERE l.id = \(networks))
        """
    }

    private static func controllers(ofProject projectID: UUID) -> SQLQueryString {
        """
        a.id IN (SELECT s.network_controller_agent_id FROM sites s JOIN agents host ON host.site_id = s.id
            WHERE upper(host.id::text) IN (
                SELECT upper(hypervisor_id) FROM vms WHERE project_id = \(bind: projectID)
                UNION SELECT upper(hypervisor_id) FROM sandboxes WHERE project_id = \(bind: projectID)))
        """
    }

    /// The network controllers and the hosts of every workload on the networks.
    private static func consumers(ofNetworks networks: SQLQueryString) -> SQLQueryString {
        "\(controllers(ofNetworks: networks)) OR \(hosts(ofInterfaces: "n.logical_network_id = \(networks)"))"
    }

    /// The hosts of the VMs and sandboxes with these network interfaces (`n`),
    /// and the hosts that such a VM is moving to.
    private static func hosts(ofInterfaces interfaces: SQLQueryString) -> SQLQueryString {
        """
        upper(a.id::text) IN (
            SELECT upper(v.hypervisor_id) FROM vm_network_interfaces n JOIN vms v ON v.id = n.vm_id
            WHERE \(interfaces)
            UNION SELECT upper(b.hypervisor_id) FROM sandbox_network_interfaces n JOIN sandboxes b ON b.id = n.sandbox_id
            WHERE \(interfaces)
            UNION SELECT upper(m.target_agent_id::text) FROM vm_migrations m
            JOIN vm_network_interfaces n ON n.vm_id = m.vm_id
            WHERE m.finished_at IS NULL AND \(interfaces))
        """
    }
}
