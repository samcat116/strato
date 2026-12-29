import Fluent
import SQLKit
import Vapor

/// The policy API (#2002): what is allowed or blocked, for whom, where and until
/// when.
///
/// A policy can apply to places that its reader has no say over. Reading one takes
/// `iam:readPolicy` at any of its places, and the others are only counted.
/// Changing one takes `iam:setPolicy` at all of them (`AccessPolicyWriter`).
///
/// `/api/iam/policies` is a different thing: custom policies written in Cedar.
struct AccessPolicyController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let policies = routes.grouped("api", "policies")
        policies.get(use: list)
        policies.post(use: create)
        policies.post("preview", use: preview)
        policies.post("lookup", use: lookup)
        policies.on(.POST, "plan", body: .collect(maxSize: "4mb"), use: plan)
        policies.on(.POST, "apply", body: .collect(maxSize: "4mb"), use: apply)
        policies.get("export", use: export)
        policies.group(":policyID") { policy in
            policy.get(use: get)
            policy.patch(use: update)
            policy.delete(use: delete)
            policy.post("detach", use: detach)
            policy.get("usage", use: usage)
        }
    }

    // MARK: - Requests

    /// Someone a policy names. A VM or sandbox goes by its own ID.
    struct Name: Content, Hashable {
        let type: Kind
        let id: UUID

        enum Kind: String, Codable, CaseIterable {
            case user
            case group
            case serviceAccount = "service_account"
            case virtualMachine = "virtual_machine"
            case sandbox
            /// A workload that Strato doesn't run, by the ID of its registration.
            case workload
        }
    }

    /// Whom a list says: somebody by ID, or everyone who carries a label (#2010).
    enum Who: Codable, Hashable, Sendable {
        case name(Name)
        case label(LabelTerm)

        var name: Name? { if case .name(let name) = self { name } else { nil } }

        private enum CodingKeys: String, CodingKey { case type, key, value }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard try container.decode(String.self, forKey: .type) == IAMPrincipalType.label.rawValue else {
                self = .name(try Name(from: decoder))
                return
            }
            self = .label(
                LabelTerm(
                    key: try container.decode(String.self, forKey: .key),
                    value: try container.decodeIfPresent(String.self, forKey: .value)))
        }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case .name(let name): try name.encode(to: encoder)
            case .label(let label):
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(IAMPrincipalType.label.rawValue, forKey: .type)
                try container.encode(label.key, forKey: .key)
                try container.encodeIfPresent(label.value, forKey: .value)
            }
        }
    }

    /// Somewhere a policy applies. With labels, only to what has them all there. A
    /// place can be listed again with others, and then either is enough.
    struct Place: Content, Hashable {
        let type: IAMNodeType
        let id: UUID
        var labels: [LabelTerm]?
        /// The keys of which it must have the same value as the caller.
        var sameLabels: [String]?

        var node: IAMNode { IAMNode(type: type, id: id) }
        var narrowing: PlaceLabels { PlaceLabels(labels: labels ?? [], same: sameLabels ?? []) }
    }

    struct CreateRequest: Content, ValidatedRequestBody {
        let name: String
        let description: String?
        let effect: AccessPolicyEffect
        let permissions: [String]
        let everyone: Bool?
        let who: [Who]?
        let except: [Who]?
        let `where`: [Place]
        /// Whether a block that is narrowed by a label also blocks what lacks it.
        let unlabeled: AccessPolicyEffect?
        let until: Date?
        let when: String?
        let lockLabelKeys: [String]?

        mutating func validate() throws {
            try AccessPolicyController.validate(
                description: description, who: who, except: except, where: `where`, when: when,
                lockLabelKeys: lockLabelKeys)
        }
    }

    /// A field of an edit: left out, set to `null`, or given.
    enum Edit<Value: Decodable & Sendable>: Sendable {
        case keep
        case clear
        case set(Value)

        init<Key>(_ container: KeyedDecodingContainer<Key>, _ key: Key) throws {
            if !container.contains(key) {
                self = .keep
            } else if try container.decodeNil(forKey: key) {
                self = .clear
            } else {
                self = .set(try container.decode(Value.self, forKey: key))
            }
        }

        func applied(to value: Value?) -> Value? {
            switch self {
            case .keep: value
            case .clear: nil
            case .set(let new): new
            }
        }

        var given: Value? { applied(to: nil) }
    }

    struct UpdateRequest: ValidatedRequestBody {
        /// The revision the caller saw.
        let revision: Int
        let name: String?
        let description: Edit<String>
        let permissions: [String]?
        let everyone: Bool?
        let who: [Who]?
        let except: [Who]?
        let `where`: [Place]?
        let unlabeled: Edit<AccessPolicyEffect>
        let until: Edit<Date>
        let when: Edit<String>
        let lockLabelKeys: [String]?

        enum CodingKeys: String, CodingKey {
            case revision, name, description, effect, permissions, everyone, who, except, `where`, unlabeled, until,
                when, lockLabelKeys
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard !container.contains(.effect) else {
                throw Abort(
                    .badRequest, reason: "An allow can't become a block or the other way round. Add a new policy")
            }
            revision = try container.decode(Int.self, forKey: .revision)
            name = try container.decodeIfPresent(String.self, forKey: .name)
            description = try Edit(container, .description)
            permissions = try container.decodeIfPresent([String].self, forKey: .permissions)
            everyone = try container.decodeIfPresent(Bool.self, forKey: .everyone)
            who = try container.decodeIfPresent([Who].self, forKey: .who)
            except = try container.decodeIfPresent([Who].self, forKey: .except)
            `where` = try container.decodeIfPresent([Place].self, forKey: .where)
            unlabeled = try Edit(container, .unlabeled)
            until = try Edit(container, .until)
            when = try Edit(container, .when)
            lockLabelKeys = try container.decodeIfPresent([String].self, forKey: .lockLabelKeys)
        }

        mutating func validate() throws {
            try AccessPolicyController.validate(
                description: description.given, who: who, except: except, where: `where`, when: when.given,
                lockLabelKeys: lockLabelKeys)
        }
    }

    struct PreviewRequest: ValidatedRequestBody {
        var policy: CreateRequest
        /// The policy that this one would replace.
        let replaces: UUID?

        enum CodingKeys: String, CodingKey { case replaces }

        init(from decoder: any Decoder) throws {
            policy = try CreateRequest(from: decoder)
            replaces = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(UUID.self, forKey: .replaces)
        }

        mutating func validate() throws { try policy.validate() }
    }

    /// Names to find the IDs of, such as `vm/billing/web-1`.
    struct LookupRequest: Content, ValidatedRequestBody {
        let organizationId: UUID
        let who: [String]?
        let `where`: [String]?

        mutating func validate() throws {
            try Validate.list(who, "who", max: AccessPolicyDraft.maximumPairs)
            try Validate.list(`where`, "where", max: AccessPolicyDraft.maximumPairs)
        }
    }

    struct LookupResponse: Content {
        let who: [PolicyNameLookup.Match]
        let `where`: [PolicyNameLookup.Match]
    }

    private static func validate(
        description: String?, who: [Who]?, except: [Who]?, where places: [Place]?, when: String?,
        lockLabelKeys: [String]?
    ) throws {
        try Validate.text(description)
        try Validate.list(who, "who", max: AccessPolicyDraft.maximumPairs)
        try Validate.list(except, "except", max: AccessPolicyDraft.maximumPairs)
        try Validate.list(places, "where", max: AccessPolicyDraft.maximumPairs)
        for place in places ?? [] { try place.narrowing.validate() }
        if places?.contains(where: { $0.type == .platform && $0.id != IAMNode.platform.id }) == true {
            throw Abort(.badRequest, reason: "The installation has the ID \(IAMNode.platform.id)")
        }
        try Validate.text(when, "when")
        try Validate.labels(
            lockLabelKeys.map { Dictionary($0.map { ($0, "") }, uniquingKeysWith: { first, _ in first }) },
            "lockLabelKeys")
    }

    // MARK: - Responses

    struct NamedPrincipal: Content, Hashable {
        /// A `Name.Kind`, or `label`.
        let type: String
        let id: UUID
        /// Nil when it no longer exists.
        let name: String?
        /// The name of the project it is in, for what is in one.
        let project: String?
        /// Only for a label. Its ID is made from these.
        var key: String?
        var value: String?
    }

    struct NamedPlace: Content, Hashable {
        let type: IAMNodeType
        let id: UUID
        let name: String?
        let project: String?
        /// The labels that narrow it. A place that matches in several ways is listed
        /// once for each.
        var labels: [LabelTerm]?
        var sameLabels: [String]?
    }

    struct Policy: Content {
        let id: UUID
        /// Nil for a policy that makes people system admins.
        let organizationId: UUID?
        let name: String
        let description: String?
        let effect: AccessPolicyEffect
        let permissions: [String]
        /// The custom role that decides the permissions instead, for a policy made
        /// from a role somebody held.
        let customRoleId: UUID?
        let customRoleName: String?
        let everyone: Bool
        let who: [NamedPrincipal]
        let except: [NamedPrincipal]
        let `where`: [NamedPlace]
        /// How many places are left out because the caller can't read policies there.
        let hiddenPlaces: Int
        let unlabeled: AccessPolicyEffect?
        let until: Date?
        let ended: Bool
        let when: String?
        let origin: AccessPolicyOrigin
        let originRef: String?
        /// Whether the caller may change or remove it.
        let canChange: Bool
        /// Whether the caller may stop managing it from files.
        let canDetach: Bool
        /// The last day on which it allowed or blocked something, in UTC.
        let lastUsed: String?
        /// From when on that is recorded.
        let usageSince: Date?
        let revision: Int
        let createdBy: UUID?
        let createdAt: Date?
        let updatedAt: Date?
        /// The label keys that this write locked where the policy applies. Nil when
        /// it locked none, or nothing was written.
        var lockedLabelKeys: [String]?
    }

    /// What of a policy is used (#2039).
    struct Usage: Content {
        struct Action: Content {
            let action: String
            let lastUsed: String?
        }

        /// From when on uses of the policy as it is now are recorded.
        let since: Date?
        /// Whether that is long enough ago to call something unused.
        let enoughHistory: Bool
        let actions: [Action]
        let unused: [String]
        /// Its permissions without the unused ones. Nil when nothing would change or
        /// nothing would be left, and for a block.
        var withoutUnused: [String]?
    }

    struct Preview: Content {
        /// Every permission it covers today.
        let actions: [String]
        /// People it names, also through groups. Nil when it is for everyone.
        let people: Int?
        /// Service accounts, VMs, sandboxes and other workloads it names.
        let machines: Int?
        /// For an allow, the blocks that take from it. For a block, the allows it
        /// takes from.
        let affected: [Affected]
        /// How many more there are where the caller can't read policies.
        let hiddenAffected: Int
        /// The label keys that saving would lock where the policy applies.
        let lockedLabelKeys: [String]

        struct Affected: Content {
            let id: UUID
            let name: String
            let kind: Kind
            let actions: [String]
            /// It has a condition, or is a guardrail that may be for other people.
            let conditional: Bool

            enum Kind: String, Codable {
                case policy
                case guardrail
            }
        }
    }

    // MARK: - Routes

    /// GET /api/policies?organization=ID, ?where=type/ID[&inherited=true] or
    /// ?who=type/ID
    func list(req: Request) async throws -> PagedResponse<Policy> {
        let organization = req.query[String.self, at: "organization"]
        let place = req.query[String.self, at: "where"]
        let who = req.query[String.self, at: "who"]
        guard [organization, place, who].compactMap({ $0 }).count == 1 else {
            throw Abort(.badRequest, reason: "Send one of 'organization', 'where' and 'who'")
        }
        let paging = try ListPaging.decode(from: req)

        let query = AccessPolicy.query(on: req.db)
        var known: Set<IAMNode> = []
        // The labels of the one resource that the list is about.
        var labels: [String: String]?
        if let place {
            let (type, id) = try Self.reference(place, "where")
            // Only policies are set for the installation, so no other endpoint takes it.
            let installation = type == IAMNodeType.platform.rawValue && UUID(uuidString: id) == IAMNode.platform.id
            let node = installation ? .platform : try IAMNode(resourceType: type, resourceId: id)
            try await req.requireRuleAdministration(
                at: node, write: false, "Reading policies takes the iam:readPolicy permission here")
            // Whoever may read the policies of a place may read all that reach it.
            known = [node]
            if req.query[Bool.self, at: "inherited"] ?? false {
                let resolution = try await IAMResourceTree.resolve(node, cache: req.iamCache, on: req.db)
                known.formUnion(resolution.chain)
                if ![.platform, .organization, .organizationalUnit, .project].contains(node.type) {
                    labels = try await EntitySliceLoader.labels(of: node, resolution, on: req.db)
                }
            }
            query.filter(\.$id ~~ (try await AccessPolicyStore.ids(at: known, on: req.db)))
        } else if let who {
            let (type, id) = try Self.reference(who, "who")
            guard let kind = Name.Kind(rawValue: type), let id = UUID(uuidString: id) else {
                throw Abort(.badRequest, reason: "'who' must be a type and an ID, such as group/ID")
            }
            let principals = try await Self.principals([Name(type: kind, id: id)], on: req.db)
            query.filter(
                \.$id ~~ (try await AccessPolicyStore.ids(reaching: Array(principals.values).first, on: req.db)))
        } else if let organization {
            guard let id = UUID(uuidString: organization) else {
                throw Abort(.badRequest, reason: "'organization' must be an ID")
            }
            query.filter(\.$organizationID == id)
        }
        if let name = req.query[String.self, at: "name"] { query.filter(\.$name == name) }
        // By name, and by ID where two organizations use the same one.
        let policies = try await query.sort(\.$name).sort(\.$id).all()
        let names = try await AccessPolicyStore.names(of: policies.compactMap(\.id), on: req.db)
        let readable = try await Self.readable(names.values, known: known, req: req)
        let visible = policies.filter { policy in
            guard let own = policy.id.flatMap({ names[$0] }), !own.places.isDisjoint(with: readable) else {
                return false
            }
            guard let labels else { return true }
            return own.places.intersection(known).contains { own.narrowing.canApply(at: $0, to: labels) }
        }
        return PagedResponse(
            items: try await Self.render(paging.slice(visible), names: names, readable: readable, req: req),
            total: visible.count, limit: paging.limit, offset: paging.offset)
    }

    /// GET /api/policies/:policyID
    func get(req: Request) async throws -> Policy {
        // What was asked about is what is shown, also if the policy moves meanwhile.
        let current = try await find(req)
        return try await show(current.policy, names: current.names, req: req)
    }

    /// GET /api/policies/:policyID/usage
    func usage(req: Request) async throws -> Usage {
        let current = try await find(req)
        let policy = current.policy
        guard let sql = req.db as? any SQLDatabase else { throw Abort(.internalServerError) }
        let days = try await PolicyUsage.lastDays(ofActionsIn: policy.requireID(), on: sql)
        let role = try await IAMRoleDefinition.find(policy.customRoleID, on: req.db)
        let covered =
            if policy.customRoleID != nil {
                Set(role?.actions ?? [])
            } else {
                policy.permissions.map(PolicyPermission.init).reduce(into: Set<String>()) { $0.formUnion($1.actions) }
            }
        let start = policy.countsUsage(with: role)
        let hasHistory = start.map { $0 <= Date().addingTimeInterval(-86400 * Double(PolicyUsage.daysUntilUnused)) }
        let first = PolicyUsage.day(PolicyUsage.daysUntilUnused)
        let used = Set(days.filter { $0.value >= first }.keys)
        let actions = covered.sorted().map { Usage.Action(action: $0, lastUsed: days[$0]) }
        guard hasHistory == true else {
            return Usage(since: start, enoughHistory: false, actions: actions, unused: [], withoutUnused: nil)
        }
        // A block that never had to act may still be needed.
        let reduced =
            policy.effect == .allow && policy.customRoleID == nil
            ? PolicyUsage.reduce(policy.permissions, toUsed: used) : []
        // `org:update` was used when something it includes was.
        let unused = actions.map(\.action).filter { action in
            !used.contains(action) && !used.contains { PolicyPermission.action(action).covers($0) }
        }
        var usage = Usage(since: start, enoughHistory: true, actions: actions, unused: unused, withoutUnused: nil)
        if !reduced.isEmpty, Set(reduced) != Set(policy.permissions),
            try await AccessPolicyWriter(req: req).canReduce(current, to: reduced)
        {
            usage.withoutUnused = reduced
        }
        return usage
    }

    /// POST /api/policies
    func create(req: Request) async throws -> Response {
        let payload = try req.content.decodeValidated(CreateRequest.self)
        let (id, locked) = try await AccessPolicyWriter(req: req).create(Self.draft(payload, on: req.db))
        let response = Response(status: .created)
        try response.content.encode(try await show(id, locked: locked, req: req))
        return response
    }

    /// PATCH /api/policies/:policyID
    func update(req: Request) async throws -> Policy {
        let payload = try req.content.decodeValidated(UpdateRequest.self)
        let current = try await find(req)
        guard payload.revision == current.revision else { throw AccessPolicyWriter.outdated }

        var draft = AccessPolicyDraft(current.policy, names: current.names)
        if let name = payload.name { draft.name = name }
        draft.description = payload.description.applied(to: draft.description)
        if let permissions = payload.permissions {
            draft.permissions = permissions
            draft.customRoleID = nil
        }
        // A policy without an organization has no labels.
        let organizationID = current.policy.organizationID ?? current.id
        if let who = payload.who {
            draft.names.who = []
            try await Self.add(who, to: \.who, of: &draft.names, organizationID: organizationID, on: req.db)
        }
        if let everyone = payload.everyone {
            draft.everyone = everyone
            // A list replaces everyone and the other way round.
            if everyone, payload.who == nil { draft.names.who = [] }
        } else if payload.who?.isEmpty == false {
            draft.everyone = false
        }
        if let except = payload.except {
            draft.names.except = []
            try await Self.add(except, to: \.except, of: &draft.names, organizationID: organizationID, on: req.db)
        }
        let unlabeled = payload.unlabeled.applied(to: draft.names.narrowing.unlabeled)
        if let places = payload.where {
            let hidden = try await Self.hiddenPlaces(of: current, req: req)
            try draft.names.setPlaces(
                places.map { ($0.node, $0.narrowing) }
                    + hidden.flatMap { place in current.names.ways(at: place).map { (place, $0) } },
                unlabeled: unlabeled)
            // It goes with the last label, unless the request insists on it.
            if draft.names.narrowing.places.isEmpty, payload.unlabeled.given == nil {
                draft.names.narrowing.unlabeled = nil
            }
        } else {
            draft.names.narrowing.unlabeled = unlabeled
        }
        draft.endsAt = payload.until.applied(to: draft.endsAt)
        draft.condition = payload.when.applied(to: draft.condition)
        draft.lockLabelKeys = payload.lockLabelKeys

        let locked = try await AccessPolicyWriter(req: req).update(current, to: draft)
        return try await show(current.id, locked: locked, req: req)
    }

    /// DELETE /api/policies/:policyID[?revision=]
    func delete(req: Request) async throws -> HTTPStatus {
        let current = try await find(req)
        if let revision = req.query[Int.self, at: "revision"], revision != current.revision {
            throw AccessPolicyWriter.outdated
        }
        try await AccessPolicyWriter(req: req).delete(current)
        return .noContent
    }

    /// POST /api/policies/:policyID/detach
    ///
    /// Stops managing a policy from files. It stays as it is.
    func detach(req: Request) async throws -> Policy {
        let current = try await find(req)
        try await AccessPolicyWriter(req: req).detach(current)
        return try await show(current.id, req: req)
    }

    /// POST /api/policies/preview
    ///
    /// Refuses whatever saving would refuse.
    func preview(req: Request) async throws -> Preview {
        let payload = try req.content.decodeValidated(PreviewRequest.self)
        var draft = try await Self.draft(payload.policy, on: req.db)
        var current: AccessPolicyWriter.Current?
        if let replaces = payload.replaces { current = try await find(replaces, req: req) }
        if let current {
            for place in try await Self.hiddenPlaces(of: current, req: req) {
                draft.names.places.insert(place)
                draft.names.narrowing.places[place] = current.names.narrowing.places[place]
            }
        }
        if let current, current.policy.effect != draft.effect {
            throw Abort(.badRequest, reason: "An allow can't become a block or the other way round. Add a new policy")
        }
        let writer = AccessPolicyWriter(req: req)
        let checked = try await writer.check(draft, replacing: current)
        try await writer.requireFreeName(checked, replacing: current)
        if let current {
            try await writer.requireAdministrator(after: [.update(current, checked)], in: checked.organizationID)
        }

        let report = try await AccessPolicyReport.make(
            for: checked.draft, id: current?.id, organizationID: checked.organizationID, on: req.db)
        // Whoever may read the policies at a place may read those that reach it
        // from above. Setting policies doesn't include reading them.
        let places = try await req.ruleAdministration(of: checked.draft.names.places, write: false)
        let above = Set(
            try await IAMResourceTree.resolve(Array(places), cache: req.iamCache, on: req.db).values.flatMap(\.chain))
        let readable = try await Self.readable(
            report.related.map { AccessPolicyStore.Names(places: $0.places) }, known: above, req: req)
        let visible = report.related.filter { !$0.places.isDisjoint(with: readable) }
        let actions = try await AccessPolicyReport.actions(
            of: checked.draft.permissions, customRoleID: checked.draft.customRoleID, on: req.db)
        return Preview(
            actions: actions.sorted(), people: report.people, machines: report.machines,
            affected: visible.map {
                .init(
                    id: $0.id, name: $0.name, kind: $0.guardrail ? .guardrail : .policy, actions: $0.actions,
                    conditional: $0.conditional)
            },
            hiddenAffected: report.related.count - visible.count, lockedLabelKeys: checked.lockedLabelKeys)
    }

    /// POST /api/policies/lookup
    func lookup(req: Request) async throws -> LookupResponse {
        let payload = try req.content.decodeValidated(LookupRequest.self)
        // An ID is given back as it came, which decides nothing. Each name is
        // checked where it is found.
        req.markUndecidedRead()
        let found = try await PolicyNameLookup(req: req, organizationID: payload.organizationId)
            .find(who: payload.who ?? [], places: payload.where ?? [])
        return LookupResponse(who: found.who, where: found.places)
    }

    // MARK: - Reading

    /// The policy in the path, if the caller may read it at one of its places.
    /// One that they may not is not found, so that an ID tells nothing.
    private func find(_ req: Request) async throws -> AccessPolicyWriter.Current {
        try await find(req.requireUUIDParameter("policyID", reason: "Policy ID must be a UUID"), req: req)
    }

    private func find(_ id: UUID, req: Request) async throws -> AccessPolicyWriter.Current {
        let policy = try await AccessPolicy.find(id, on: req.db)
        let names = try await AccessPolicyStore.names(of: [id], on: req.db)[id] ?? .init()
        let readable = try await Self.readable([names], known: [], req: req)
        guard let policy, !readable.isEmpty else { throw Abort(.notFound, reason: "Policy not found") }
        return .init(policy: policy, names: names, id: id, revision: policy.revision)
    }

    private func show(_ id: UUID, locked: [String] = [], req: Request) async throws -> Policy {
        guard let policy = try await AccessPolicy.find(id, on: req.db) else {
            throw Abort(.notFound, reason: "Policy not found")
        }
        var shown = try await show(
            policy, names: AccessPolicyStore.names(of: [id], on: req.db)[id] ?? .init(), req: req)
        shown.lockedLabelKeys = locked.isEmpty ? nil : locked
        return shown
    }

    private func show(_ policy: AccessPolicy, names: AccessPolicyStore.Names, req: Request) async throws -> Policy {
        let readable = try await Self.readable([names], known: [], req: req)
        return try await Self.render([policy], names: [policy.requireID(): names], readable: readable, req: req)[0]
    }

    /// The places that the caller was only told the number of. A list of places
    /// can't name them, so leaving them out doesn't remove them.
    private static func hiddenPlaces(of current: AccessPolicyWriter.Current, req: Request) async throws -> Set<IAMNode>
    {
        current.names.places.subtracting(try await readable([current.names], known: [], req: req))
    }

    static func readable(
        _ names: some Collection<AccessPolicyStore.Names>, known: Set<IAMNode>, req: Request
    ) async throws -> Set<IAMNode> {
        let places = names.reduce(into: Set<IAMNode>()) { $0.formUnion($1.places) }.subtracting(known)
        return known.union(try await req.ruleAdministration(of: places, write: false))
    }

    private static func render(
        _ policies: [AccessPolicy], names: [UUID: AccessPolicyStore.Names], readable: Set<IAMNode>, req: Request
    ) async throws -> [Policy] {
        let db = req.db
        let shown = policies.compactMap { policy in policy.id.flatMap { names[$0] } }
        let changeable = try await PolicyUsage.asking {
            try await req.ruleAdministration(
                of: shown.reduce(into: Set<IAMNode>()) { $0.formUnion($1.places) }, write: true)
        }
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        let lastUsed = try await PolicyUsage.lastDays(of: policies.compactMap(\.id), on: sql)
        let principals = shown.reduce(into: Set<IAMPrincipal>()) { $0.formUnion($1.who.union($1.except)) }
        let named = try await named(principals, on: db)
        let places = shown.reduce(into: Set<IAMNode>()) { $0.formUnion($1.places) }.intersection(readable)
        let placeNames = try await IAMNodeNames.names(of: Array(places), on: db)
        let projects = try await IAMNodeNames.projects(of: Array(places), on: db)
        let roleIDs = policies.compactMap(\.customRoleID)
        let roles =
            roleIDs.isEmpty ? [] : try await IAMRoleDefinition.query(on: db).filter(\.$id ~~ roleIDs).all()

        let labels = shown.reduce(into: [IAMPrincipal: LabelTerm]()) { $0.merge($1.labels) { first, _ in first } }

        func list(_ principals: Set<IAMPrincipal>) -> [NamedPrincipal] {
            principals.compactMap { principal in
                labels[principal].map { NamedPrincipal(principal, $0) } ?? named[principal]
            }.sorted {
                ($0.type, $0.name ?? "", $0.id.uuidString) < ($1.type, $1.name ?? "", $1.id.uuidString)
            }
        }
        let kept = try await SignInPolicies.kept(among: policies, on: db)
        return try policies.map { policy in
            let id = try policy.requireID()
            let own = names[id] ?? .init()
            let visible = own.places.intersection(readable)
            let role = roles.first { $0.id == policy.customRoleID }
            return Policy(
                id: id, organizationId: policy.organizationID, name: policy.name,
                description: policy.description, effect: policy.effect, permissions: policy.permissions,
                customRoleId: policy.customRoleID,
                customRoleName: role?.name,
                everyone: policy.everyone, who: list(own.who), except: list(own.except),
                where: visible.flatMap { place in
                    own.ways(at: place).map { labels in
                        NamedPlace(
                            type: place.type, id: place.id, name: placeNames[place], project: projects[place],
                            labels: labels.labels.isEmpty ? nil : labels.labels,
                            sameLabels: labels.same.isEmpty ? nil : labels.same)
                    }
                }
                .sorted {
                    ($0.type.rawValue, $0.name ?? "", $0.id.uuidString) < (
                        $1.type.rawValue, $1.name ?? "", $1.id.uuidString
                    )
                },
                hiddenPlaces: own.places.count - visible.count, unlabeled: own.narrowing.unlabeled,
                until: policy.endsAt,
                ended: policy.endsAt.map { $0 <= Date() } ?? false, when: policy.condition,
                origin: policy.origin, originRef: policy.originRef,
                canChange: policy.origin != .files && !kept.contains(id) && own.places.isSubset(of: changeable),
                canDetach: policy.origin == .files && own.places.isSubset(of: changeable),
                lastUsed: lastUsed[id], usageSince: policy.countsUsage(with: role), revision: policy.revision,
                createdBy: policy.createdBy, createdAt: policy.createdAt, updatedAt: policy.updatedAt)
        }
    }

    // MARK: - Names

    private static func draft(_ payload: CreateRequest, on db: any Database) async throws -> AccessPolicyDraft {
        var names = AccessPolicyStore.Names()
        try names.setPlaces(payload.where.map { ($0.node, $0.narrowing) }, unlabeled: payload.unlabeled)
        let lists = [(\AccessPolicyStore.Names.who, payload.who ?? []), (\.except, payload.except ?? [])]
        // Whose labels are meant. The save check refuses a place that is in none.
        var organizationID = UUID()
        if lists.contains(where: { $0.1.contains { $0.name == nil } }), let place = payload.where.first?.node,
            let root = try await IAMResourceTree.ancestors(of: place, on: db).last, root.type == .organization
        {
            organizationID = root.id
        }
        for (list, who) in lists {
            try await add(who, to: list, of: &names, organizationID: organizationID, on: db)
        }
        return AccessPolicyDraft(
            name: payload.name, description: payload.description, effect: payload.effect,
            permissions: payload.permissions, everyone: payload.everyone ?? false, names: names,
            condition: payload.when, endsAt: payload.until, lockLabelKeys: payload.lockLabelKeys)
    }

    private static func add(
        _ who: [Who], to list: WritableKeyPath<AccessPolicyStore.Names, Set<IAMPrincipal>>,
        of names: inout AccessPolicyStore.Names, organizationID: UUID, on db: any Database
    ) async throws {
        let principals = try await principals(who.compactMap(\.name), on: db)
        for name in who {
            names.add(name, as: name.name.flatMap { principals[$0] }, in: organizationID, to: list)
        }
    }

    /// Who acts for each name. A VM or sandbox acts through the registration of its
    /// identity. One without any keeps its own ID, which no registration has, so
    /// the save check refuses it like any ID that nobody has.
    static func principals(_ names: [Name], on db: any Database) async throws -> [Name: IAMPrincipal] {
        let vms = try await GuestIdentity.registrations(
            forVMs: names.filter { $0.type == .virtualMachine }.map(\.id), on: db)
        let sandboxes = try await GuestIdentity.registrations(
            forSandboxes: names.filter { $0.type == .sandbox }.map(\.id), on: db)
        return names.reduce(into: [:]) { found, name in
            found[name] =
                switch name.type {
                case .user: .user(name.id)
                case .group: IAMPrincipal(type: .group, id: name.id)
                case .serviceAccount: .serviceAccount(name.id)
                case .virtualMachine: .workload(vms[name.id]?.principalID ?? name.id)
                case .sandbox: .workload(sandboxes[name.id]?.principalID ?? name.id)
                case .workload: .workload(name.id)
                }
        }
    }

    /// How each of these is shown.
    static func named(
        _ principals: Set<IAMPrincipal>, on db: any Database
    ) async throws -> [IAMPrincipal: NamedPrincipal] {
        let names = try await IAMPrincipalNames.names(of: Array(principals), on: db)
        let guests = try await guests(among: principals, on: db)
        let shown = principals.reduce(into: [IAMPrincipal: Name]()) {
            guard let type = Name.Kind($1.type) else { return }
            $0[$1] = guests[$1] ?? Name(type: type, id: $1.id)
        }
        let nodes = shown.compactMapValues { name in name.type.node.map { IAMNode(type: $0, id: name.id) } }
        let projects = try await IAMNodeNames.projects(of: Array(nodes.values), on: db)
        return shown.reduce(into: [:]) { result, entry in
            result[entry.key] = NamedPrincipal(
                type: entry.value.type.rawValue, id: entry.value.id, name: names[entry.key],
                project: nodes[entry.key].flatMap { projects[$0] })
        }
    }

    /// The workloads among these that are a VM or a sandbox, under that name.
    static func guests(
        among principals: Set<IAMPrincipal>, on db: any Database
    ) async throws -> [IAMPrincipal: Name] {
        let ids = principals.filter { $0.type == .workload }.map(\.id)
        guard !ids.isEmpty else { return [:] }
        var guests: [IAMPrincipal: Name] = [:]
        for row in try await WorkloadRegistration.query(on: db).filter(\.$id ~~ ids).all() {
            guard let id = row.id else { continue }
            if let vm = row.$vm.id { guests[.workload(id)] = Name(type: .virtualMachine, id: vm) }
            if let sandbox = row.$sandbox.id { guests[.workload(id)] = Name(type: .sandbox, id: sandbox) }
        }
        return guests
    }

    private static func reference(_ text: String, _ field: String) throws -> (type: String, id: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else {
            throw Abort(.badRequest, reason: "'\(field)' must be a type and an ID, such as project/ID")
        }
        return (parts[0], parts[1])
    }
}

extension AccessPolicyController.Name.Kind {
    /// What it is as a resource, for a machine that is in a project.
    fileprivate var node: IAMNodeType? {
        switch self {
        case .serviceAccount: .serviceAccount
        case .virtualMachine: .virtualMachine
        case .sandbox: .sandbox
        case .user, .group, .workload: nil
        }
    }

    /// Nil for a label, which has no ID to be named by.
    init?(_ type: IAMPrincipalType) {
        switch type {
        case .user: self = .user
        case .group: self = .group
        case .serviceAccount: self = .serviceAccount
        case .workload: self = .workload
        case .label: return nil
        }
    }
}

extension AccessPolicyController.NamedPrincipal {
    init(_ principal: IAMPrincipal, _ label: LabelTerm) {
        self.init(
            type: principal.type.rawValue, id: principal.id, name: label.text, project: nil, key: label.key,
            value: label.value)
    }
}
