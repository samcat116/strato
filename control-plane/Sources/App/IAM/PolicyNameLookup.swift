import Fluent
import Foundation
import SQLKit
import Vapor

/// Finds who and where a policy names by the names people use, for the command
/// line and for policy files (#2006).
///
/// A reference is a type and an ID or name: `user/bob@example.com`,
/// `project/billing`, `vm/billing/web-1`. A name can have the names of its project
/// and folders in front, as many as it takes to tell two of them apart.
///
/// Only what the caller may read is found. Anything else has the same answer as
/// a name that nothing has, so this can't be used to guess names.
struct PolicyNameLookup {
    let req: Request
    let organizationID: UUID

    struct Match: Content, Hashable {
        /// The name type or node type, as the policy API spells it.
        let type: String
        let id: UUID
        let name: String
        /// The project it is in. Left out for what isn't in one.
        let project: String?
        /// Only for a label.
        var key: String?
        var value: String?

        init(type: String, id: UUID, name: String, project: String?) {
            (self.type, self.id, self.name, self.project) = (type, id, name, project)
        }

        init(_ label: LabelTerm, in organizationID: UUID) {
            self.init(
                type: IAMPrincipalType.label.rawValue, id: label.principal(in: organizationID).id, name: label.text,
                project: nil)
            (key, value) = (label.key, label.value)
        }

        /// What a policy's `who` says for it.
        var who: AccessPolicyController.Who {
            get throws {
                if let key { return .label(LabelTerm(key: key, value: value)) }
                guard let kind = AccessPolicyController.Name.Kind(rawValue: type) else {
                    throw Abort(.internalServerError, reason: "The lookup found a type that a policy can't name")
                }
                return .name(.init(type: kind, id: id))
            }
        }
    }

    /// Types that have a shorter or more familiar name than in the API.
    private static let aliases = [
        "org": "organization", "folder": "organizational_unit", "vm": "virtual_machine",
    ]

    /// The types that the web interface also writes shorter in a file.
    private static let shortTypes = ["organizational_unit": "folder", "virtual_machine": "vm"]

    /// How a type reads in a sentence.
    private static func words(_ type: String) -> String {
        switch type {
        case "organizational_unit": "folder"
        case "virtual_machine": "VM"
        default: type.replacingOccurrences(of: "_", with: " ")
        }
    }

    private enum Field: String {
        case who
        case `where`
    }

    private struct Reference: Hashable {
        let type: String
        let rest: String
        /// Set for `label/team=payments`, which needs no looking up: a label that
        /// nobody carries yet can be named too.
        var label: LabelTerm?

        /// Everything that the name itself could be: names may contain a slash.
        var names: [String] {
            let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
            return parts.indices.map { parts[$0...].joined(separator: "/") }
        }
    }

    private struct Candidate {
        let match: Match
        /// The names from the outermost folder down to its own.
        let path: [String]

        func answers(to rest: String) -> Bool {
            path.indices.contains { path[$0...].joined(separator: "/") == rest }
        }
    }

    /// The matches in the order of the references.
    ///
    /// - Throws: `.badRequest` that lists every reference that nothing or more
    ///   than one thing answers to.
    func find(who: [String], places: [String]) async throws -> (who: [Match], places: [Match]) {
        var problems: [String] = []
        func parse(_ texts: [String], _ field: Field) -> [Reference?] {
            texts.map { text in
                do {
                    return try Self.reference(text, field)
                } catch {
                    problems.append((error as? any AbortError)?.reason ?? "\(error)")
                    return nil
                }
            }
        }
        let whoReferences = parse(who, .who)
        let placeReferences = parse(places, .where)
        let candidates = try await candidates(
            for: Set(whoReferences.compactMap { $0 }), places: Set(placeReferences.compactMap { $0 }))

        func resolve(_ references: [Reference?], _ field: Field) -> [Match] {
            references.compactMap { reference in
                guard let reference else { return nil }
                if let label = reference.label { return Match(label, in: organizationID) }
                if let id = UUID(uuidString: reference.rest) {
                    let known = candidates[field]?[reference.type]?.first { $0.match.id == id }
                    return known?.match ?? Match(type: reference.type, id: id, name: id.uuidString, project: nil)
                }
                let found = (candidates[field]?[reference.type] ?? []).filter { $0.answers(to: reference.rest) }
                if found.count == 1 { return found[0].match }
                let words = Self.words(reference.type)
                guard !found.isEmpty else {
                    problems.append("You can see no \(words) named '\(reference.rest)' in this organization")
                    return nil
                }
                let choices = found.map { candidate in
                    let project = candidate.match.project.map { " (project \($0))" } ?? ""
                    return "\(candidate.match.id)\(project)"
                }
                problems.append(
                    "'\(reference.rest)' names \(found.count) \(words)s. Use the ID of one: "
                        + choices.sorted().joined(separator: ", "))
                return nil
            }
        }
        let result = (who: resolve(whoReferences, .who), places: resolve(placeReferences, .where))
        guard problems.isEmpty else {
            throw Abort(.badRequest, reason: problems.joined(separator: ". "))
        }
        return result
    }

    /// How a file writes each of these: by name, with as much of its path as it
    /// takes to find only that one, and by ID where no name finds it. The
    /// opposite of `find`.
    func references(
        who: Set<IAMPrincipal>, places: Set<IAMNode>, labels: [IAMPrincipal: LabelTerm]
    ) async throws -> (who: [IAMPrincipal: String], places: [IAMNode: String]) {
        let who = who.filter { $0.type != .label }
        let guests = try await AccessPolicyController.guests(among: who, on: req.db)
        let principals = who.reduce(into: [IAMPrincipal: (type: String, id: UUID)]()) { named, principal in
            let name = guests[principal]
            named[principal] = (name?.type.rawValue ?? principal.type.rawValue, name?.id ?? principal.id)
        }
        let principalNames = try await IAMPrincipalNames.names(of: Array(who), on: req.db)
        let placeNames = try await IAMNodeNames.names(of: Array(places), on: req.db)
            .filter { $0.key.type.hasNameToFind }
        let candidates = try await candidates(
            for: Set(principalNames.map { Reference(type: principals[$0.key]?.type ?? "", rest: $0.value) }),
            places: Set(placeNames.map { Reference(type: $0.key.type.rawValue, rest: $0.value) }))

        func path(_ field: Field, _ type: String, _ id: UUID, _ name: String?) -> Reference? {
            let all = candidates[field]?[type] ?? []
            // Somebody answers to their username and to their email address.
            guard let own = all.first(where: { $0.match.id == id && $0.path.last == name }) else { return nil }
            // With its project even where the name alone is enough today, so that
            // a new VM of that name elsewhere doesn't break the file.
            let shortest = min(own.match.project == nil ? 1 : 2, own.path.count)
            let rest = (shortest...own.path.count).lazy.map { own.path.suffix($0).joined(separator: "/") }
                .first { rest in all.filter { $0.answers(to: rest) }.map(\.match.id) == [id] }
            return rest.map { Reference(type: type, rest: $0) }
        }
        let whoPaths = principals.reduce(into: [IAMPrincipal: Reference]()) { paths, item in
            paths[item.key] = path(.who, item.value.type, item.value.id, principalNames[item.key])
        }
        let placePaths = placeNames.reduce(into: [IAMNode: Reference]()) { paths, item in
            paths[item.key] = path(.where, item.key.type.rawValue, item.key.id, item.value)
        }

        // Asked again as a file will ask, because a name can hold a slash and so
        // be the whole of another one's path.
        let answers = try await self.candidates(for: Set(whoPaths.values), places: Set(placePaths.values))
        func text(_ field: Field, _ type: String, _ id: UUID, _ reference: Reference?) -> String {
            let short = Self.shortTypes[type] ?? type
            guard let reference,
                (answers[field]?[type] ?? []).filter({ $0.answers(to: reference.rest) }).map(\.match.id) == [id]
            else { return "\(short)/\(id.uuidString)" }
            return "\(short)/\(reference.rest)"
        }
        return (
            who: principals.reduce(into: labels.mapValues { "label/\($0.text)" }) {
                $0[$1.key] = text(.who, $1.value.type, $1.value.id, whoPaths[$1.key])
            },
            places: places.reduce(into: [:]) { $0[$1] = text(.where, $1.type.rawValue, $1.id, placePaths[$1]) }
        )
    }

    private static func reference(_ text: String, _ field: Field) throws -> Reference {
        guard let slash = text.firstIndex(of: "/"), slash != text.startIndex,
            text.index(after: slash) != text.endIndex
        else {
            throw Abort(
                .badRequest, reason: "'\(text)' must be a type and a name or ID, such as project/billing")
        }
        let given = String(text[..<slash]).replacingOccurrences(of: "-", with: "_")
        if field == .who, given == IAMPrincipalType.label.rawValue {
            let rest = String(text[text.index(after: slash)...])
            return Reference(type: given, rest: rest, label: try LabelTerm(text: rest))
        }
        let type = aliases[given] ?? given
        let isKnown =
            switch field {
            case .who: AccessPolicyController.Name.Kind(rawValue: type) != nil
            case .where: IAMNodeType(wireName: type).map { $0 != .user } ?? false
            }
        guard isKnown else {
            throw Abort(.badRequest, reason: "'\(given)' in '\(text)' isn't a type that '\(field.rawValue)' can name")
        }
        return Reference(type: type, rest: String(text[text.index(after: slash)...]))
    }

    // MARK: - Candidates

    private func candidates(
        for who: Set<Reference>, places: Set<Reference>
    ) async throws -> [Field: [String: [Candidate]]] {
        guard let sql = req.db as? any SQLDatabase else { return [:] }
        let names = { (references: Set<Reference>) -> [String: Set<String>] in
            references.filter { $0.label == nil && UUID(uuidString: $0.rest) == nil }
                .reduce(into: [:]) { $0[$1.type, default: []].formUnion($1.names) }
        }
        let whoNames = names(who)
        let placeNames = names(places)
        guard !whoNames.isEmpty || !placeNames.isEmpty else { return [:] }
        let tree = try await Tree(organizationID: organizationID, on: req.db)

        var found: [Field: [String: [Candidate]]] = [:]
        for (type, names) in whoNames {
            found[.who, default: [:]][type] =
                switch AccessPolicyController.Name.Kind(rawValue: type) {
                case .user: try await users(names)
                case .group: try await groups(names)
                case .workload: try await workloads(names)
                case .serviceAccount: try await nodes(.serviceAccount, names, tree: tree, on: sql)
                case .virtualMachine: try await nodes(.virtualMachine, names, tree: tree, on: sql)
                case .sandbox: try await nodes(.sandbox, names, tree: tree, on: sql)
                case nil: []
                }
        }
        for (type, names) in placeNames {
            guard let node = IAMNodeType(rawValue: type) else { continue }
            found[.where, default: [:]][type] = try await nodes(node, names, tree: tree, on: sql)
        }
        return found
    }

    /// The folders and projects of the organization, with the names above each.
    private struct Tree {
        var organization: (id: UUID, name: String)
        var folders: [UUID: [String]] = [:]
        var projects: [UUID: [String]] = [:]

        init(organizationID: UUID, on db: any Database) async throws {
            guard let organization = try await Organization.find(organizationID, on: db) else {
                throw Abort(.notFound, reason: "Organization not found")
            }
            self.organization = (organizationID, organization.name)
            // Parents come first, so each finds the path of its parent.
            let folders = try await OrganizationalUnit.query(on: db)
                .filter(\.$organization.$id == organizationID).sort(\.$depth).all()
            for folder in folders {
                let above = folder.$parentOU.id.flatMap { self.folders[$0] } ?? []
                self.folders[try folder.requireID()] = above + [folder.name]
            }
            let folderIDs = Array(self.folders.keys)
            let projects = try await Project.query(on: db).group(.or) {
                $0.filter(\.$organization.$id == organizationID)
                if !folderIDs.isEmpty { $0.filter(\.$organizationalUnit.$id ~~ folderIDs) }
            }.all()
            for project in projects {
                let above = project.$organizationalUnit.id.flatMap { self.folders[$0] } ?? []
                self.projects[try project.requireID()] = above + [project.name]
            }
        }
    }

    /// Nodes that have one of these names and that the caller may read.
    private func nodes(
        _ type: IAMNodeType, _ names: Set<String>, tree: Tree, on sql: any SQLDatabase
    ) async throws -> [Candidate] {
        func candidate(_ id: UUID, _ path: [String], project: String? = nil) -> Candidate {
            Candidate(
                match: Match(type: type.rawValue, id: id, name: path.last ?? "", project: project), path: path)
        }
        var found: [Candidate] = []
        switch type {
        case .organization:
            if names.contains(tree.organization.name) {
                found = [candidate(tree.organization.id, [tree.organization.name])]
            }
        case .organizationalUnit:
            found = tree.folders.filter { $0.value.last.map(names.contains) ?? false }.map { candidate($0, $1) }
        case .project:
            found = tree.projects.filter { $0.value.last.map(names.contains) ?? false }.map { candidate($0, $1) }
        case .site, .agent:
            guard let table = type.table else { return [] }
            let rows = try await sql.select().column("id").column("name").column("organizational_unit_id")
                .from(table)
                .where("name", .in, Array(names))
                .where {
                    let own = $0.where("organization_id", .equal, organizationID)
                    guard !tree.folders.isEmpty else { return own }
                    return own.orWhere("organizational_unit_id", .in, Array(tree.folders.keys))
                }.all()
            found = try rows.map { row in
                let folder = try row.decode(column: "organizational_unit_id", as: UUID?.self)
                let above = folder.flatMap { tree.folders[$0] } ?? []
                return candidate(try row.decode(column: "id"), above + [try row.decode(column: "name")])
            }
        case _ where type.isInProject:
            guard let table = type.table, !tree.projects.isEmpty else { return [] }
            let column = type == .floatingIP ? "address" : "name"
            let rows = try await sql.select().column("id").column(column).column("project_id").from(table)
                .where(SQLIdentifier(column), .in, Array(names))
                .where("project_id", .in, Array(tree.projects.keys)).all()
            found = try rows.map { row in
                let above = tree.projects[try row.decode(column: "project_id")] ?? []
                return candidate(
                    try row.decode(column: "id"), above + [try row.decode(column: column)], project: above.last)
            }
        default:
            throw Abort(.badRequest, reason: "A \(Self.words(type.rawValue)) can only be named by ID here")
        }
        guard !found.isEmpty else { return [] }
        let readable = try await req.canFilter(
            type.readAction, on: found.map { IAMNode(type: type, id: $0.match.id) })
        return found.filter { readable.contains(IAMNode(type: type, id: $0.match.id)) }
    }

    /// People by email address or username. Somebody outside the organization is
    /// found only for a caller who may give outsiders access.
    private func users(_ names: Set<String>) async throws -> [Candidate] {
        let organization = IAMNode(type: .organization, id: organizationID)
        let outsiders = try await req.can("iam:grantExternal", on: organization)
        if !outsiders {
            guard try await req.can("org:read", on: organization) else { return [] }
        }
        let people = try await User.query(on: req.db).group(.or) {
            $0.filter(\.$email ~~ Array(names))
            $0.filter(\.$username ~~ Array(names))
        }.all()
        guard !people.isEmpty else { return [] }
        let members = Set(
            try await UserOrganization.query(on: req.db).filter(\.$organization.$id == organizationID)
                .filter(\.$user.$id ~~ people.compactMap(\.id)).all().map { $0.$user.id })
        return try people.filter { try outsiders || members.contains($0.requireID()) }.flatMap { user in
            // Someone's username can be another person's email address. Both answer.
            let match = Match(
                type: "user", id: try user.requireID(), name: user.username, project: nil)
            return Set([user.email, user.username]).map { Candidate(match: match, path: [$0]) }
        }
    }

    private func groups(_ names: Set<String>) async throws -> [Candidate] {
        guard try await req.can("group:read", on: IAMNode(type: .organization, id: organizationID)) else { return [] }
        return try await Group.query(on: req.db).filter(\.$organization.$id == organizationID)
            .filter(\.$name ~~ Array(names)).all().map {
                Candidate(
                    match: Match(type: "group", id: try $0.requireID(), name: $0.name, project: nil), path: [$0.name])
            }
    }

    /// Workloads that Strato doesn't run, by display name or SPIFFE ID.
    private func workloads(_ names: Set<String>) async throws -> [Candidate] {
        let organization = IAMNode(type: .organization, id: organizationID)
        guard try await req.ruleAdministration(of: [organization], write: false).contains(organization) else {
            return []
        }
        let rows = try await WorkloadRegistration.query(on: req.db)
            .filter(\.$organization.$id == organizationID).filter(\.$vm.$id == nil).filter(\.$sandbox.$id == nil)
            .group(.or) {
                $0.filter(\.$displayName ~~ Array(names).map(Optional.some))
                $0.filter(\.$spiffeID ~~ Array(names))
            }.all()
        return try rows.flatMap { row in
            let match = Match(
                type: "workload", id: try row.requireID(), name: row.displayName ?? row.spiffeID, project: nil)
            return Set([row.displayName, row.spiffeID].compactMap { $0 }).map { Candidate(match: match, path: [$0]) }
        }
    }
}

extension IAMNodeType {
    /// Whether `PolicyNameLookup` finds it by name.
    fileprivate var hasNameToFind: Bool {
        switch self {
        case .organization, .organizationalUnit, .project, .site, .agent: true
        default: isInProject
        }
    }
}
