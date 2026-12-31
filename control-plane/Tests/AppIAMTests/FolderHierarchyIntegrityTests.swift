import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// The folder parent links form an acyclic tree no deeper than authorization
/// can walk (STR-372, STR-373).
///
/// Moves refuse self-parenting and descendants, and revalidate ancestry under
/// the organization's folder-tree lock so two concurrent reciprocal moves
/// cannot commit a cycle. Creates and moves refuse a folder past
/// `OrganizationalUnit.maxDepth`. Walkers over rows that are already corrupt
/// fail clearly instead of looping, and the validator names what to move.
@Suite("Folder Hierarchy Integrity", .serialized, .postgresFixture)
final class FolderHierarchyIntegrityTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        // Two moves wait here while a third transaction holds their lock.
        let app = try await Application.makeForTesting(maxConnectionsPerEventLoop: 4)
        do {
            try await configure(app)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private struct Fixture {
        let organization: Organization
        let admin: User
        let token: String
        let builder: TestDataBuilder

        var base: String { "/api/organizations/\(organization.id!)/ous" }
    }

    private func makeFixture(_ app: Application, prefix: String) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "\(prefix) Org")
        let admin = try await builder.createUser(username: "\(prefix)-admin", email: "\(prefix)-admin@example.com")
        try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
        return Fixture(
            organization: organization, admin: admin, token: try await admin.generateAPIKey(on: app.db),
            builder: builder)
    }

    private func send(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String, body: (any Content)? = nil
    ) async throws -> (status: HTTPStatus, reason: String) {
        try await Self.send(app, method, path, token: token, body: body)
    }

    private static func send(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String, body: (any Content)? = nil
    ) async throws -> (status: HTTPStatus, reason: String) {
        var result: (HTTPStatus, String) = (.internalServerError, "")
        try await app.test(method, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            if let body { try req.content.encode(body) }
        } afterResponse: { res in
            result = (res.status, res.body.string)
        }
        return result
    }

    private func move(
        _ app: Application, _ fixture: Fixture, _ folder: OrganizationalUnit, under parent: OrganizationalUnit?
    ) async throws -> (status: HTTPStatus, reason: String) {
        try await send(
            app, .POST, "\(fixture.base)/\(folder.id!)/move", token: fixture.token,
            body: MoveOrganizationalUnitRequest(newParentOuId: parent?.id))
    }

    /// The stored shape of a subtree: every folder's parent, path and depth,
    /// and every project's path. A refused move must leave all of it as it was.
    private struct Snapshot: Equatable {
        let folders: [UUID: [String]]
        let projects: [UUID: String]
    }

    private func snapshot(_ app: Application, organization: Organization) async throws -> Snapshot {
        let folders = try await OrganizationalUnit.query(on: app.db)
            .filter(\.$organization.$id == organization.id!).all()
        let folderIDs = folders.compactMap(\.id)
        let projects = try await Project.query(on: app.db).filter(\.$organizationalUnit.$id ~~ folderIDs).all()
        return Snapshot(
            folders: Dictionary(
                uniqueKeysWithValues: folders.map {
                    ($0.id!, [$0.$parentOU.id?.uuidString ?? "-", $0.path, String($0.depth)])
                }),
            projects: Dictionary(uniqueKeysWithValues: projects.map { ($0.id!, $0.path) }))
    }

    /// A chain of `count` folders, each under the previous one; the first is
    /// top level, so the last sits at depth `count - 1`.
    private func makeChain(
        _ fixture: Fixture, count: Int, under parent: OrganizationalUnit? = nil, name: String = "L"
    ) async throws -> [OrganizationalUnit] {
        var chain: [OrganizationalUnit] = []
        var current = parent
        for level in 0..<count {
            let folder = try await fixture.builder.createOU(
                name: "\(name)\(level)", description: "d", organization: fixture.organization, parentOU: current)
            chain.append(folder)
            current = folder
        }
        return chain
    }

    // MARK: - Cycles (STR-372)

    @Test("Moving a folder under itself is refused and changes nothing")
    func selfMoveIsRefused() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "cyc-self")
            let parent = try await fixture.builder.createOU(
                name: "Parent", description: "d", organization: fixture.organization)
            let folder = try await fixture.builder.createOU(
                name: "Folder", description: "d", organization: fixture.organization, parentOU: parent)
            let child = try await fixture.builder.createOU(
                name: "Child", description: "d", organization: fixture.organization, parentOU: folder)
            _ = try await fixture.builder.createProject(name: "P", description: "d", ou: child)
            let before = try await snapshot(app, organization: fixture.organization)

            let result = try await move(app, fixture, folder, under: folder)
            #expect(result.status == .badRequest)
            #expect(result.reason.contains("under itself"))
            #expect(try await snapshot(app, organization: fixture.organization) == before)
        }
    }

    @Test("Moving a folder under its own descendant is refused and changes nothing")
    func descendantMoveIsRefused() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "cyc-desc")
            let chain = try await makeChain(fixture, count: 3)
            _ = try await fixture.builder.createProject(name: "P", description: "d", ou: chain[2])
            let before = try await snapshot(app, organization: fixture.organization)

            let result = try await move(app, fixture, chain[0], under: chain[2])
            #expect(result.status == .badRequest)
            #expect(result.reason.contains("descendant"))
            #expect(try await snapshot(app, organization: fixture.organization) == before)
        }
    }

    @Test("A legal move still rewrites the subtree")
    func legalMoveSucceeds() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "cyc-legal")
            let a = try await makeChain(fixture, count: 2, name: "A")
            let b = try await fixture.builder.createOU(name: "B", description: "d", organization: fixture.organization)
            let project = try await fixture.builder.createProject(name: "P", description: "d", ou: a[1])

            #expect(try await move(app, fixture, a[0], under: b).status == .ok)

            let moved = try #require(try await OrganizationalUnit.find(a[0].id, on: app.db))
            let child = try #require(try await OrganizationalUnit.find(a[1].id, on: app.db))
            let reloaded = try #require(try await Project.find(project.id, on: app.db))
            #expect(moved.$parentOU.id == b.id)
            #expect(moved.depth == 1)
            #expect(moved.path == "\(b.path)/\(a[0].id!)")
            #expect(child.depth == 2)
            #expect(child.path == "\(moved.path)/\(a[1].id!)")
            #expect(reloaded.path == "\(child.path)/\(project.id!)")
            #expect(try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db).isEmpty)
        }
    }

    @Test("Concurrent reciprocal moves commit at most one and never a cycle")
    func concurrentReciprocalMovesCannotCycle() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "cyc-race")
            let a = try await fixture.builder.createOU(name: "A", description: "d", organization: fixture.organization)
            let b = try await fixture.builder.createOU(name: "B", description: "d", organization: fixture.organization)

            // Hold the organization's folder-tree lock so both moves pass every
            // pre-transaction check, then queue on the lock together. Each is
            // legal against the tree it first saw; only the revalidation after
            // the lock can tell that the other one committed.
            let organizationID = try fixture.organization.requireID()
            let base = fixture.base
            let token = fixture.token
            let aID = try a.requireID()
            let bID = try b.requireID()
            let tasks = try await app.db.transaction { db -> [Task<HTTPStatus, any Error>] in
                try await AdvisoryLock.acquireTransactionLock(.object(.folderTree, id: organizationID), on: db)
                let sql = try #require(db as? any SQLDatabase)
                let tasks = [(aID, bID), (bID, aID)].map { folderID, parentID in
                    Task {
                        try await Self.send(
                            app, .POST, "\(base)/\(folderID)/move", token: token,
                            body: MoveOrganizationalUnitRequest(newParentOuId: parentID)
                        ).status
                    }
                }

                var waiting = 0
                for _ in 0..<200 where waiting < 2 {
                    try await Task.sleep(for: .milliseconds(25))
                    waiting =
                        try await sql.raw(
                            """
                            SELECT count(*)::int AS waiting FROM pg_locks
                            WHERE locktype = 'advisory' AND NOT granted
                              AND classid = \(bind: Int(AdvisoryLockNamespace.folderTree.rawValue))
                            """
                        ).first(decodingColumn: "waiting", as: Int.self) ?? 0
                }
                #expect(waiting == 2)
                return tasks
            }

            var statuses: [HTTPStatus] = []
            for task in tasks { statuses.append(try await task.value) }
            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .badRequest }.count == 1)

            let reloadedA = try #require(try await OrganizationalUnit.find(a.id, on: app.db))
            let reloadedB = try #require(try await OrganizationalUnit.find(b.id, on: app.db))
            #expect(reloadedA.$parentOU.id == nil || reloadedB.$parentOU.id == nil)
            #expect(try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db).isEmpty)
        }
    }

    @Test("A stored cycle fails walkers clearly and is repaired by an explicit move")
    func storedCycleFailsClearlyAndIsRepairable() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "cyc-stored")
            let a = try await fixture.builder.createOU(name: "A", description: "d", organization: fixture.organization)
            let b = try await fixture.builder.createOU(
                name: "B", description: "d", organization: fixture.organization, parentOU: a)
            let project = try await fixture.builder.createProject(name: "P", description: "d", ou: b)
            // The shape the move endpoint used to allow: written by hand here.
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw(
                "UPDATE organizational_units SET parent_ou_id = \(bind: b.id!) WHERE id = \(bind: a.id!)"
            ).run()

            let corrupted = try #require(try await OrganizationalUnit.find(a.id, on: app.db))
            await #expect(throws: FolderChainCorruption.self) { try await corrupted.buildPath(on: app.db) }
            await #expect(throws: FolderChainCorruption.self) {
                try await OrganizationalUnit.chain(startingAt: b.id!, on: app.db)
            }

            // Authorization refuses the looping chain for everyone, the org
            // admin included: neither the loop nor anything under it can be
            // changed through the API.
            #expect(try await move(app, fixture, a, under: nil).status == .forbidden)
            let refused = try await send(
                app, .POST, fixture.base, token: fixture.token,
                body: CreateOrganizationalUnitRequest(name: "Under", description: "d", parentOuId: b.id))
            #expect(refused.status == .forbidden)
            // Below authorization, the write itself refuses to build on it.
            await #expect(throws: FolderChainCorruption.self) {
                try await FolderTreeService.create(
                    name: "Under", description: "d", organizationID: fixture.organization.id!, parentID: b.id,
                    actor: .system, on: app.db)
            }

            // The validator names both folders and how to fix them.
            let issues = try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db)
            let cycles = issues.filter { $0.type == "circular_reference" }
            #expect(Set(cycles.map(\.entityId)) == [a.id!, b.id!])
            #expect(cycles.allSatisfy { $0.suggestedFix?.contains("reparent-folder") == true })

            // The operator command refuses a guess and a parent inside the loop.
            await #expect(throws: ReparentFolderCommand.UsageError.self) {
                try await self.reparent(app, ["--folder", a.id!.uuidString])
            }
            await #expect(throws: FolderChainCorruption.self) {
                try await self.reparent(app, ["--folder", a.id!.uuidString, "--parent", b.id!.uuidString])
            }

            // The repair: an explicit move out of the loop, then a path rebuild.
            try await reparent(app, ["--folder", a.id!.uuidString, "--root"])
            _ = try await HierarchyMaintenanceService.performHierarchyRepair(
                repairRequest: HierarchyRepairRequest(
                    repairAll: true, repairOptions: .init(rebuildPaths: true)),
                on: app.db)
            #expect(try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db).isEmpty)
            let reloaded = try #require(try await Project.find(project.id, on: app.db))
            #expect(reloaded.path == "/\(fixture.organization.id!)/\(a.id!)/\(b.id!)/\(project.id!)")
            // And the API works on the folders again.
            #expect(try await move(app, fixture, b, under: nil).status == .ok)
        }
    }

    private func reparent(_ app: Application, _ arguments: [String]) async throws {
        var input = CommandInput(arguments: ["reparent-folder"] + arguments)
        let signature = try ReparentFolderCommand.Signature(from: &input)
        var context = CommandContext(console: CaptureConsole(), input: input)
        context.application = app
        try await ReparentFolderCommand().run(using: context, signature: signature)
    }

    // MARK: - Depth (STR-373)

    @Test("A chain that links to a missing folder is named as such, not as an overlong chain")
    func missingAncestorIsNamed() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "cyc-missing")
            let a = try await fixture.builder.createOU(name: "A", description: "d", organization: fixture.organization)
            let b = try await fixture.builder.createOU(
                name: "B", description: "d", organization: fixture.organization, parentOU: a)
            let c = try await fixture.builder.createOU(name: "C", description: "d", organization: fixture.organization)

            // The foreign key forbids a dangling parent link, so write one with
            // the table's triggers (which enforce it) switched off.
            let missingID = UUID()
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("ALTER TABLE organizational_units DISABLE TRIGGER ALL").run()
            try await sql.raw(
                "UPDATE organizational_units SET parent_ou_id = \(bind: missingID) WHERE id = \(bind: a.id!)"
            ).run()
            try await sql.raw("ALTER TABLE organizational_units ENABLE TRIGGER ALL").run()

            do {
                _ = try await FolderTreeService.move(
                    folderID: c.id!, organizationID: fixture.organization.id!, under: b.id, on: app.db)
                Issue.record("A move under a chain with a missing folder must be refused")
            } catch let error as FolderChainCorruption {
                #expect(error.kind == .missingAncestor(missingID))
                #expect(error.reason.contains(missingID.uuidString))
                #expect(!error.reason.contains("longer than"))
            }
            let unchanged = try #require(try await OrganizationalUnit.find(c.id, on: app.db))
            #expect(unchanged.$parentOU.id == nil)
        }
    }

    @Test("The supported folder depth leaves room for every resource's ancestors")
    func depthContractFitsTheAuthorizationWalk() {
        #expect(
            OrganizationalUnit.maxDepth + 1 + OrganizationalUnit.maxNonFolderAncestry <= IAMResourceTree.maxDepth)
    }

    @Test("Create is allowed at the deepest supported level and refused one below it")
    func createRespectsTheDepthBound() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "depth-create")
            // Depths 0 ... maxDepth - 1.
            let chain = try await makeChain(fixture, count: OrganizationalUnit.maxDepth)
            let bottom = try #require(chain.last)

            let atLimit = try await send(
                app, .POST, "\(fixture.base)/\(bottom.id!)/ous", token: fixture.token,
                body: CreateOrganizationalUnitRequest(name: "AtLimit", description: "d", parentOuId: nil))
            #expect(atLimit.status == .ok)
            let deepest = try #require(
                try await OrganizationalUnit.query(on: app.db).filter(\.$name == "AtLimit").first())
            #expect(deepest.depth == OrganizationalUnit.maxDepth)

            let beyond = try await send(
                app, .POST, fixture.base, token: fixture.token,
                body: CreateOrganizationalUnitRequest(name: "Beyond", description: "d", parentOuId: deepest.id))
            #expect(beyond.status == .badRequest)
            #expect(beyond.reason.contains("32 levels"))
            let beyondChild = try await send(
                app, .POST, "\(fixture.base)/\(deepest.id!)/ous", token: fixture.token,
                body: CreateOrganizationalUnitRequest(name: "Beyond", description: "d", parentOuId: nil))
            #expect(beyondChild.status == .badRequest)
            #expect(try await OrganizationalUnit.query(on: app.db).filter(\.$name == "Beyond").count() == 0)
        }
    }

    @Test("A move is refused when any descendant would pass the bound, and changes nothing")
    func moveRespectsTheDepthBoundForTheWholeSubtree() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "depth-move")
            // A deep spine ending at depth maxDepth - 2, and a three-level
            // subtree to move under it: its root would land at maxDepth - 1,
            // its leaf at maxDepth + 1.
            let spine = try await makeChain(fixture, count: OrganizationalUnit.maxDepth - 1, name: "S")
            let subtree = try await makeChain(fixture, count: 3, name: "T")
            _ = try await fixture.builder.createProject(name: "P", description: "d", ou: subtree[2])
            let before = try await snapshot(app, organization: fixture.organization)

            let refused = try await move(app, fixture, subtree[0], under: spine.last)
            #expect(refused.status == .badRequest)
            #expect(try await snapshot(app, organization: fixture.organization) == before)

            // One level higher, the leaf lands exactly on the bound.
            #expect(try await move(app, fixture, subtree[0], under: spine[spine.count - 2]).status == .ok)
            let leaf = try #require(try await OrganizationalUnit.find(subtree[2].id, on: app.db))
            #expect(leaf.depth == OrganizationalUnit.maxDepth)
            #expect(try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db).isEmpty)
        }
    }

    /// A DNS record is the deepest leaf: record → zone → project → folders → org.
    private func deepestRecord(
        _ app: Application, _ fixture: Fixture, folder: OrganizationalUnit
    ) async throws -> IAMNode {
        let project = try await fixture.builder.createProject(name: "Deep", description: "d", ou: folder)
        let zone = DNSZone(name: "deep-\(UUID().uuidString.prefix(8).lowercased()).internal", projectID: project.id!)
        try await zone.save(on: app.db)
        let record = DNSRecord(zoneID: try zone.requireID(), name: "www", type: .cname, value: "web.internal")
        try await record.save(on: app.db)
        return IAMNode(type: .dnsRecord, id: try record.requireID())
    }

    private func authorize(
        _ app: Application, _ user: User, _ node: IAMNode, cache: IAMRequestCache?
    ) async throws -> Bool {
        try await IAMAuthorizer.authorize(
            userID: user.id!, action: "dns:read", node: node,
            context: IAMCheckContext(path: "/api/dns", method: "GET", requestID: "depth-test"),
            state: IAMRequestAuthState(), cache: cache, app: app, db: app.db
        ).allowed
    }

    @Test("The deepest leaf under the deepest supported folder authorizes, cached and uncached")
    func deepestSupportedChainAuthorizes() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "depth-iam")
            let chain = try await makeChain(fixture, count: OrganizationalUnit.maxDepth + 1)
            let bottom = try #require(chain.last)
            #expect(bottom.depth == OrganizationalUnit.maxDepth)
            let record = try await deepestRecord(app, fixture, folder: bottom)

            let resolution = try await IAMResourceTree.resolve(record, on: app.db)
            #expect(resolution.chain.last?.type == .organization)
            #expect(resolution.chain.count == OrganizationalUnit.maxDepth + 1 + OrganizationalUnit.maxNonFolderAncestry)

            #expect(try await authorize(app, fixture.admin, record, cache: nil))
            // Warm the cache with the folder chain first, so the record's walk
            // splices it rather than walking it.
            let cache = IAMRequestCache()
            _ = try await IAMResourceTree.resolve(
                IAMNode(type: .organizationalUnit, id: bottom.id!), cache: cache, on: app.db)
            #expect(try await authorize(app, fixture.admin, record, cache: cache))
        }
    }

    @Test("A chain past the authorization walk fails closed whether or not the cache splices it")
    func overlongChainFailsClosedCachedAndUncached() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "depth-overlong")
            // Rows the API now refuses, written directly: enough folders that
            // the record's chain is one node past IAMResourceTree.maxDepth.
            let folderCount = IAMResourceTree.maxDepth - OrganizationalUnit.maxNonFolderAncestry + 1
            let chain = try await makeChain(fixture, count: folderCount)
            let record = try await deepestRecord(app, fixture, folder: try #require(chain.last))

            let uncached = try await IAMResourceTree.resolve(record, on: app.db)
            #expect(uncached.chain.count == IAMResourceTree.maxDepth)
            #expect(uncached.chain.last?.type != .organization)
            #expect(try await authorize(app, fixture.admin, record, cache: nil) == false)

            // The folder alone fits, so the cache holds a complete chain for it;
            // splicing that under the record must still stop at the cap.
            let cache = IAMRequestCache()
            let folderResolution = try await IAMResourceTree.resolve(
                IAMNode(type: .organizationalUnit, id: chain.last!.id!), cache: cache, on: app.db)
            #expect(folderResolution.chain.last?.type == .organization)
            let spliced = try await IAMResourceTree.resolve(record, cache: cache, on: app.db)
            #expect(spliced.chain == uncached.chain)
            #expect(try await authorize(app, fixture.admin, record, cache: cache) == false)

            // The validator names the first folder past the supported bound.
            let overDepth = try await HierarchyMaintenanceService.findHierarchyIssues(on: app.db)
                .filter { $0.type == "over_depth" }
            #expect(overDepth.map(\.entityId) == [chain[OrganizationalUnit.maxDepth + 1].id!])
            #expect(overDepth.first?.severity == "critical")
            #expect(overDepth.first?.suggestedFix?.contains("/move") == true)
        }
    }
}
