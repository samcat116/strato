import Fluent
import Foundation
import Vapor

/// Organizations no administrator can manage: no active `admin` binding on the
/// organization node itself.
///
/// Organization create used to commit the organization row before the
/// transaction that wrote its creator's membership, admin binding and trust
/// domain claim (STR-374). A failure in that second step left an organization
/// nobody owned, holding its name. Create is atomic now; this finds what the
/// old shape may have left behind.
///
/// It only reports. Who should own an organization is not something the data
/// can say, so nothing is granted: an operator grants an administrator
/// explicitly (`grant-platform-admin`, then the organization member API), or
/// deletes the organization.
enum OrganizationOwnershipAudit {
    struct Finding: Sendable, Equatable {
        let organizationID: UUID
        let name: String
        /// Membership rows the organization still has. Zero is the signature
        /// of a bootstrap that failed after the organization row committed.
        let memberCount: Int
    }

    static func organizationsWithoutAdmin(on db: Database, now: Date = Date()) async throws -> [Finding] {
        let organizations = try await Organization.query(on: db).sort(\.$name).all()
        let administered = Set(
            try await RoleBinding.query(on: db)
                .filter(\.$nodeType == IAMNodeType.organization.rawValue)
                .filter(\.$roleID == IAMRole.admin.seededID)
                .active(at: now)
                .all()
                .map(\.nodeID))
        let ownerless = organizations.filter { organization in
            organization.id.map { !administered.contains($0) } ?? false
        }
        guard !ownerless.isEmpty else { return [] }

        let ownerlessIDs = ownerless.compactMap(\.id)
        let memberCounts = try await UserOrganization.query(on: db)
            .filter(\.$organization.$id ~~ ownerlessIDs)
            .all()
            .reduce(into: [UUID: Int]()) { counts, membership in
                counts[membership.$organization.id, default: 0] += 1
            }
        return ownerless.compactMap { organization in
            guard let id = organization.id else { return nil }
            return Finding(organizationID: id, name: organization.name, memberCount: memberCounts[id] ?? 0)
        }
    }
}

/// `App find-ownerless-organizations` — lists organizations with no
/// administrator (STR-374). Read-only.
struct FindOwnerlessOrganizationsCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String {
        "List organizations that have no administrator binding. Reports only; grants nothing."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let findings = try await OrganizationOwnershipAudit.organizationsWithoutAdmin(on: context.application.db)
        guard !findings.isEmpty else {
            context.console.print("Every organization has an administrator.")
            return
        }
        for finding in findings {
            context.console.print(
                "\(finding.organizationID)\t\(finding.name)\tmembers=\(finding.memberCount)")
        }
        context.console.print(
            "\(findings.count) organization(s) have no administrator. Grant one explicitly, "
                + "or delete the organization; nothing was changed.")
    }
}
