import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN
#endif

/// Moves a VM's logical switch ports to another chassis along with the running
/// guest (STR-13, ADR 0015).
///
/// Both hosts of a migration share one northbound database, and so one logical
/// port per NIC. OVN is told about the move in three steps, all of them on the
/// port's `options`:
///
/// 1. `requested-chassis=<source>,<target>` with `activation-strategy=rarp`,
///    before the target's interface exists. OVN programs the target completely
///    but keeps it silent until the guest announces itself there, which QEMU
///    does as it starts the guest.
/// 2. `requested-chassis=<target>` once the guest runs on the target, so the
///    source's stale interface can no longer claim the port.
/// 3. Neither option, once the migration is closed, leaving an ordinary port.
extension NetworkServiceLinux {
    #if os(Linux)
    func chassisName() async throws -> String { try await localChassisSystemID() }

    func overlayAddress() async throws -> String {
        let externalIDs = OVNChassisBootstrap.parseExternalIDs(
            try await run(
                "ovs-vsctl",
                ["--timeout=\(Self.ovsCommandTimeoutSeconds)", "get", "open_vswitch", ".", "external_ids"]))
        // OVN accepts several, and prefers the first unless told otherwise.
        guard let address = externalIDs["ovn-encap-ip"]?.split(separator: ",").first else {
            throw NetworkError.invalidConfiguration("the local OVS has no external_ids:ovn-encap-ip")
        }
        return address.trimmingCharacters(in: .whitespaces)
    }

    func beginPortHandoff(vmId: String, nicIndex: Int, from sourceChassis: String) async throws {
        let target = try await localChassisSystemID()
        let found = try await updatePortOptions(vmId: vmId, nicIndex: nicIndex) {
            LogicalPortHandoff.begin($0, from: sourceChassis, to: target)
        }
        guard found else {
            throw LiveMigrationError.notEligible(
                "the two hosts do not share an OVN northbound database: this one has no port for the VM's interface "
                    + "\(nicIndex)")
        }
    }

    func completePortHandoff(vmId: String, nicIndex: Int) async throws {
        let target = try await localChassisSystemID()
        try await updatePortOptions(vmId: vmId, nicIndex: nicIndex) {
            LogicalPortHandoff.complete($0, on: target)
        }
    }

    func clearPortHandoff(vmId: String, nicIndex: Int, as role: LiveMigrationRecord.Role) async throws {
        let chassis = try await localChassisSystemID()
        try await updatePortOptions(vmId: vmId, nicIndex: nicIndex) {
            LogicalPortHandoff.clear($0, for: chassis, as: role)
        }
    }

    func releaseLocalPort(vmId: String, nicIndex: Int) async throws {
        let tapInterface = tapInterfaceName(for: vmId, nicIndex: nicIndex)
        try await run(
            "ovs-vsctl",
            [
                "--timeout=\(Self.ovsCommandTimeoutSeconds)",
                "--if-exists", "del-port", Self.ovnIntegrationBridge, tapInterface,
            ])
        try await removeTAPInterface(tapInterface)
    }

    /// Edits the port's `options`, of which an update replaces the whole map.
    /// False when there is no such port.
    @discardableResult
    private func updatePortOptions(
        vmId: String, nicIndex: Int, _ edit: ([String: String]) -> [String: String]
    ) async throws -> Bool {
        guard isConnected, let ovnManager else {
            throw NetworkError.notConnected("Network service is not connected")
        }
        let name = Self.portName(workloadId: vmId, nicIndex: nicIndex, placement: .hostNamespace)
        guard let port = try await ovnManager.getLogicalSwitchPort(named: name), let uuid = port.uuid else {
            return false
        }
        let current = port.options ?? [:]
        let options = edit(current)
        guard options != current else { return true }
        try await ovnManager.updateLogicalSwitchPort(
            uuid: uuid, OVNLogicalSwitchPort(name: name, options: options, enabled: port.enabled))
        logger.info(
            "Updated a migrating port's chassis",
            metadata: [
                "portName": .string(name),
                "options": .string(options.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")),
            ])
        return true
    }
    #endif
}
