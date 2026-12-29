import Fluent
import Foundation
import SQLKit
import Vapor

/// The roles service accounts, VMs and sandboxes hold (#2001).
///
/// Most of the API used to refuse machines whatever their role said, so an
/// `editor` machine could read and little else. Now the role decides, and the
/// roles they already hold start to count in full.
enum MachineAccessAudit {
    /// What a machine could already do in full before that change. Actions
    /// that worked on some routes and not on others are left out, so they
    /// show up as new.
    static let alreadyAllowed: Set<String> = [
        "vm:read", "vm:configureGuest", "sandbox:read", "operation:read",
        "image:download",
        "agent:read", "agent:renewCredentials", "agent:updateArtifact", "site:read",
        "registrycredential:read", "registrycredential:manage",
        "scim:read", "ssf:read", "webhook:read",
        "serviceaccount:list", "serviceaccount:read", "serviceaccount:create", "serviceaccount:update",
        "serviceaccount:delete",
        "iam:grantExternal",
    ]

    /// The actions that give a shell or a command as root in a guest.
    static let commandActions: Set<String> = ["vm:exec", "vm:runCommand", "sandbox:exec"]

    struct Finding: Sendable, Equatable {
        let machine: IAMPrincipal
        let roleName: String
        let node: IAMNode
        /// What the role allows here that the machine could not do, sorted.
        let newActions: [String]

        var runsCommands: Bool { newActions.contains(where: commandActions.contains) }
    }

    /// Every active role a machine holds, whether or not it allows more now.
    static func findings(on db: any Database) async throws -> [Finding] {
        let bindings = try await RoleBinding.query(on: db)
            .filter(\.$principalType ~~ [IAMPrincipalType.serviceAccount.rawValue, IAMPrincipalType.workload.rawValue])
            .active()
            .join(AccessPolicy.self, on: \RoleBinding.$policyID == \AccessPolicy.$id, method: .left)
            .sort(\.$id)
            .all()
        let roles = Dictionary(
            uniqueKeysWithValues: try await IAMRoleDefinition.query(on: db)
                .filter(\.$id ~~ Array(Set(bindings.map(\.roleID)))).all()
                .map { (try $0.requireID(), $0) })
        return try bindings.compactMap { binding in
            let name: String
            let actions: Set<String>
            if let role = roles[binding.roleID] {
                (name, actions) = (role.name, Set(role.actions))
            } else if binding.policyID != nil {
                let policy = try binding.joined(AccessPolicy.self)
                name = policy.name
                actions = Set(policy.permissions.flatMap { PolicyPermission($0).actions })
            } else {
                return nil
            }
            guard let type = IAMPrincipalType(rawValue: binding.principalType),
                let nodeType = IAMNodeType(rawValue: binding.nodeType)
            else { return nil }
            return Finding(
                machine: IAMPrincipal(type: type, id: binding.principalID),
                roleName: name,
                node: IAMNode(type: nodeType, id: binding.nodeID),
                newActions: actions.subtracting(alreadyAllowed).sorted())
        }
    }
}

/// `App machine-access` lists what service accounts, VMs and sandboxes may do
/// now that their roles count on the whole API (#2001). It changes nothing.
struct MachineAccessCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String {
        "List every role a service account, VM or sandbox holds, and what it newly allows since machines may use the "
            + "whole API."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        let console = context.console
        let findings = try await MachineAccessAudit.findings(on: app.db)
        let names = try await MachinePrincipalNames.names(of: findings.map(\.machine), on: app.db)
        let places = try await IAMNodeNames.names(of: findings.map(\.node), on: app.db)

        // The ones that can get a shell come first.
        let rows = findings.map { finding in
            [
                finding.runsCommands ? "RUNS COMMANDS" : "-",
                finding.machine.type.rawValue,
                names[finding.machine] ?? "-",
                finding.machine.id.uuidString,
                "role=\(finding.roleName)",
                "on=\(finding.node.type.rawValue) \(places[finding.node] ?? finding.node.id.uuidString)",
                finding.newActions.isEmpty ? "nothing new" : "new: \(finding.newActions.joined(separator: ","))",
            ].joined(separator: "\t")
        }
        for row in rows.sorted(by: { ($0.hasPrefix("-") ? 1 : 0, $0) < ($1.hasPrefix("-") ? 1 : 0, $1) }) {
            console.print(row)
        }

        console.print(
            findings.isEmpty
                ? "No service account, VM or sandbox holds a role."
                : "\(findings.count) role(s) held by \(Set(findings.map(\.machine)).count) machine(s), "
                    + "\(findings.count { $0.runsCommands }) of them allowing commands in VMs or sandboxes.")

        // A custom policy says in its own text who it applies to, so whether
        // it reaches a machine is for the reader to decide.
        let policies = try await IAMPolicy.query(on: app.db)
            .filter(\.$enabled == true)
            .filter(\.$effect == IAMPolicyEffect.permit.rawValue)
            .sort(\.$name)
            .all()
        if !policies.isEmpty {
            console.print(
                "Custom policies can allow machines too. Check who these apply to: "
                    + policies.map(\.name).joined(separator: ", "))
        }
    }
}
