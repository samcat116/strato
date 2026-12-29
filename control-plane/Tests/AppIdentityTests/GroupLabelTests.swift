import AppTestSupport
import Fluent
import Foundation
import SwiftSCIM
import Testing
import Vapor
import VaporTesting

@testable import App

/// Labels on groups, which everyone and everything in the group carries (#2003).
@Suite("Group labels", .serialized, .postgresFixture)
struct GroupLabelTests {
    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let group: App.Group
        /// API keys by name: `admin`, and people with one permission each.
        let tokens: [String: String]
        let users: [String: User]

        var groups: String { "/api/organizations/\(organization.id!)/groups" }
        var path: String { "\(groups)/\(group.id!)" }

        func send(
            _ method: HTTPMethod, _ path: String, as name: String = "admin", _ body: [String: MetadataValue]? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: tokens[name]!)
                if let body {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: try JSONEncoder().encode(body))
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func labels() async throws -> [String: String]? {
            try await App.Group.find(group.id, on: app.db)?.labels
        }
    }

    fileprivate enum MetadataValue: Encodable, ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral {
        case text(String)
        case pairs([String: String])
        init(stringLiteral value: String) { self = .text(value) }
        init(dictionaryLiteral elements: (String, String)...) {
            self = .pairs(Dictionary(uniqueKeysWithValues: elements))
        }
        func encode(to encoder: any Encoder) throws {
            switch self {
            case .text(let text): try text.encode(to: encoder)
            case .pairs(let pairs): try pairs.encode(to: encoder)
            }
        }
    }

    private func withFixture(synced: Bool = false, _ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Org")
            let organizationID = try organization.requireID()
            var tokens: [String: String] = [:]
            var users: [String: User] = [:]
            for (name, permission) in [
                ("admin", "admin"), ("labeler", "label:manage"), ("manager", "group:manage"), ("reader", nil),
            ] {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization)
                if let permission {
                    let policy = AccessPolicy(
                        organizationID: organizationID, name: name, effect: .allow, permissions: [permission])
                    try await policy.create(on: app.db)
                    try await AccessPolicyStore.insertNames(
                        of: policy,
                        .init(
                            who: [.user(user.requireID())],
                            places: [IAMNode(type: .organization, id: organizationID)]), on: app.db)
                }
                users[name] = user
                tokens[name] = try await user.generateAPIKey(on: app.db)
            }
            let group = App.Group(
                name: "Payments", description: "", organizationID: organizationID, scimProvisioned: synced)
            try await group.save(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, group: group, tokens: tokens,
                    users: users))
        }
    }

    @Test("Changing a group's labels takes the label permission, and nothing else does")
    func permission() async throws {
        try await withFixture { fixture in
            let labels: [String: MetadataValue] = ["labels": ["team": "payments"]]
            #expect(try await fixture.send(.PUT, fixture.path, as: "reader", labels).status == .forbidden)
            #expect(try await fixture.send(.PUT, fixture.path, as: "manager", labels).status == .forbidden)
            #expect(try await fixture.labels() == [:])

            let labeled = try await fixture.send(.PUT, fixture.path, as: "labeler", labels)
            #expect(try labeled.content.decode(GroupResponse.self).labels == ["team": "payments"])
            #expect(
                try await fixture.send(.PUT, fixture.path, as: "labeler", ["name": "X", "labels": [:]]).status
                    == .forbidden)

            // Whoever manages groups renames it with its labels as they are, but
            // can't make a labeled one.
            let renamed = try await fixture.send(
                .PUT, fixture.path, as: "manager",
                ["name": "Billing", "labels": ["team": "payments"], "annotations": ["note": "x"]])
            #expect(renamed.status == .ok)
            let new: [String: MetadataValue] = ["name": "New", "description": "", "labels": ["team": "search"]]
            #expect(try await fixture.send(.POST, fixture.groups, as: "manager", new).status == .forbidden)
            #expect(try await fixture.send(.POST, fixture.groups, new).status == .ok)

            let found = try await fixture.send(.GET, "\(fixture.groups)?filter=label:team%3Dpayments")
            #expect(try found.content.decode([GroupResponse].self).map(\.name) == ["Billing"])
        }
    }

    @Test("Each change of a group's labels is recorded")
    func history() async throws {
        try await withFixture { fixture in
            for value in ["payments", "search"] {
                _ = try await fixture.send(.PUT, fixture.path, as: "labeler", ["labels": .pairs(["team": value])])
            }
            let path = "/api/organizations/\(fixture.organization.id!)/label-changes?resourceType=group"
            let changes = try await fixture.send(.GET, path).content.decode(PagedResponse<LabelChangeResponse>.self)
            #expect(changes.items.map(\.newValue) == ["search", "payments"])
            #expect(changes.items.map(\.oldValue) == ["payments", nil])
            #expect(changes.items.allSatisfy { $0.resourceName == "Payments" && $0.actorName == "labeler" })
        }
    }

    @Test("A synced group can be labeled, and a sync leaves its labels alone")
    func sync() async throws {
        try await withFixture(synced: true) { fixture in
            let labeled = try await fixture.send(.PUT, fixture.path, ["labels": ["team": "payments"]])
            #expect(labeled.status == .ok)

            let handler = GroupSCIMHandler(db: fixture.app.db, organizationID: fixture.organization.id!)
            let id = try fixture.group.requireID().uuidString
            let context = SCIMRequestContext(
                auth: .anonymous, baseURL: URL(string: "http://localhost:8080/scim/v2")!,
                request: SCIMRequest(method: .PUT, path: "/Groups"))
            _ = try await handler.replace(id: id, with: SCIMGroup(displayName: "Billing"), context: context)
            #expect(try await fixture.labels() == ["team": "payments"])
            #expect(try await App.Group.find(fixture.group.id, on: fixture.app.db)?.name == "Billing")
        }
    }

    @Test("The list of members says which labels each carries, and from which groups")
    func carriedLabels() async throws {
        try await withFixture { fixture in
            let reader = try fixture.users["reader"]!.requireID()
            let elsewhere = try await fixture.builder.createOrganization(name: "Elsewhere")
            for (name, organization, labels) in [
                ("Oncall", fixture.organization, ["team": "payments", "shift": "night"]),
                ("Search", fixture.organization, ["team": "search"]),
                ("Foreign", elsewhere, ["team": "foreign"]),
            ] {
                let group = App.Group(name: name, description: "", organizationID: try organization.requireID())
                group.labels = labels
                try await group.save(on: fixture.app.db)
                try await group.addMember(reader, on: fixture.app.db)
            }
            fixture.group.labels = ["team": "payments"]
            try await fixture.group.save(on: fixture.app.db)
            try await fixture.group.addMember(reader, on: fixture.app.db)

            func carried(as name: String) async throws -> [String: [CarriedLabel]?] {
                let members = try await fixture.send(
                    .GET, "/api/organizations/\(fixture.organization.id!)/members", as: name
                ).content.decode([OrganizationMemberResponse].self)
                return Dictionary(uniqueKeysWithValues: members.map { ($0.username, $0.labels) })
            }
            let seen = try await carried(as: "admin")
            let labels = try #require(seen["reader"] ?? nil)
            #expect(labels.map { "\($0.key)=\($0.value)" } == ["shift=night", "team=payments", "team=search"])
            #expect(labels.map { $0.groups.map(\.name) } == [["Oncall"], ["Oncall", "Payments"], ["Search"]])
            #expect(seen["admin"] ?? nil == [])
            // Names of groups are for those who may read groups.
            #expect(try await carried(as: "reader")["reader"] == .some(nil))
        }
    }
}
