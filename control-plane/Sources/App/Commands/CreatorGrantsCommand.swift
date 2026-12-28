import Fluent
import Foundation
import SQLKit
import Vapor

/// The `admin` grants older releases gave whoever created a resource inside a
/// project (STR-582).
///
/// Creating a VM, a volume or a network used to write its creator a permanent
/// binding on that one resource. It outlived the project role that allowed the
/// create, so removing somebody from a project left them in charge of
/// everything they had made there. Creates write nothing now; this finds what
/// is left, works out who relies on it, and removes it when asked.
///
/// No endpoint has ever written a role on a single resource, so every direct
/// `admin` binding a user holds on one came from creating it. Projects and
/// organizations are left alone: their creator is meant to be an admin.
enum CreatorGrantAudit {
    /// The types whose create wrote a grant.
    static let nodeTypes: [IAMNodeType] = [
        .virtualMachine, .vmSnapshot, .sandbox, .sandboxSnapshot, .volume, .volumeSnapshot, .image,
        .network, .floatingIP, .loadBalancer, .securityGroup, .dnsZone, .serviceAccount,
    ]

    /// Somebody who can do less once their creator grant on `node` is gone.
    struct Finding: Sendable, Equatable {
        let userID: UUID
        let node: IAMNode
        let projectID: UUID?
        /// What only the creator grant allows, sorted.
        let lostActions: [String]
        /// Whether nothing else reaches the resource. False means another role
        /// still covers part of it, typically reading.
        let losesEverything: Bool
    }

    struct Report: Sendable {
        /// Every creator grant, expired ones included.
        let grantIDs: [UUID]
        /// How many grants each user holds.
        let grantsByUser: [UUID: Int]
        let findings: [Finding]
    }

    /// Rows decided together, which bounds the size of the `IN` lists.
    private static let batchSize = 500

    /// Ask the evaluator every question twice, with the grants and without
    /// them, so roles held through groups and folders, guardrails and system
    /// administrators count exactly as they do for a request.
    static func report(built: CedarPolicySetCache.Built, on db: any Database) async throws -> Report {
        let grants = try await RoleBinding.query(on: db)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$roleID == IAMRole.admin.seededID)
            .filter(\.$nodeType ~~ nodeTypes.map(\.rawValue))
            .sort(\.$id)
            .all()

        var findings: [Finding] = []
        for start in stride(from: 0, to: grants.count, by: batchSize) {
            let batch = grants[start..<min(start + batchSize, grants.count)]
            let targets = Set(
                batch.compactMap { grant in
                    IAMNodeType(rawValue: grant.nodeType).map {
                        IAMCheckTarget(principal: .user(grant.principalID), node: IAMNode(type: $0, id: grant.nodeID))
                    }
                })
            findings += try await decide(targets, built: built, on: db)
        }
        return Report(
            grantIDs: try grants.map { try $0.requireID() },
            grantsByUser: grants.reduce(into: [:]) { $0[$1.principalID, default: 0] += 1 },
            findings: findings)
    }

    private static func decide(
        _ targets: Set<IAMCheckTarget>, built: CedarPolicySetCache.Built, on db: any Database
    ) async throws -> [Finding] {
        // The first cache holds the bindings as they are. The second starts
        // with the same rows at each resource minus the creator's own grant,
        // and loads everything above the resource for itself.
        let today = IAMRequestCache()
        let without = IAMRequestCache()
        _ = try await EntitySliceLoader.load(Array(targets), cache: today, on: db)
        for target in targets {
            let key = IAMRequestCache.BindingKey(principal: target.principal, node: target.node)
            without.store(
                bindings: (today.bindings(at: key) ?? []).filter {
                    $0.subject != target.principal || $0.roleID != IAMRole.admin.seededID
                }, at: key)
        }

        var lost: [IAMCheckTarget: [String]] = [:]
        var kept: Set<IAMCheckTarget> = []
        var projects: [IAMCheckTarget: UUID] = [:]
        for action in actions {
            let types = CedarSchemaBuilder.resourceTypes(for: action)
            let asked = targets.filter { types.contains($0.node.type.cedarEntityType) }
            guard !asked.isEmpty else { continue }
            let before = try await IAMDecisionEngine.decide(
                Array(asked), action: action, built: built, cache: today, on: db)
            let after = try await IAMDecisionEngine.decide(
                Array(asked), action: action, built: built, cache: without, on: db)
            for target in asked {
                projects[target] = before[target]?.slice.chain.first { $0.type == .project }?.id
                if after[target]?.verdict.allowed == true {
                    kept.insert(target)
                } else if before[target]?.verdict.allowed == true {
                    lost[target, default: []].append(action)
                }
            }
        }
        return lost.map { target, actions in
            Finding(
                userID: target.principal.id, node: target.node, projectID: projects[target],
                lostActions: actions, losesEverything: !kept.contains(target))
        }
    }

    /// What `admin` allows on a single resource. Creates are decided on the
    /// project, and `iam:*` on one resource only opens its who-can answer, so
    /// neither says anything about reaching the resource. Labels are newer than
    /// these grants and only for admins, so nobody relies on a creator grant to
    /// change them (STR-465).
    private static let actions = IAMRoleRegistry.actions(for: .admin)
        .filter { !$0.hasPrefix("iam:") && !$0.hasSuffix(":create") && $0 != IAMRoleRegistry.labelAction }
        .sorted()
}

/// `App creator-grants` lists who relies on having created a resource, and
/// with `--remove` takes those grants away (STR-582).
struct CreatorGrantsCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Flag(name: "remove", help: "Remove the grants after listing them. Cannot be undone")
        var remove: Bool
    }

    var help: String {
        "List people who can use a resource only because they created it. With --remove, end that access."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        let console = context.console
        let report = try await CreatorGrantAudit.report(
            built: try await IAMDecisionEngine.compiledSet(app), on: app.db)
        guard !report.grantIDs.isEmpty else {
            console.print("Nobody holds a grant from creating a resource.")
            return
        }

        let users = Dictionary(
            uniqueKeysWithValues: try await User.query(on: app.db)
                .filter(\.$id ~~ Array(report.grantsByUser.keys)).all()
                .map { (try $0.requireID(), $0) })
        try await printFindings(report.findings, users: users, on: app.db, console: console)

        let everything = report.findings.count { $0.losesEverything }
        console.print(
            "\(report.grantIDs.count) grant(s) from creating a resource, held by \(report.grantsByUser.count) "
                + "user(s). Without them, access ends completely in \(everything) case(s) and shrinks in "
                + "\(report.findings.count - everything).")

        guard signature.remove else {
            console.print(
                "Nothing was changed. Give anyone who should keep access a role on the project, "
                    + "then run this again with --remove.")
            return
        }
        try await remove(report, users: users, app: app)
        console.print("Removed \(report.grantIDs.count) grant(s).")
    }

    private func printFindings(
        _ findings: [CreatorGrantAudit.Finding], users: [UUID: User], on db: any Database, console: any Console
    ) async throws {
        let nodes = findings.map(\.node) + findings.compactMap { $0.projectID.map { IAMNode(type: .project, id: $0) } }
        let names = try await names(of: nodes, on: db)
        let rows = findings.map { finding in
            let user = users[finding.userID]
            let project = finding.projectID.map { IAMNode(type: .project, id: $0) }
            return [
                (user?.username ?? finding.userID.uuidString) + (user?.disabledAt == nil ? "" : " (disabled)"),
                finding.node.type.rawValue,
                names[finding.node] ?? "-",
                finding.node.id.uuidString,
                "project=\(project.flatMap { names[$0] } ?? "-")",
                finding.losesEverything
                    ? "loses all access" : "loses \(finding.lostActions.joined(separator: ","))",
            ].joined(separator: "\t")
        }
        for row in rows.sorted() { console.print(row) }
    }

    /// Display names, read straight from each type's table.
    private func names(of nodes: [IAMNode], on db: any Database) async throws -> [IAMNode: String] {
        guard let sql = db as? any SQLDatabase else { return [:] }
        var names: [IAMNode: String] = [:]
        for (type, members) in Dictionary(grouping: Set(nodes), by: \.type) {
            guard let table = type.table else { continue }
            // A floating IP is known by its address, not by a name.
            let column = type == .floatingIP ? "address" : "name"
            let rows = try await sql.select().column("id").column(column).from(table)
                .where("id", .in, members.map(\.id)).all()
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                names[IAMNode(type: type, id: id)] = try row.decode(column: column, as: String.self)
            }
        }
        return names
    }

    /// Delete exactly the listed rows, then leave one audit event per user:
    /// this ends access outside the evaluator, so the trail is the only record.
    private func remove(_ report: CreatorGrantAudit.Report, users: [UUID: User], app: Application) async throws {
        try await app.db.transaction { db in
            for start in stride(from: 0, to: report.grantIDs.count, by: 1000) {
                let batch = report.grantIDs[start..<min(start + 1000, report.grantIDs.count)]
                try await RoleBinding.query(on: db).filter(\.$id ~~ Array(batch)).delete()
            }
        }
        for (userID, count) in report.grantsByUser {
            await app.audit.record(
                AuditRecord(
                    eventType: "iam.creator_grants_removed",
                    userID: userID,
                    username: users[userID]?.username,
                    resourceType: "user",
                    resourceID: userID.uuidString,
                    action: "revoke",
                    adminBypass: true,
                    metadata: ["via": "cli", "grants": String(count)]))
        }
        await app.audit.flush(waitingUpTo: .seconds(5))
    }
}
