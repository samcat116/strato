import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("S3 access keys", .serialized, .postgresFixture)
struct ObjectStorageKeyTests {
    private typealias Key = ObjectStorageKeyResponse

    private func path(_ space: ObjectStorageSpace, _ more: String = "") throws -> String {
        let fixture = space.fixture
        return "/api/projects/\(try fixture.project.requireID())/object-storage/\(try fixture.site.requireID())/keys"
            + more
    }

    private func create(
        _ space: ObjectStorageSpace, _ name: String = "backup", _ access: String = "read", buckets: [UUID],
        _ more: String = "", token: String? = nil
    ) async throws -> TestingHTTPResponse {
        let ids = buckets.map { "\"\($0)\"" }.joined(separator: ",")
        return try await space.send(
            .POST, try path(space),
            #"{"name":"\#(name)","access":"\#(access)","bucketIds":[\#(ids)]\#(more)}"#, token: token)
    }

    private func key(_ response: TestingHTTPResponse) throws -> Key {
        #expect(response.status == .created, "\(response.body.string)")
        return try response.content.decode(Key.self)
    }

    private func wanted(_ space: ObjectStorageSpace) async throws -> [DesiredObjectKey] {
        try await space.desired().accounts.values.first?.keys.values ?? []
    }

    private func events(_ space: ObjectStorageSpace) async throws -> [AuditEvent] {
        let names = [AuditEventType.objectStorageKeyCreated, .objectStorageKeyRevoked, .objectStorageKeyExpired]
        return try await AuditEvent.query(on: space.fixture.app.db).filter(\.$eventType ~~ names.map(\.rawValue))
            .sort(\.$createdAt).all()
    }

    @Test("A key's secret is shown once, and forgotten once the gateway has the key")
    func lifecycle() async throws {
        try await withObjectStorageSpace { space in
            let database = space.fixture.app.db
            let bucket = try await space.made()
            let response = try await create(space, buckets: [bucket.id])
            #expect(response.headers.cacheControl?.noStore == true)
            let made = try key(response)
            let secret = try #require(made.secretAccessKey)
            #expect((made.status, made.buckets.map(\.name), made.access) == (.pending, ["assets"], .read))
            #expect(made.endpoint == "https://s3.example.com")
            let own = try path(space, "/\(made.id)")
            for path in [own, try path(space)] {
                let shown = try await space.send(.GET, path).body.string
                #expect(shown.contains(made.accessKeyId) && !shown.contains(secret))
            }
            var desired = try await space.desired()
            let order = try #require(desired.accounts.values.first?.keys.values.first)
            #expect((order.accessKey, order.optionalSecretKey) == (made.accessKeyId, secret))
            #expect((order.writes, order.buckets.values, order.hasExpiresAt) == (false, ["assets"], false))
            let secrets = StoredSecret.query(on: database).filter(\.$purpose == .objectStorageAccessKey)
            #expect(try await secrets.copy().all().map(\.encryptedValue).contains(secret) == false)

            try await space.report(desired, key: { $0.lastError = "Out of order" })
            #expect(try await space.send(.GET, own).content.decode(Key.self).lastError == "Out of order")
            #expect(try await wanted(space).first?.optionalSecretKey == secret)
            try await space.report(desired)
            #expect(try await space.send(.GET, own).content.decode(Key.self).status == .ready)
            #expect(try await secrets.copy().count() == 0)
            desired = try await space.desired()
            #expect(desired.accounts.values.first?.keys.values.first?.hasSecretKey == false)

            #expect(try await create(space, buckets: [bucket.id]).status == .conflict)
            #expect(try await space.send(.DELETE, own).status == .accepted)
            #expect(try await space.send(.DELETE, own).status == .accepted)
            // News from before the revocation doesn't mean that it is done.
            try await space.report(desired)
            #expect(try await space.send(.GET, own).content.decode(Key.self).status == .deleting)
            #expect(try await wanted(space).first?.isDeleted == true)
            // Its name is free at once.
            _ = try key(try await create(space, buckets: [bucket.id]))
            try await space.report(try await space.desired())
            #expect(try await space.send(.GET, own).status == .notFound)

            let events = try await events(space)
            #expect(
                events.map(\.eventType) == [
                    "object_storage.key_created", "object_storage.key_revoked", "object_storage.key_created",
                ])
            #expect(events[0].resourceID == made.id.uuidString)
            #expect(
                try !events.contains { try String(decoding: JSONEncoder().encode($0), as: UTF8.self).contains(secret) })
        }
    }

    @Test("Rotating makes another key, and the old one ends after the overlap")
    func rotation() async throws {
        try await withObjectStorageSpace { space in
            let bucket = try await space.made()
            let old = try key(try await create(space, "backup", "readWrite", buckets: [bucket.id]))
            let rotate = try path(space, "/\(old.id)/rotate")
            #expect(try await space.send(.POST, rotate, #"{"overlapHours":721}"#).status == .badRequest)
            let new = try key(try await space.send(.POST, rotate, #"{"overlapHours":2}"#))
            #expect((new.name, new.access, new.buckets.map(\.id)) == ("backup", .readWrite, [bucket.id]))
            #expect(new.accessKeyId != old.accessKeyId && new.secretAccessKey != old.secretAccessKey)
            #expect(new.expiresAt == nil)
            #expect(try await space.send(.POST, rotate, "{}").status == .conflict)
            let replaced = try await space.send(.GET, try path(space, "/\(old.id)")).content.decode(Key.self)
            #expect(replaced.replacedById == new.id)
            let left = try #require(replaced.expiresAt).timeIntervalSinceNow
            #expect((6900...7260).contains(left))
            #expect(try await wanted(space).filter { !$0.isDeleted }.count == 2)

            // The new key leaked, say.
            let last = try key(
                try await space.send(.POST, try path(space, "/\(new.id)/rotate"), #"{"overlapHours":0}"#))
            #expect(try await wanted(space).first { $0.keyID == new.id.uuidString }?.isDeleted == true)

            // The old key's time is over.
            let database = space.fixture.app.db
            try await ObjectStorageKey.query(on: database).filter(\.$id == old.id)
                .set(\.$expiresAt, to: Date().addingTimeInterval(-1)).update()
            await ObjectStorageAuthority.sweep(
                app: space.fixture.app, at: try await ClusterClock.read(on: database))
            #expect(try await wanted(space).filter { !$0.isDeleted }.map(\.keyID) == [last.id.uuidString])
            #expect(try await events(space).last?.eventType == "object_storage.key_expired")
        }
    }

    @Test("A key ends when it was told to, and a bucket's end closes it for every key")
    func ends() async throws {
        try await withObjectStorageSpace { space in
            let buckets = [try await space.made("one-bucket"), try await space.made("two-bucket")]
            #expect(
                try await create(space, buckets: [buckets[0].id], #","expiresAt":"2020-01-01T00:00:00Z""#).status
                    == .badRequest)
            let made = try key(
                try await create(space, buckets: buckets.map(\.id), #","expiresAt":"2126-01-01T00:00:00Z""#))
            var order = try #require(try await wanted(space).first)
            #expect(order.hasExpiresAt && order.buckets.values == ["one-bucket", "two-bucket"])
            try await space.report(try await space.desired())

            _ = try await space.send(.DELETE, "/api/buckets/\(buckets[0].id)")
            #expect(try await create(space, "late", buckets: [buckets[0].id]).status == .conflict)
            try await space.report(try await space.desired())
            // The name may be somebody else's next, so the agent has to hear of it.
            let generation = order.generation
            order = try #require(try await wanted(space).first)
            #expect((order.generation, order.buckets.values) == (generation + 1, ["two-bucket"]))
            let own = try path(space, "/\(made.id)")
            #expect(try await space.send(.GET, own).content.decode(Key.self).status == .pending)
        }
    }

    @Test("A key can do no more than its maker may")
    func permissions() async throws {
        try await withObjectStorageSpace { space in
            let fixture = space.fixture
            let bucket = try await space.made()
            let member = fixture.memberToken
            #expect(try await create(space, buckets: [bucket.id], token: member).status == .forbidden)
            #expect(try await create(space, buckets: [UUID()]).status == .notFound)
            #expect(try await create(space, buckets: []).status == .badRequest)

            // May hand out keys, but only read this bucket's objects.
            let organization = try #require(
                try await Organization.find(fixture.project.$organization.id, on: fixture.app.db))
            let person = try await fixture.builder.createUser(username: "reader", email: "reader@example.com")
            try await fixture.builder.addUserToOrganization(user: person, organization: organization)
            let actions = ["bucket:read", "bucket:readObjects", "objectstorage:createKey", "objectstorage:read"]
            let roleID = UUID()
            try await IAMRoleDefinition(
                id: roleID, name: "key-maker", ownerType: .organization, ownerID: organization.requireID(),
                cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: actions), actions: actions,
                managed: false
            ).save(on: fixture.app.db)
            try await RoleBinding(
                principalType: .user, principalID: person.requireID(), roleID: roleID, nodeType: .project,
                nodeID: fixture.project.requireID()
            ).save(on: fixture.app.db)
            let token = try await person.generateAPIKey(on: fixture.app.db)
            let version = try await PolicySetVersionService.withPolicySetChange(on: fixture.app.db) { db in
                try await PolicySetVersionService.bump(reason: "test role", on: db)
                return try await PolicySetVersionService.current(on: db)
            }
            await fixture.app.cedarPolicySet.rebuild(version: version, on: fixture.app.db)
            #expect(try await create(space, "w", "readWrite", buckets: [bucket.id], token: token).status == .forbidden)
            let made = try key(try await create(space, "r", buckets: [bucket.id], token: token))
            #expect(try await space.send(.DELETE, try path(space, "/\(made.id)"), token: token).status == .forbidden)
            // Rotating takes what making the key would.
            let strong = try key(try await create(space, "w", "readWrite", buckets: [bucket.id]))
            let rotate = try path(space, "/\(strong.id)/rotate")
            #expect(try await space.send(.POST, rotate, "{}", token: token).status == .forbidden)

            let other = try await fixture.builder.createProject(name: "B", description: "", organization: organization)
            try await space.reserve(for: other)
            let foreign = try await space.create("theirs", in: other).content.decode(ObjectStorageBucketResponse.self)
            #expect(try await create(space, "x", buckets: [foreign.id]).status == .notFound)
            let elsewhere = try rotate.replacing(
                "\(fixture.project.requireID())", with: "\(other.requireID())")
            #expect(try await space.send(.POST, elsewhere, "{}").status == .notFound)
        }
    }

    @Test("Giving up the space revokes its keys")
    func accountDeleted() async throws {
        try await withObjectStorageSpace { space in
            let bucket = try await space.made()
            _ = try key(try await create(space, buckets: [bucket.id]))
            _ = try await space.send(.DELETE, "/api/buckets/\(bucket.id)")
            try await space.report(try await space.desired())
            let account = try path(space).replacing("/keys", with: "")
            #expect(try await space.send(.DELETE, account).status == .accepted)
            #expect(try await wanted(space).map(\.isDeleted) == [true])
            #expect(try await create(space, "late", buckets: [bucket.id]).status == .notFound)
            try await space.report(try await space.desired())
            #expect(try await space.send(.GET, account).status == .notFound)
            #expect(try await ObjectStorageKey.query(on: space.fixture.app.db).count() == 0)
            #expect(
                try await StoredSecret.query(on: space.fixture.app.db)
                    .filter(\.$purpose == .objectStorageAccessKey).count() == 0)
        }
    }
}
