import Fluent
import Foundation
import Vapor

/// A node in the org/resource tree: the `(type, id)` pair a role binding
/// attaches to.
struct IAMNode: Content, Hashable, Sendable {
    let type: IAMNodeType
    let id: UUID

    init(type: IAMNodeType, id: UUID) {
        self.type = type
        self.id = id
    }

    /// The deployment itself, the one node of type `platform`.
    ///
    /// A server from before system admins were policies calls it by the zero UUID. It
    /// looks up bindings by that and so never finds theirs, whose policies it can't
    /// read because they have no organization.
    static let platform = IAMNode(
        type: .platform, id: UUID(uuidString: "00000000-0000-0000-0000-0000000000ff")!)

    /// Parse a wire `(resourceType, resourceId)` pair into a tree node. An
    /// unknown type is a `400`, not a `403` — naming a type that does not
    /// exist is a malformed request, not a denied one.
    init(resourceType: String, resourceId: String) throws {
        guard let type = IAMNodeType(wireName: resourceType) else {
            throw Abort(.badRequest, reason: "Unknown resource type '\(resourceType)'")
        }
        guard let id = UUID(uuidString: resourceId) else {
            throw Abort(.badRequest, reason: "Resource id must be a UUID")
        }
        self.init(type: type, id: id)
    }
}

/// IAM-relevant attributes captured while the walk loads the leaf row. New
/// resource types with an `environment` column must populate this value or they
/// will fall outside environment ceilings.
struct IAMLeafFacts: Sendable, Equatable {
    /// The leaf's `environment` column, for the types that store one. Nil for
    /// the types that genuinely have none (environment is an attribute, never
    /// a container) and for a leaf whose row is missing.
    var environment: String?
    /// The labels of the node itself (#1842), or nil when the walk didn't read
    /// its row, as for an organization, which ends the walk without one.
    /// `EntitySliceLoader` reads them when that is what a check is about.
    var labels: [String: String]?
}

/// Walks the resource tree upward. Role bindings attach to any node — an
/// individual resource, its project, a folder in the chain, or the org — and
/// apply to everything beneath, so answering either "can this principal?" or
/// "who can?" starts by resolving the chain from a node to its organization.
///
/// The design's one-parent invariant (docs/architecture/iam.md) is what keeps
/// this a walk rather than a graph search: every node has at most one parent,
/// so the chain is a list.
enum IAMResourceTree {
    /// The longest chain the walk assembles. Past it the chain is left short of
    /// its organization, which authorization refuses. It guards against a
    /// parent cycle in corrupt data, and it is the budget the folder-depth
    /// bound is derived from (`OrganizationalUnit.maxDepth`, STR-373): the real
    /// tree is org → folder* → project → resource, and the API refuses a folder
    /// deep enough to push any resource's chain past it.
    static let maxDepth = 64

    /// A resolved chain plus the leaf attributes harvested on the way up.
    struct Resolution: Sendable, Equatable {
        let chain: [IAMNode]
        let leaf: IAMLeafFacts
        /// Whether the walk resolved the node it started from. A missing
        /// resource stays in `chain` so authorization fails closed, so callers
        /// that need find-before-authorize ordering cannot infer this fact from
        /// the chain alone. For resource nodes, resolution requires loading the
        /// backing row; parentless root node types may resolve synthetically.
        let leafResolved: Bool
    }

    /// The chain from `node` up to its organization, `node` first.
    ///
    /// A node whose parent cannot be resolved simply ends the chain — a
    /// dangling id, or a project attached to neither a folder nor an org.
    /// Callers degrade to the bindings they can see rather than failing: a
    /// truncated chain can only under-report access, never invent it.
    static func ancestors(of node: IAMNode, on db: any Database) async throws -> [IAMNode] {
        try await resolve(node, on: db).chain
    }

    /// `ancestors(of:)` plus the leaf's attributes — the form authorization
    /// checks use, so the leaf row is read exactly once per check.
    ///
    /// - Parameter cache: a request-scoped cache to answer from and populate.
    ///   Passing nil resolves against the database, which is what every
    ///   caller outside a request (background sweeps, tests) does.
    static func resolve(
        _ node: IAMNode, cache: IAMRequestCache? = nil, on db: any Database
    ) async throws -> Resolution {
        let resolved = try await resolve([node], cache: cache, on: db)
        // The batch is total over its inputs; the fallback is unreachable and
        // exists only so the single-node form need not force-unwrap.
        return resolved[node] ?? Resolution(chain: [node], leaf: IAMLeafFacts(), leafResolved: false)
    }

    /// Resolve many nodes in one walk (#687).
    ///
    /// This is the only walk: the single-node form above is a batch of one, so
    /// there is no second chain-building implementation to drift from this one.
    /// Every level of the tree is one query *per node type in the frontier*,
    /// for the whole batch at once — a hundred VMs in a list cost the same
    /// three or four queries one VM does, instead of three or four each.
    static func resolve(
        _ nodes: [IAMNode], cache: IAMRequestCache? = nil, on db: any Database
    ) async throws -> [IAMNode: Resolution] {
        var resolved: [IAMNode: Resolution] = [:]
        var pending: [IAMNode] = []
        for node in Set(nodes) {
            if let cached = cache?.chain(of: node) {
                resolved[node] = cached
            } else {
                pending.append(node)
            }
        }
        guard !pending.isEmpty else { return resolved }

        for (node, resolution) in try await walk(from: pending, cache: cache, on: db) {
            cache?.store(chain: resolution, of: node)
            resolved[node] = resolution
            // Cache each container above the leaf too (#710), so a later check
            // on a sibling leaf in the same project reuses the shared
            // project→org chain instead of re-walking it. Every node above a
            // leaf is a container (project/folder/org), and containers carry no
            // environment, so each one's resolution is its suffix with the
            // labels that the walk found on the way.
            //
            // Within one batch this is redundant — the lockstep walk already
            // resolves a shared container once for every path through it — but
            // it is what carries the saving *across* calls: the middleware's
            // single check, then the handler's batch, then a second batch for a
            // different action.
            if let cache {
                let chain = resolution.chain
                for index in chain.indices.dropFirst() where cache.chain(of: chain[index]) == nil {
                    cache.store(
                        chain: Resolution(
                            chain: Array(chain[index...]),
                            leaf: IAMLeafFacts(labels: cache.containerLabels(of: chain[index])),
                            leafResolved: true),
                        of: chain[index])
                }
            }
        }
        return resolved
    }

    /// One node's walk in progress: the chain so far, the nodes it has already
    /// visited (the cycle guard), the facts harvested from its own row, and the
    /// node whose parent is wanted next — nil once the walk has terminated.
    private struct Path {
        var chain: [IAMNode]
        var seen: Set<IAMNode>
        var leaf: IAMLeafFacts
        var leafResolved: Bool
        var cursor: IAMNode?
    }

    /// One step up the tree: the parent, and whatever the loaded row says about
    /// the node itself. Callers walking past the first node ignore the facts;
    /// the authorization path keeps the first step's, which is why the leaf row
    /// is never read twice.
    private struct Step {
        let parent: IAMNode?
        let leaf: IAMLeafFacts
    }

    /// Walk every path upward in lockstep, one batched query per (level, type).
    private static func walk(
        from starts: [IAMNode], cache: IAMRequestCache?, on db: any Database
    ) async throws -> [IAMNode: Resolution] {
        var paths: [IAMNode: Path] = [:]
        for start in starts {
            paths[start] = Path(
                chain: [start], seen: [start], leaf: IAMLeafFacts(), leafResolved: false, cursor: start)
        }
        // Folder rows are memoized across levels because their materialized
        // paths let one query pull an entire remaining chain — see `step`.
        var folders = FolderRows()

        for _ in 0..<maxDepth {
            var frontier: [IAMNodeType: Set<UUID>] = [:]
            for path in paths.values {
                guard let cursor = path.cursor else { continue }
                frontier[cursor.type, default: []].insert(cursor.id)
            }
            if frontier.isEmpty { break }

            var steps: [IAMNode: Step] = [:]
            for type in frontier.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                let level = try await step(ids: frontier[type]!, type: type, folders: &folders, on: db)
                for (id, step) in level {
                    let node = IAMNode(type: type, id: id)
                    steps[node] = step
                    if let labels = step.leaf.labels {
                        cache?.store(containerLabels: labels, of: node)
                    }
                }
            }

            for (start, var path) in paths {
                guard let cursor = path.cursor else { continue }
                defer { paths[start] = path }
                path.cursor = nil

                guard let step = steps[cursor] else {
                    // No row behind the node. A dangling *folder* leaves the
                    // chain entirely — folder chains have always been assembled
                    // from rows that exist, so a binding on a deleted folder
                    // must not start applying — while every other type stays in
                    // the chain and simply ends it, which is what the walk has
                    // always done for a dangling project or site.
                    if cursor.type == .organizationalUnit { path.chain.removeLast() }
                    continue
                }
                if cursor == start {
                    path.leaf = step.leaf
                    path.leafResolved = true
                }
                guard let next = step.parent, path.chain.count < maxDepth else { continue }
                // An earlier call already resolved the chain above this parent
                // (#710) — splice its cycle-free suffix and stop, skipping the
                // rest of the walk. Within a batch the lockstep walk already
                // shares a container between siblings, so what this buys is
                // reuse across calls: the middleware's single check leaves the
                // project→org chain cached for the handler's batch.
                //
                // The splice stops at the same cap the walk does (STR-373), so a
                // cached and an uncached resolution of one node agree: both end
                // short of the organization, and so fail closed, exactly when
                // the chain is longer than maxDepth. The folder-depth bound
                // (`OrganizationalUnit.maxDepth`) keeps every tree the API
                // writes well inside it.
                if let cachedParent = cache?.chain(of: next) {
                    for ancestor in cachedParent.chain where path.chain.count < maxDepth {
                        guard path.seen.insert(ancestor).inserted else { continue }
                        path.chain.append(ancestor)
                    }
                    continue
                }
                guard path.seen.insert(next).inserted else { continue }
                path.chain.append(next)
                path.cursor = next
            }
        }

        return paths.mapValues {
            Resolution(chain: $0.chain, leaf: $0.leaf, leafResolved: $0.leafResolved)
        }
    }

    /// Folder rows already loaded by this walk.
    ///
    /// The parent pointers stay authoritative: the materialized `path`
    /// (`/orgId/ouId/…/selfId`) is used only as a *prefetch hint*, pulling the
    /// rows the walk is about to need in one query instead of one per level. A
    /// stale or unparsable path therefore costs a query, never a wrong chain —
    /// which matters because the chain decides which bindings and which
    /// guardrails apply.
    private struct FolderRows {
        var rows: [UUID: OrganizationalUnit] = [:]
        /// Ids already queried for, so an id the hint named but the table does
        /// not have is not re-queried at every level.
        var attempted: Set<UUID> = []
    }

    /// One step up the tree for a whole level of same-typed nodes.
    ///
    /// A node whose row is missing is simply absent from the result; callers
    /// read that as "the chain ends here".
    private static func step(
        ids: Set<UUID>, type: IAMNodeType, folders: inout FolderRows, on db: any Database
    ) async throws -> [UUID: Step] {
        let idList = Array(ids)

        /// The shape almost every resource shares: contained by its project.
        func projectParents<M: Model & LabeledResource>(
            _ rows: [M], id: (M) -> UUID?, projectID: (M) -> UUID, environment: (M) -> String? = { _ in nil }
        ) -> [UUID: Step] {
            var steps: [UUID: Step] = [:]
            for row in rows {
                guard let rowID = id(row) else { continue }
                steps[rowID] = Step(
                    parent: IAMNode(type: .project, id: projectID(row)),
                    leaf: IAMLeafFacts(environment: environment(row), labels: row.labels))
            }
            return steps
        }

        switch type {
        case .organization:
            return Dictionary(uniqueKeysWithValues: idList.map { ($0, Step(parent: nil, leaf: IAMLeafFacts())) })

        case .user:
            // A user record is parentless by construction: users belong to
            // organizations as a *set* (`memberOfOrgs` on the principal
            // entity), and the tree's one-parent invariant cannot express
            // that. Access to a user record comes from the two tier-1
            // policies instead of from anything inherited.
            return Dictionary(uniqueKeysWithValues: idList.map { ($0, Step(parent: nil, leaf: IAMLeafFacts())) })

        case .platform:
            // The deployment sits above every organization, so it has no
            // parent. Only the singleton resolves.
            guard ids.contains(IAMNode.platform.id) else { return [:] }
            return [IAMNode.platform.id: Step(parent: nil, leaf: IAMLeafFacts())]

        case .organizationalUnit:
            let unknown = ids.subtracting(folders.attempted)
            if !unknown.isEmpty {
                folders.attempted.formUnion(unknown)
                for row in try await OrganizationalUnit.query(on: db).filter(\.$id ~~ Array(unknown)).all() {
                    if let id = row.id { folders.rows[id] = row }
                }
            }
            // Pull the rest of every folder chain in this level in one query,
            // hinted by the materialized paths, so depth costs a query rather
            // than a query per level.
            let hinted = Set(ids.compactMap { folders.rows[$0] }.flatMap { $0.ancestorAndSelfOUIDs() })
                .subtracting(folders.attempted)
            if !hinted.isEmpty {
                folders.attempted.formUnion(hinted)
                for row in try await OrganizationalUnit.query(on: db).filter(\.$id ~~ Array(hinted)).all() {
                    if let id = row.id { folders.rows[id] = row }
                }
            }
            var steps: [UUID: Step] = [:]
            for id in ids {
                guard let ou = folders.rows[id] else { continue }
                if let parentOUID = ou.$parentOU.id {
                    steps[id] = Step(
                        parent: IAMNode(type: .organizationalUnit, id: parentOUID),
                        leaf: IAMLeafFacts(labels: ou.labels))
                } else {
                    steps[id] = Step(
                        parent: IAMNode(type: .organization, id: ou.$organization.id),
                        leaf: IAMLeafFacts(labels: ou.labels))
                }
            }
            return steps

        case .project:
            var steps: [UUID: Step] = [:]
            for project in try await Project.query(on: db).filter(\.$id ~~ idList).all() {
                guard let id = project.id else { continue }
                let leaf = IAMLeafFacts(labels: project.labels)
                if let ouID = project.$organizationalUnit.id {
                    steps[id] = Step(
                        parent: IAMNode(type: .organizationalUnit, id: ouID), leaf: leaf)
                } else if let orgID = project.$organization.id {
                    steps[id] = Step(parent: IAMNode(type: .organization, id: orgID), leaf: leaf)
                } else {
                    steps[id] = Step(parent: nil, leaf: leaf)
                }
            }
            return steps

        case .virtualMachine:
            return projectParents(
                try await VM.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id }, environment: { $0.environment })

        case .sandbox:
            return projectParents(
                try await Sandbox.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id }, environment: { $0.environment })

        case .image:
            return projectParents(
                try await Image.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .volume:
            return projectParents(
                try await Volume.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .volumeSnapshot:
            // A snapshot references its volume by attribute, not as a parent
            // (docs/architecture/iam.md) — its container is the project.
            return projectParents(
                try await VolumeSnapshot.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .sandboxSnapshot:
            return projectParents(
                try await SandboxSnapshot.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id }, environment: { $0.environment })

        case .vmSnapshot:
            // Like the other snapshot types, a checkpoint references its VM by
            // attribute, not as a parent — its container is the project.
            return projectParents(
                try await VMSnapshot.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id }, environment: { $0.environment })

        case .floatingIP:
            return projectParents(
                try await FloatingIP.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .loadBalancer:
            return projectParents(
                try await LoadBalancer.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .bucket:
            return projectParents(
                try await ObjectStorageBucket.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .securityGroup:
            return projectParents(
                try await SecurityGroup.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .dnsZone:
            return projectParents(
                try await DNSZone.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .dnsRecord:
            // The one leaf whose parent is another leaf: a record belongs to
            // its zone, which belongs to a project. The walk handles the extra
            // level on its own — it just keeps climbing.
            var steps: [UUID: Step] = [:]
            for record in try await DNSRecord.query(on: db).filter(\.$id ~~ idList).all() {
                guard let id = record.id else { continue }
                steps[id] = Step(
                    parent: IAMNode(type: .dnsZone, id: record.$zone.id), leaf: IAMLeafFacts(labels: record.labels))
            }
            return steps

        case .serviceAccount:
            return projectParents(
                try await ServiceAccount.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .network:
            // Every network belongs to a project (issue #765), so the chain is
            // the same one-hop climb as any other project-scoped resource. A
            // site pin constrains where the network is *realized*, never who
            // may act on it.
            return projectParents(
                try await LogicalNetwork.query(on: db).filter(\.$id ~~ idList).all(),
                id: \.id, projectID: { $0.$project.id })

        case .site:
            var steps: [UUID: Step] = [:]
            for site in try await Site.query(on: db).filter(\.$id ~~ idList).all() {
                guard let id = site.id else { continue }
                steps[id] = Step(
                    parent: scopeNode(ouID: site.$organizationalUnit.id, orgID: site.$organization.id),
                    leaf: IAMLeafFacts(labels: site.labels))
            }
            return steps

        case .agent:
            var steps: [UUID: Step] = [:]
            for agent in try await Agent.query(on: db).filter(\.$id ~~ idList).all() {
                guard let id = agent.id else { continue }
                steps[id] = Step(
                    parent: scopeNode(ouID: agent.$organizationalUnit.id, orgID: agent.$organization.id),
                    leaf: IAMLeafFacts(labels: agent.labels))
            }
            return steps
        }
    }

    /// Sites and agents are dedicated to exactly one of an org or a folder
    /// (`OrganizationScope`), so the two ids are mutually exclusive.
    private static func scopeNode(ouID: UUID?, orgID: UUID?) -> IAMNode? {
        if let ouID { return IAMNode(type: .organizationalUnit, id: ouID) }
        if let orgID { return IAMNode(type: .organization, id: orgID) }
        return nil
    }
}
