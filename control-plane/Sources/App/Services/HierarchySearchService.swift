import Foundation
import Vapor
import Fluent

/// Case-insensitive search across OUs, projects, and VMs in the hierarchy.
/// Extracted from `HierarchyController`; handlers keep authentication and response
/// wrapping while the query building lives here.
struct HierarchySearchService {
    /// What a search can be narrowed to. No result is ever an organization:
    /// the API documents the value, and it finds nothing.
    enum EntityType: String, CaseIterable {
        case organization
        case folder = "ou"
        case project
        case vm
    }

    /// The results the caller may actually read.
    ///
    /// Organization membership alone does not grant access to its contents
    /// (issue #870). Check each node, one batch per entity kind. Query limits
    /// apply before these checks, so a filtered result can be shorter.
    private static func readable(_ results: [HierarchySearchResult], on req: Request) async throws
        -> [HierarchySearchResult]
    {
        let actions: [String: (action: String, nodeType: IAMNodeType)] = [
            "organizational_unit": ("folder:read", .organizationalUnit),
            "project": ("project:read", .project),
            "vm": ("vm:read", .virtualMachine),
        ]

        var allowedByType: [String: Set<UUID>] = [:]
        for (type, check) in actions {
            let ids = results.filter { $0.type == type }.map(\.id)
            let nodes = ids.map { IAMNode(type: check.nodeType, id: $0) }
            allowedByType[type] = Set(try await req.canFilter(check.action, on: nodes).map(\.id))
        }

        return results.filter { result in
            // A result kind nobody mapped is not silently published: an
            // unmapped kind means a new entity type reached the search without
            // a decision to gate it on.
            guard let allowed = allowedByType[result.type] else { return false }
            return allowed.contains(result.id)
        }
    }

    /// Global search includes folders and projects. The organization route
    /// also includes VMs and shares a single limit across all project matches.
    static func search(
        organizationIDs: [UUID], includeVMs: Bool, query: String, entityType: EntityType?, on req: Request
    ) async throws -> [HierarchySearchResult] {
        // Nowhere to search is an empty result the evaluator still decides.
        guard !organizationIDs.isEmpty else { return try await readable([], on: req) }
        let db = req.db
        var results: [HierarchySearchResult] = []

        // Search OUs if not filtered to specific type
        if entityType == nil || entityType == .folder {
            let ous = try await OrganizationalUnit.query(on: db)
                .filter(\.$organization.$id ~~ organizationIDs)
                .group(.or) { or in
                    or.filter(.caseInsensitiveContains(schema: OrganizationalUnit.schema, column: "name", value: query))
                    or.filter(
                        .caseInsensitiveContains(schema: OrganizationalUnit.schema, column: "description", value: query)
                    )
                }
                .limit(10)
                .all()

            for ou in ous {
                results.append(
                    HierarchySearchResult(
                        id: ou.id!,
                        name: ou.name,
                        type: "organizational_unit",
                        path: ou.path,
                        description: ou.description,
                        parentId: ou.$parentOU.id,
                        parentType: ou.$parentOU.id != nil ? "organizational_unit" : "organization"
                    ))
            }
        }

        // Search Projects
        if entityType == nil || entityType == .project {
            // The join belongs on the query, not inside the `or` group: a join
            // added within the group closure is dropped from the emitted SQL
            // while its filter survives, and the statement then names a table
            // it never joined. It is a left join because a project at the
            // organization's root has no folder.
            let matches = Project.query(on: db)
                .join(
                    OrganizationalUnit.self,
                    on: \Project.$organizationalUnit.$id == \OrganizationalUnit.$id, method: .left
                )
                .group(.or) { or in
                    or.filter(.caseInsensitiveContains(schema: Project.schema, column: "name", value: query))
                    or.filter(.caseInsensitiveContains(schema: Project.schema, column: "description", value: query))
                }

            // Global search reserves ten slots for each parent kind. Keep the
            // limits in SQL so a large root cannot crowd out folder matches.
            let projects: [Project]
            if includeVMs {
                projects = try await matches.group(.or) { or in
                    or.filter(\.$organization.$id ~~ organizationIDs)
                    or.filter(OrganizationalUnit.self, \.$organization.$id ~~ organizationIDs)
                }.limit(10).all()
            } else {
                let roots = try await matches.copy()
                    .filter(\.$organizationalUnit.$id == nil)
                    .filter(\.$organization.$id ~~ organizationIDs)
                    .limit(10).all()
                let nested =
                    try await matches
                    .filter(OrganizationalUnit.self, \.$organization.$id ~~ organizationIDs)
                    .limit(10).all()
                projects = roots + nested
            }

            for project in projects {
                // Match Project.buildPath and the IAM resource tree if both IDs are set.
                let folderID = project.$organizationalUnit.id

                results.append(
                    HierarchySearchResult(
                        id: project.id!,
                        name: project.name,
                        type: "project",
                        path: project.path,
                        description: project.description,
                        parentId: folderID ?? project.$organization.id,
                        parentType: folderID == nil ? "organization" : "organizational_unit"
                    ))
            }
        }

        // Search VMs
        if includeVMs, entityType == nil || entityType == .vm {
            let vms = try await VM.query(on: db)
                .join(Project.self, on: \VM.$project.$id == \Project.$id)
                .join(
                    OrganizationalUnit.self,
                    on: \Project.$organizationalUnit.$id == \OrganizationalUnit.$id, method: .left
                )
                .group(.or) { or in
                    or.filter(Project.self, \.$organization.$id ~~ organizationIDs)
                    or.filter(OrganizationalUnit.self, \.$organization.$id ~~ organizationIDs)
                }
                .group(.or) { or in
                    or.filter(.caseInsensitiveContains(schema: VM.schema, column: "name", value: query))
                    or.filter(.caseInsensitiveContains(schema: VM.schema, column: "description", value: query))
                }
                .limit(10)
                .all()

            for vm in vms {
                results.append(
                    HierarchySearchResult(
                        id: vm.id!,
                        name: vm.name,
                        type: "vm",
                        path: "",  // VMs don't have paths, but we could build one
                        description: vm.description,
                        parentId: vm.$project.id,
                        parentType: "project"
                    ))
            }
        }

        return try await readable(results, on: req)
    }
}
