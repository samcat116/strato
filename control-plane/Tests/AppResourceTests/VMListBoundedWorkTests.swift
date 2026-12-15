import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// `GET /api/vms` bounds its authorization work (STR-346).
///
/// Candidates are narrowed to the caller's grants before anything is decided,
/// and cursor mode authorizes at most `ListPaging.cursorScanBudget` of them per
/// request, continuing from a keyset position. These pin that the bound holds,
/// that no authorized VM is lost or duplicated across pages, and that nothing
/// unreadable leaks.
@Suite("VM List Bounded Work", .serialized, .postgresFixture)
final class VMListBoundedWorkTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    /// Drives the handler directly, so Fluent's per-request query history
    /// records exactly the list's own work.
    private func list(
        _ app: Application, as user: User, query: String, history: ((Request) -> Void)? = nil
    ) async throws -> VMListPage {
        let req = Request(
            application: app, method: .GET, url: URI(string: "/api/vms?\(query)"), on: app.eventLoopGroup.next())
        req.auth.login(user)
        req.fluent.history.start()
        let page = try await VMController().index(req: req)
        req.fluent.history.stop()
        history?(req)
        return page
    }

    /// Every VM the cursor walk returns, page by page.
    private func walk(
        _ app: Application, as user: User, limit: Int, extra: String = ""
    ) async throws -> (ids: [UUID], pages: [VMListPage]) {
        var ids: [UUID] = []
        var pages: [VMListPage] = []
        var cursor = ""
        for _ in 0..<1000 {
            let page = try await list(
                app, as: user,
                query: "limit=\(limit)&cursor=\(cursor)\(extra)")
            pages.append(page)
            ids += page.items.compactMap(\.id)
            guard let next = page.nextCursor else { return (ids, pages) }
            #expect(next != cursor)
            cursor = next
        }
        Issue.record("cursor walk did not finish")
        return (ids, pages)
    }

    private struct Fixture {
        let organization: Organization
        let readable: Project
        let hidden: Project
        let member: User
    }

    /// A member with viewer on one project, and a second project they cannot
    /// read.
    private func makeFixture(_ app: Application, prefix: String) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "\(prefix) Org")
        let member = try await builder.createUser(
            username: "\(prefix)-member", email: "\(prefix)-member@example.com", isSystemAdmin: false)
        try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
        member.currentOrganizationId = organization.id
        try await member.save(on: app.db)
        let readable = try await builder.createProject(name: "Readable", description: "d", organization: organization)
        let hidden = try await builder.createProject(name: "Hidden", description: "d", organization: organization)
        try await RoleBindingService.grant(
            principalType: .user, principalID: try member.requireID(), role: .viewer,
            nodeType: .project, nodeID: try readable.requireID(), createdBy: nil, on: app.db)
        return Fixture(organization: organization, readable: readable, hidden: hidden, member: member)
    }

    @Test("A cursor walk returns exactly the readable VMs, in order, once each")
    func cursorWalkMatchesTheAuthorizedList() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "vmcur-walk")
            let builder = TestDataBuilder(db: app.db)
            var readableIDs: Set<UUID> = []
            for index in 0..<7 {
                readableIDs.insert(try await builder.createVM(name: "r\(index)", project: fixture.readable).requireID())
                _ = try await builder.createVM(name: "h\(index)", project: fixture.hidden)
            }
            // A role on one VM alone makes that VM readable, and a candidate.
            let directProject = try await builder.createProject(
                name: "Direct", description: "d", organization: fixture.organization)
            let direct = try await builder.createVM(name: "direct", project: directProject)
            _ = try await builder.createVM(name: "direct-sibling", project: directProject)
            try await RoleBindingService.grant(
                principalType: .user, principalID: try fixture.member.requireID(), role: .viewer,
                nodeType: .virtualMachine, nodeID: try direct.requireID(), createdBy: nil, on: app.db)
            readableIDs.insert(try direct.requireID())

            let offset = try await list(app, as: fixture.member, query: "limit=500")
            #expect(offset.total == readableIDs.count)
            #expect(Set(offset.items.compactMap(\.id)) == readableIDs)

            for limit in [1, 3, 500] {
                let walked = try await walk(app, as: fixture.member, limit: limit)
                #expect(walked.ids == offset.items.compactMap(\.id))
                #expect(walked.pages.allSatisfy { $0.total == nil && $0.items.count <= limit })
            }

            // Narrowed to the organization, the same answer.
            let scoped = try await walk(
                app, as: fixture.member, limit: 2, extra: "&organization_id=\(try fixture.organization.requireID())")
            #expect(scoped.ids == offset.items.compactMap(\.id))
        }
    }

    @Test("Sparse readable VMs cost bounded work per request and are not lost")
    func sparseVisibilityIsBoundedPerRequest() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "vmcur-sparse")
            let builder = TestDataBuilder(db: app.db)
            // The member is a viewer on the whole organization, so every VM is
            // a candidate, but a guardrail takes `vm:read` back on the busy
            // project. The one VM they can read is the oldest.
            try await RoleBindingService.grant(
                principalType: .user, principalID: try fixture.member.requireID(), role: .viewer,
                nodeType: .organization, nodeID: try fixture.organization.requireID(), createdBy: nil, on: app.db)
            let survivor = try await builder.createVM(name: "survivor", project: fixture.readable)
            let budget = ListPaging.cursorScanBudget(limit: 1)
            for index in 0..<(budget * 2 + 1) {
                _ = try await builder.createVM(name: "busy-\(index)", project: fixture.hidden)
            }
            _ = try await GuardrailStore.create(
                name: "hide-busy", description: nil, effect: nil,
                node: IAMNode(type: .project, id: try fixture.hidden.requireID()),
                actions: ["vm:read"], principalMatch: .any, resourceMatch: .any, createdBy: nil, on: app.db)
            let version = try await PolicySetVersionService.current(on: app.db)
            await app.cedarPolicySet.rebuild(version: version, on: app.db)

            let walked = try await walk(app, as: fixture.member, limit: 1)
            #expect(walked.ids == [try survivor.requireID()])
            // 2 × budget + 2 candidates at `budget` per request: two empty
            // pages that still hand back a cursor, then the survivor.
            #expect(walked.pages.count == 3)
            #expect(walked.pages.dropLast().allSatisfy { $0.items.isEmpty && $0.nextCursor != nil })
            #expect(walked.pages.last?.nextCursor == nil)

            // Offset mode still reports the exact authorized total.
            let offset = try await list(app, as: fixture.member, query: "limit=50")
            #expect(offset.total == 1)
        }
    }

    @Test("A member with no grants is answered without scanning any VM")
    func memberWithNoReachScansNothing() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "vmcur-none")
            let builder = TestDataBuilder(db: app.db)
            let outsider = try await builder.createUser(
                username: "vmcur-none-outsider", email: "vmcur-none-outsider@example.com", isSystemAdmin: false)
            try await builder.addUserToOrganization(
                user: outsider, organization: fixture.organization, role: "member")
            for index in 0..<20 {
                _ = try await builder.createVM(name: "fleet-\(index)", project: fixture.hidden)
            }

            // The candidate set is empty, so neither mode reads a VM row.
            let req = Request(application: app, method: .GET, url: "/api/vms", on: app.eventLoopGroup.next())
            req.auth.login(outsider)
            #expect(try await VMController.candidateScope(on: req) == .none)
            for query in ["limit=50", "limit=50&cursor="] {
                var vmReads = -1
                let page = try await list(app, as: outsider, query: query) { req in
                    vmReads = req.fluent.history.queries.filter { "\($0)".hasPrefix("query read vms ") }.count
                }
                #expect(page.items.isEmpty)
                #expect(page.nextCursor == nil)
                #expect(vmReads == 0)
            }

            // The member's candidates are their one project, not the fleet.
            let memberReq = Request(
                application: app, method: .GET, url: "/api/vms", on: app.eventLoopGroup.next())
            memberReq.auth.login(fixture.member)
            #expect(
                try await VMController.candidateScope(on: memberReq)
                    == .bounded(projectIDs: [try fixture.readable.requireID()], vmIDs: []))
        }
    }

    @Test("A continuation neither repeats nor skips VMs when newer ones are created mid-walk")
    func continuationIsStableAcrossInserts() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "vmcur-stable")
            let builder = TestDataBuilder(db: app.db)
            var original: [UUID] = []
            for index in 0..<5 {
                original.append(try await builder.createVM(name: "s\(index)", project: fixture.readable).requireID())
            }

            let first = try await list(app, as: fixture.member, query: "limit=2&cursor=")
            let cursor = try #require(first.nextCursor)
            _ = try await builder.createVM(name: "newer", project: fixture.readable)

            var seen = first.items.compactMap(\.id)
            var next: String? = cursor
            while let position = next {
                let page = try await list(app, as: fixture.member, query: "limit=2&cursor=\(position)")
                seen += page.items.compactMap(\.id)
                next = page.nextCursor
            }
            // Newest first, so the walk started after the newer VM's position:
            // it is not in this walk, and every original VM is, once.
            #expect(seen == original.reversed())
        }
    }

    @Test("A malformed cursor is a 400")
    func malformedCursorIsRejected() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "vmcur-bad")
            let token = try await fixture.member.generateAPIKey(on: app.db)
            for cursor in ["garbage", "v1.notanumber.\(UUID())", "v2.1.\(UUID())"] {
                try await app.test(.GET, "/api/vms?cursor=\(cursor)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .badRequest)
                }
            }
            try await app.test(.GET, "/api/vms?cursor=") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                #expect(!res.body.string.contains("\"total\""))
            }
        }
    }

    @Test("Cursor pages enrich only the VMs they return")
    func cursorEnrichmentIsLimitedToTheReturnedPage() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "vmcur-enrich")
            let builder = TestDataBuilder(db: app.db)
            for index in 0..<6 {
                _ = try await builder.createVM(name: "e\(index)", project: fixture.readable)
            }
            var interfaceQueries: [String] = []
            let page = try await list(app, as: fixture.member, query: "limit=2&cursor=") { req in
                interfaceQueries = req.fluent.history.queries.map { "\($0)" }
                    .filter { $0.hasPrefix("query read vm_network_interfaces ") }
            }
            let returned = page.items.compactMap(\.id).map(\.uuidString)
            #expect(returned.count == 2)
            #expect(interfaceQueries.count == 1)
            // Whatever the interface load looks like, it names only the two
            // returned VMs.
            for query in interfaceQueries {
                let named = try await VM.query(on: app.db).all(\.$id).map(\.uuidString)
                    .filter { query.contains($0) }
                #expect(Set(named).isSubset(of: Set(returned)))
            }
        }
    }
}
