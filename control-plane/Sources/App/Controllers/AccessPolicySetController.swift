import Fluent
import Vapor

/// Policy files over the API (#2040): `strato policy plan`, `apply` and `export`.
extension AccessPolicyController {
    struct PlanRequest: ValidatedRequestBody {
        let organizationId: UUID
        /// Which set of files this is. The policies of any other are left alone.
        var set: String
        let policies: [PolicyFileSet.File]

        mutating func validate() throws {
            set = try Validate.name(set, "set")
            try Validate.list(policies, "policies", max: PolicyFileSet.maximumFiles)
            for file in policies {
                try AccessPolicyController.validate(file)
            }
        }
    }

    struct ApplyRequest: ValidatedRequestBody {
        var plan: PlanRequest
        /// From the plan that somebody agreed to.
        let fingerprint: String

        enum CodingKeys: String, CodingKey { case fingerprint }

        init(from decoder: any Decoder) throws {
            plan = try PlanRequest(from: decoder)
            fingerprint = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .fingerprint)
        }

        mutating func validate() throws { try plan.validate() }
    }

    struct Export: Content {
        let policies: [PolicyFileSet.File]
        let skipped: [Skipped]

        struct Skipped: Content {
            let name: String
            let reason: String
        }
    }

    private static func validate(_ file: PolicyFileSet.File) throws {
        try Validate.text(file.description)
        try Validate.list(file.who, "who", max: AccessPolicyDraft.maximumPairs)
        try Validate.list(file.except, "except", max: AccessPolicyDraft.maximumPairs)
        try Validate.list(file.where, "where", max: AccessPolicyDraft.maximumPairs)
        for place in file.where {
            try Validate.list(place.labels + place.sameLabels, "labels", max: Validate.maxLabels)
        }
        try Validate.text(file.when, "when")
    }

    /// POST /api/policies/plan
    ///
    /// Refuses whatever applying would refuse, and changes nothing.
    func plan(req: Request) async throws -> PolicyFileSet.Plan {
        let payload = try req.content.decodeValidated(PlanRequest.self)
        return try await PolicyFileSet(req: req, organizationID: payload.organizationId, name: payload.set)
            .plan(payload.policies)
    }

    /// POST /api/policies/apply
    ///
    /// All or none. Stops when the plan would no longer be the one agreed to.
    func apply(req: Request) async throws -> PolicyFileSet.Plan {
        let payload = try req.content.decodeValidated(ApplyRequest.self)
        return try await PolicyFileSet(req: req, organizationID: payload.plan.organizationId, name: payload.plan.set)
            .apply(payload.plan.policies, fingerprint: payload.fingerprint)
    }

    /// GET /api/policies/export?organization=ID[&set=NAME]
    ///
    /// The policies that people change directly, or those of one set, as files
    /// say them. One that a file can't say is listed with the reason.
    func export(req: Request) async throws -> Export {
        guard let organizationID = req.query[UUID.self, at: "organization"] else {
            throw Abort(.badRequest, reason: "'organization' must be an ID")
        }
        let query = AccessPolicy.query(on: req.db).filter(\.$organizationID == organizationID)
        if let set = req.query[String.self, at: "set"] {
            query.filter(\.$origin == .files).filter(\.$originRef == set)
        } else {
            query.filter(\.$origin != .files)
        }
        let policies = try await query.sort(\.$name).all()
        let names = try await AccessPolicyStore.names(of: policies.compactMap(\.id), on: req.db)
        let readable = try await Self.readable(names.values, known: [], req: req)

        var skipped: [Export.Skipped] = []
        var shown: [(policy: AccessPolicy, names: AccessPolicyStore.Names)] = []
        for policy in policies {
            guard let own = names[try policy.requireID()], !own.places.isDisjoint(with: readable) else { continue }
            let reason: String? =
                if policy.origin == .signIn {
                    "Sign-in makes it and keeps it up to date"
                } else if policy.customRoleID != nil {
                    "It takes its permissions from a custom role. List its permissions first"
                } else if !own.places.isSubset(of: readable) {
                    "It also applies to places that you can't see"
                } else if policy.endsAt.map({ $0 <= Date() }) == true {
                    "It has ended"
                } else {
                    nil
                }
            if let reason {
                skipped.append(.init(name: policy.name, reason: reason))
            } else {
                shown.append((policy, own))
            }
        }
        let references = try await PolicyNameLookup(req: req, organizationID: organizationID).references(
            who: shown.reduce(into: []) { $0.formUnion($1.names.who.union($1.names.except)) },
            places: shown.reduce(into: []) { $0.formUnion($1.names.places) },
            labels: shown.reduce(into: [:]) { $0.merge($1.names.labels) { first, _ in first } })
        return Export(
            policies: shown.map { policy, own in
                PolicyFileSet.File(
                    name: policy.name, description: policy.description, effect: policy.effect,
                    permissions: policy.permissions, everyone: policy.everyone ? true : nil,
                    who: policy.everyone ? nil : own.who.compactMap { references.who[$0] }.sorted(),
                    except: own.except.isEmpty ? nil : own.except.compactMap { references.who[$0] }.sorted(),
                    where: own.places.flatMap { place in
                        own.ways(at: place).compactMap { labels in
                            references.places[place].map { PolicyFileSet.File.Place($0, labels) }
                        }
                    }.sorted(), unlabeled: own.narrowing.unlabeled, until: policy.endsAt, when: policy.condition)
            }, skipped: skipped)
    }
}
