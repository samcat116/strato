import AppTestSupport
import Fluent
import Foundation
import SQLKit
import SwiftSCIM
import Testing
import Vapor
import VaporTesting

@testable import App

/// What RFC 7643 and 7644 promise an identity provider, through the HTTP API.
@Suite("SCIM conformance", .serialized, .postgresFixture)
struct SCIMConformanceTests {
    /// An organization and the SCIM token of its directory.
    private struct Directory {
        let app: Application
        let organizationID: UUID
        let token: String

        init(_ app: Application, name: String) async throws {
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(username: "admin-\(name)", email: "admin-\(name)@example.com")
            let organization = try await builder.createOrganization(name: name)
            self.app = app
            organizationID = try organization.requireID()
            token = SCIMToken.generateToken()
            try await SCIMToken(
                organizationID: organizationID, name: "IdP", tokenHash: SCIMToken.hashToken(token),
                tokenPrefix: SCIMToken.extractPrefix(token), createdByID: admin.requireID()
            ).save(on: app.db)
        }

        struct Answer {
            let status: HTTPStatus
            let body: SCIMValue
            let etag: String?

            subscript(key: String) -> SCIMValue? { body[key] }
            var id: String { body["id"]?.stringValue ?? "" }
            var names: [String] {
                (body["Resources"]?.arrayValue ?? []).compactMap {
                    ($0["userName"] ?? $0["displayName"])?.stringValue
                }
            }
        }

        @discardableResult
        func send(
            _ method: HTTPMethod, _ path: String, _ body: String? = nil, headers: [String: String] = [:]
        ) async throws -> Answer {
            var answer: Answer?
            try await app.test(method, "/organizations/\(organizationID)/scim/v2/\(path)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                for (name, value) in headers { req.headers.replaceOrAdd(name: name, value: value) }
                if let body {
                    req.headers.contentType = HTTPMediaType(type: "application", subType: "scim+json")
                    req.body = ByteBuffer(string: body)
                }
            } afterResponse: { res in
                answer = Answer(
                    status: res.status,
                    body: (try? JSONDecoder().decode(SCIMValue.self, from: Data(buffer: res.body))) ?? .null,
                    etag: res.headers.first(name: "ETag"))
            }
            return try #require(answer)
        }

        func addUser(_ username: String, _ rest: String = "") async throws -> Answer {
            try await send(
                .POST, "Users",
                """
                {"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"userName":"\(username)"\(rest)}
                """)
        }

        func patch(_ path: String, _ operations: String, headers: [String: String] = [:]) async throws -> Answer {
            try await send(
                .PATCH, path,
                """
                {"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],"Operations":[\(operations)]}
                """, headers: headers)
        }

        func user(_ answer: Answer) async throws -> User {
            try #require(try await User.find(UUID(uuidString: answer.id), on: app.db))
        }
    }

    private static let email = #","emails":[{"value":"ada@example.com","type":"home","primary":true}]"#

    // MARK: - Adding a person again

    @Test("Someone whom SCIM removed can be added again, as a new account")
    func removedPersonComesBack() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let first = try await directory.addUser("ada", Self.email + #","externalId":"okta-1""#)
            #expect(first.status == .created)
            let old = try await directory.user(first)
            let oldKey = try await old.generateAPIKey(on: app.db)
            let provider = OIDCProvider(
                organizationID: directory.organizationID, name: "IdP", clientID: "c", clientSecret: "s")
            try await provider.save(on: app.db)
            old.linkToOIDCProvider(try provider.requireID(), subject: "okta-1")
            try await old.save(on: app.db)

            // While they are there, their name is taken.
            #expect(try await directory.addUser("ada").status == .conflict)
            #expect(try await directory.send(.DELETE, "Users/\(first.id)").status == .noContent)

            let second = try await directory.addUser("ada", Self.email + #","externalId":"okta-1""#)
            #expect(second.status == .created)
            #expect(second.id != first.id)
            #expect(second["userName"] == .string("ada"))
            #expect(second["externalId"] == .string("okta-1"))

            let gone = try await directory.user(first)
            #expect(gone.username == "removed-\(first.id.lowercased())")
            #expect(gone.disabledAt != nil && !gone.scimActive)
            #expect(gone.oidcSubject == nil && gone.$oidcProvider.id == nil)
            let new = try await directory.user(second)
            #expect(new.disabledAt == nil && new.scimActive)
            #expect(new.email == "ada@example.com")
            #expect(new.oidcSubject == nil)
            #expect(try await APIKey.query(on: app.db).filter(\.$user.$id == new.requireID()).count() == 0)
            try await app.test(.GET, "/api/users/me/passkeys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: oldKey)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await directory.send(.GET, "Users/\(first.id)").status == .notFound)
        }
    }

    @Test("A rename can take the name of someone who was removed")
    func removedNameGoesToSomeoneElse() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let ada = try await directory.addUser("ada", Self.email)
            let bob = try await directory.addUser("bob")
            let rename = #"{"op":"replace","path":"userName","value":"ada"}"#
            #expect(try await directory.patch("Users/\(bob.id)", rename).status == .conflict)
            try await directory.send(.DELETE, "Users/\(ada.id)")
            let renamed = try await directory.patch("Users/\(bob.id)", rename)
            #expect(renamed.status == .ok)
            #expect(renamed["userName"] == .string("ada"))
        }
    }

    @Test(
        "Nobody loses a name that isn't the directory's to give",
        arguments: ["another directory's", "a local account's", "a system admin's", "a deactivated member's"])
    func othersKeepTheirNames(whose: String) async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let other = try await Directory(app, name: "other")
            let id: UUID
            switch whose {
            case "another directory's":
                let user = try await other.addUser("ada", Self.email)
                try await other.send(.DELETE, "Users/\(user.id)")
                id = try await other.user(user).requireID()
            case "a local account's":
                id = try await TestDataBuilder(db: app.db).createUser(username: "ada", email: "ada@example.com")
                    .requireID()
            case "a system admin's":
                let answer = try await directory.addUser("ada", Self.email)
                try await directory.send(.DELETE, "Users/\(answer.id)")
                let user = try await directory.user(answer)
                try await user.makeSystemAdmin(on: app.db)
                id = try user.requireID()
            default:
                let answer = try await directory.addUser("ada", Self.email + #","active":false"#)
                id = try await directory.user(answer).requireID()
            }
            #expect(try await directory.addUser("ada").status == .conflict)
            #expect(try await directory.addUser("someone-else", Self.email).status == .conflict)
            let user = try #require(try await User.find(id, on: app.db))
            #expect(user.username == "ada")
            #expect(user.email == "ada@example.com")
        }
    }

    // MARK: - Names

    @Test("A person's name comes back as it was sent")
    func namesAreKept() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let ada = try await directory.addUser(
                "ada", Self.email + #","name":{"givenName":"Ada","familyName":"Lovelace"}"#)
            #expect(ada["name"] == .object(["givenName": .string("Ada"), "familyName": .string("Lovelace")]))
            #expect(ada["displayName"] == nil)
            #expect(ada["emails"]?.arrayValue?.first?["type"] == .string("home"))
            #expect(try await directory.user(ada).displayName == "Ada Lovelace")

            let married = try await directory.patch(
                "Users/\(ada.id)", #"{"op":"replace","path":"name.familyName","value":"King"}"#)
            #expect(married["name"]?["familyName"] == .string("King"))
            #expect(married["name"]?["givenName"] == .string("Ada"))
            #expect(try await directory.user(ada).displayName == "Ada King")

            let shown = try await directory.patch(
                "Users/\(ada.id)", #"{"op":"add","path":"displayName","value":"Countess"}"#)
            #expect(shown["displayName"] == .string("Countess"))
            #expect(try await directory.user(ada).displayName == "Countess")
            let hidden = try await directory.patch("Users/\(ada.id)", #"{"op":"remove","path":"displayName"}"#)
            #expect(hidden["displayName"] == nil)
            #expect(try await directory.user(ada).displayName == "Ada King")

            let long = String(repeating: "x", count: 257)
            let refused = try await directory.patch(
                "Users/\(ada.id)", #"{"op":"replace","path":"name.honorificPrefix","value":"\#(long)"}"#)
            #expect(refused.status == .badRequest)
        }
    }

    @Test("An account from before names were kept only shows what it has")
    func olderAccounts() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let ada = try await directory.addUser("ada", #","displayName":"Ada""#)
            try await app.db.requireSQL().raw("UPDATE users SET scim_profile = NULL").run()
            let read = try await directory.send(.GET, "Users/\(ada.id)")
            #expect(read["displayName"] == .string("Ada"))
            #expect(read["name"] == nil)
            #expect(read["emails"]?.arrayValue?.first?["type"] == .string("work"))
        }
    }

    @Test("A name that is too long to show is cut, but kept whole")
    func longName() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let given = String(repeating: "g", count: 127), family = String(repeating: "f", count: 200)
            let ada = try await directory.addUser(
                "ada", #","name":{"givenName":"\#(given)","familyName":"\#(family)"}"#)
            #expect(ada["name"]?["familyName"] == .string(family))
            #expect(ada["displayName"] == nil)
            // 128 characters would end in the space.
            #expect(try await directory.user(ada).displayName == given)

            let blank = try await directory.addUser("bob", #","name":{"formatted":" ","givenName":"Bob"}"#)
            #expect(try await directory.user(blank).displayName == "Bob")
        }
    }

    @Test("Filters and sorting see the same display name and email type as the answers")
    func derivedValuesInQueries() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let ada = try await directory.addUser("ada", Self.email)
            _ = try await directory.addUser("bob", #","displayName":"Bob","emails":[{"value":"bob@example.com"}]"#)
            _ = try await directory.addUser(
                "cyd", #","displayName":"ada","emails":[{"value":"cyd@example.com","type":"work"}]"#)

            func find(_ filter: String) async throws -> [String] {
                let query = try #require(filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
                return try await directory.send(.GET, "Users?filter=\(query)").names
            }
            // Strato calls Ada "ada", but the directory never said so.
            #expect(try await find(#"displayName eq "ada""#) == ["cyd"])
            #expect(try await find(#"displayName co "a""#) == ["cyd"])
            #expect(try await find(#"displayName ne "Bob""#) == ["ada", "cyd"])
            #expect(try await find("displayName pr") == ["bob", "cyd"])
            #expect(try await directory.send(.GET, "Users?sortBy=displayName").names == ["bob", "cyd", "ada"])

            #expect(try await find(#"emails[type eq "work"].value eq "ada@example.com""#).isEmpty)
            #expect(try await find(#"emails[type eq "home"].value eq "ada@example.com""#) == ["ada"])
            #expect(try await find(#"emails[type eq "work"].value co "example.com""#) == ["bob", "cyd"])
            #expect(try await find(#"emails[type eq "work"].value ne "cyd@example.com""#) == ["ada", "bob"])
            #expect(try await find(#"emails.value eq "ada@example.com""#) == ["ada"])

            // Someone who changes the name in Strato gives them one that shows.
            let user = try await directory.user(ada)
            user.displayName = "Countess"
            try await user.save(on: app.db)
            #expect(try await find(#"displayName eq "Countess""#) == ["ada"])
        }
    }

    @Test("A new primary email takes the place of the old one")
    func newPrimaryEmail() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            // Strato makes an address up for someone without one.
            for rest in ["", Self.email] {
                let ada = try await directory.addUser("ada\(rest.count)", rest)
                let change =
                    #"{"op":"add","path":"emails","value":[{"value":"new\#(rest.count)@example.com","primary":true}]}"#
                let changed = try await directory.patch("Users/\(ada.id)", change)
                #expect(changed["emails"]?.arrayValue?.count == 1)
                #expect(try await directory.user(ada).email == "new\(rest.count)@example.com")
            }
        }
    }

    // MARK: - Removing

    @Test("What is removed is gone, and what a person can't be without can't be removed")
    func removals() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let ada = try await directory.addUser("ada", Self.email + #","active":false,"externalId":"okta-1""#)
            let path = "Users/\(ada.id)"

            #expect(
                try await directory.send(
                    .PUT, path,
                    #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"userName":"ada"}"#
                )["active"] == .bool(false))

            // A PUT may leave out what it doesn't change.
            #expect(try await directory.send(.GET, path)["externalId"] == .string("okta-1"))
            #expect(try await directory.patch(path, #"{"op":"remove","path":"externalId"}"#)["externalId"] == nil)
            #expect(try await directory.send(.GET, path)["externalId"] == nil)

            for attribute in ["emails", "userName", "active", "urn:ietf:params:scim:schemas:core:2.0:User:userName"] {
                let refused = try await directory.patch(path, #"{"op":"remove","path":"\#(attribute)"}"#)
                #expect(refused.status == .badRequest, "\(attribute)")
                #expect(refused["scimType"] == .string("mutability"), "\(attribute)")
            }
            #expect(try await directory.send(.GET, path)["active"] == .bool(false))
        }
    }

    @Test("A group's external ID can be removed, its name can't")
    func groupRemovals() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let group = try await directory.send(
                .POST, "Groups",
                #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"Ops","externalId":"g1"}"#)
            #expect(group["externalId"] == .string("g1"))
            let path = "Groups/\(group.id)"
            #expect(try await directory.patch(path, #"{"op":"remove","path":"externalId"}"#)["externalId"] == nil)
            let refused = try await directory.patch(path, #"{"op":"remove","path":"displayName"}"#)
            #expect(refused["scimType"] == .string("mutability"))
        }
    }

    // MARK: - What /ServiceProviderConfig promises

    @Test("Schemas list what Strato keeps")
    func schemas() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let list = try await directory.send(.GET, "Schemas")
            let schemas = try #require(list["Resources"]?.arrayValue)
            #expect(schemas.compactMap { $0["name"]?.stringValue } == ["User", "Group"])

            // Everything a person comes back with is in the schema.
            let ada = try await directory.addUser(
                "ada", Self.email + #","displayName":"Ada","externalId":"1","name":{"formatted":"Ada L"}"#)
            let known = (schemas[0]["attributes"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
            let sent = Set(ada.body.objectValue?.keys.map { $0 } ?? [])
            #expect(sent.subtracting(known) == ["schemas", "id", "externalId", "meta"])
            #expect(try await directory.send(.POST, "Schemas", "{}").status == .methodNotAllowed)
        }
    }

    @Test("Lists are sorted as asked")
    func sorting() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            for (username, family) in [("bob", "Adams"), ("Ada", "Zuse"), ("cyd", nil), ("dee", "adams")] {
                _ = try await directory.addUser(username, family.map { #","name":{"familyName":"\#($0)"}"# } ?? "")
            }
            func names(_ query: String) async throws -> [String] {
                try await directory.send(.GET, "Users?\(query)").names
            }
            #expect(try await names("sortBy=userName") == ["Ada", "bob", "cyd", "dee"])
            #expect(try await names("sortBy=userName&sortOrder=descending") == ["dee", "cyd", "bob", "Ada"])
            // Capitals come first, because the schema says that case matters.
            #expect(try await names("sortBy=name.familyName") == ["bob", "Ada", "dee", "cyd"])
            #expect(try await names("sortBy=meta.created&sortOrder=descending&count=1") == ["dee"])
            for column in ["id", "displayName", "emails.value", "active", "externalId", "meta.lastModified"] {
                #expect(try await names("sortBy=\(column)").count == 4)
            }
            #expect(try await directory.send(.GET, "Users?sortBy=shoeSize").status == .badRequest)

            for name in ["b", "a"] {
                try await directory.send(
                    .POST, "Groups",
                    #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"\#(name)"}"#)
            }
            #expect(try await directory.send(.GET, "Groups?sortBy=displayName").names == ["a", "b"])
            #expect(try await directory.send(.GET, "Groups?sortBy=externalId").names.count == 2)
        }
    }

    @Test("Search reads the filter from its body")
    func search() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            for name in ["ada", "bob"] { _ = try await directory.addUser(name) }
            let found = try await directory.send(
                .POST, "Users/.search",
                #"""
                {"schemas":["urn:ietf:params:scim:api:messages:2.0:SearchRequest"],
                 "filter":"userName eq \"bob\"","attributes":["userName"]}
                """#)
            #expect(found.names == ["bob"])
            let keys = found["Resources"]?.arrayValue?.first?.objectValue?.keys.map { $0 } ?? []
            #expect(Set(keys) == ["schemas", "id", "userName"])
        }
    }

    @Test("A change to an older version is refused, also after a change to the members or the external ID")
    func versions() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let ada = try await directory.addUser("ada")
            let group = try await directory.send(
                .POST, "Groups",
                #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"Ops"}"#)
            for (path, change) in [
                ("Groups/\(group.id)", #"{"op":"add","path":"members","value":[{"value":"\#(ada.id)"}]}"#),
                ("Users/\(ada.id)", #"{"op":"add","path":"externalId","value":"okta-1"}"#),
            ] {
                let seen = try #require(try await directory.send(.GET, path).etag)
                #expect(try await directory.send(.GET, path, headers: ["If-None-Match": seen]).status == .notModified)
                let changed = try await directory.patch(path, change, headers: ["If-Match": seen])
                #expect(changed.status == .ok)
                #expect(changed.etag != seen)
                #expect(
                    try await directory.patch(path, change, headers: ["If-Match": seen]).status
                        == .preconditionFailed)
                #expect(
                    try await directory.send(.DELETE, path, headers: ["If-Match": seen]).status
                        == .preconditionFailed)
                #expect(try await directory.send(.GET, path).etag == changed.etag)
                let current = try #require(changed.etag)
                #expect(try await directory.send(.DELETE, path, headers: ["If-Match": current]).status == .noContent)
            }
        }
    }

    /// The processor compares versions before the handler starts, so only the check
    /// under the lock can see the second change.
    @Test(
        "Of two changes to the same version, one is refused", arguments: ["Users", "Groups"],
        ["displayName", "externalId"])
    func simultaneousChanges(endpoint: String, attribute: String) async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            let resource =
                endpoint == "Users"
                ? try await directory.addUser("ada")
                : try await directory.send(
                    .POST, "Groups",
                    #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"Ops"}"#)
            let version = try #require(resource.etag)
            let statuses = try await withThrowingTaskGroup(of: UInt.self) { group in
                for name in ["One", "Two", "Three", "Four"] {
                    group.addTask {
                        try await directory.patch(
                            "\(endpoint)/\(resource.id)",
                            #"{"op":"replace","path":"\#(attribute)","value":"\#(name)"}"#,
                            headers: ["If-Match": version]
                        ).status.code
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(statuses.sorted() == [200, 412, 412, 412])
        }
    }

    /// Another group can take a group's external ID, which changes both, and a deletion
    /// that didn't wait for that would remove a version nobody asked to remove.
    @Test("A deletion waits for a change to the external ID and is then refused", arguments: ["Users", "Groups"])
    func deletionDuringChange(endpoint: String) async throws {
        try await withTestApp(maxConnectionsPerEventLoop: 4) { app in
            let directory = try await Directory(app, name: "acme")
            let resource =
                endpoint == "Users"
                ? try await directory.addUser("ada", #","externalId":"1""#)
                : try await directory.send(
                    .POST, "Groups",
                    #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"Ops","externalId":"1"}"#
                )
            let version = try #require(resource.etag)
            let deletion = try await app.db.transaction { transaction in
                try await SCIMExternalID.lock(organizationID: directory.organizationID, on: transaction)
                let deletion = Task {
                    try await directory.send(
                        .DELETE, "\(endpoint)/\(resource.id)", headers: ["If-Match": version]
                    ).status
                }
                try await waitForLockWaiters(1, on: app.db)
                try await SCIMExternalID.upsert(
                    organizationID: directory.organizationID, resourceType: endpoint == "Users" ? .user : .group,
                    externalId: "1", internalId: UUID(), on: transaction)
                return deletion
            }
            #expect(try await deletion.value == .preconditionFailed)
            #expect(try await directory.send(.GET, "\(endpoint)/\(resource.id)").status == .ok)
        }
    }

    @Test("A body that Strato can't read is the client's mistake")
    func brokenBodies() async throws {
        try await withTestApp { app in
            let directory = try await Directory(app, name: "acme")
            for body in ["{", #"{"schemas":[]}"#, #"{"schemas":[],"userName":7}"#] {
                #expect(try await directory.send(.POST, "Users", body).status == .badRequest)
            }
            // PostgreSQL can't store a NUL character.
            let schema = #""schemas":["urn:ietf:params:scim:schemas:core:2.0:User"]"#
            let named = try await directory.send(
                .POST, "Users", "{\(schema),\"userName\":\"nul\",\"displayName\":\"a\\u0000b\"}")
            #expect(named.status == .badRequest)
            #expect(named["detail"]?.stringValue?.contains("NUL") == true)
            #expect(try await directory.send(.GET, "Users?filter=userName%20eq%20%22a%00b%22").status == .badRequest)
        }
    }
}
