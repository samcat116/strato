import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct BucketCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bucket", abstract: "Manage S3 buckets and the access keys for them.",
        discussion: "A project needs space at a site first. See 'strato object-storage reserve'.",
        subcommands: [
            List.self, Get.self, Create.self, Update.self, Empty.self, Delete.self, Key.self,
            LabelsCommand<BucketMetadataTarget>.self,
        ], defaultSubcommand: List.self)

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "List buckets.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Filter by project id.", transform: listFilterID) var project: String?
        var tableColumns: [String]? {
            ["id", "name", "siteId", "status", "usage.bytes", "usage.objects", "versioning", "publicRead", "lastError"]
        }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listBuckets(
                    query: .init(filter: filters.query, projectId: project, limit: limit, offset: offset)
                ).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Show one bucket.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Bucket id.") var id: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getBucket(path: .init(bucketId: id)).ok.body.json
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Create a bucket.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: ObjectStorageCommand.Place
        @OptionGroup var metadata: NewMetadataOptions
        @OptionGroup var wait: ObjectStorageWait
        @Argument(help: "3 to 63 lowercase letters, digits and hyphens. Unique in the organization at the site.")
        var name: String
        @Flag(name: .long, help: "Keep replaced and deleted versions of objects.") var versioning = false
        @Flag(name: .long, help: "Let clients protect objects from deletion. Keeps versioning on, for good.")
        var objectLock = false
        @Flag(name: .long, help: "Let anyone read objects whose name they know. Takes the publish permission.")
        var publicRead = false
        @Option(name: .long, help: "Delete objects after this many days.") var expirationDays: Int?
        @Option(name: .long, help: "Delete replaced and deleted versions after this many days.")
        var noncurrentExpirationDays: Int?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let bucket = try await client.createBucket(
                body: .json(
                    .init(
                        name: name, projectId: place.project(global), siteId: place.site,
                        objectLock: objectLock ? true : nil, versioning: versioning ? true : nil,
                        publicRead: publicRead ? true : nil, expirationDays: expirationDays,
                        noncurrentExpirationDays: noncurrentExpirationDays, labels: metadata.labels,
                        annotations: metadata.annotations))
            ).ok.body.json
            return try await wait.settled(bucket, client)
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Change a bucket's settings.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var wait: ObjectStorageWait
        @Argument(help: "Bucket id.") var id: String
        @Flag(name: .long, inversion: .prefixedNo, help: "Keep replaced and deleted versions of objects.")
        var versioning: Bool?
        @Flag(name: .long, inversion: .prefixedNo, help: "Let anyone read objects whose name they know.")
        var publicRead: Bool?
        @Option(name: .long, help: "Delete objects after this many days. 0 keeps them.") var expirationDays: Int?
        @Option(name: .long, help: "Delete replaced and deleted versions after this many days. 0 keeps them.")
        var noncurrentExpirationDays: Int?
        func validate() throws {
            guard versioning != nil || publicRead != nil || expirationDays != nil || noncurrentExpirationDays != nil
            else { throw ValidationError("Name at least one setting to change.") }
        }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let bucket = try await client.updateBucket(
                path: .init(bucketId: id),
                body: .json(
                    .init(
                        versioning: versioning, publicRead: publicRead, expirationDays: expirationDays,
                        noncurrentExpirationDays: noncurrentExpirationDays))
            ).ok.body.json
            return try await wait.settled(bucket, client)
        }
    }

    struct Empty: APIResultCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete everything in a bucket: objects, their versions and unfinished uploads.",
            discussion: "This can't be undone. 'strato bucket get' shows isEmptying until it is over.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Bucket id.") var id: String
        @Option(name: .long, help: "The bucket's name, to confirm that this is the one to empty.") var confirm: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let bucket = try await client.getBucket(path: .init(bucketId: id)).ok.body.json
            guard bucket.name == confirm else {
                throw CLIError.config("The bucket's name is '\(bucket.name)', not '\(confirm)'. Nothing was deleted.")
            }
            return try await client.emptyBucket(path: .init(bucketId: id)).accepted.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete an empty bucket.",
            discussion: "A bucket with objects stays, and 'strato bucket get' then shows deletionError.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Bucket id.") var id: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.deleteBucket(path: .init(bucketId: id)).accepted.body.json
        }
    }

    struct Key: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage S3 access keys.",
            subcommands: [KeyList.self, KeyGet.self, KeyCreate.self, KeyRotate.self, KeyRevoke.self])
    }

    struct KeyList: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List a project's access keys at a site.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: ObjectStorageCommand.Place
        var tableColumns: [String]? { ["id", "name", "accessKeyId", "access", "status", "expiresAt", "lastError"] }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listObjectStorageKeys(
                path: .init(projectID: place.project(global), siteId: place.site)
            ).ok.body.json
        }
    }

    struct KeyGet: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Show one access key.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: ObjectStorageCommand.Place
        @Argument(help: "Key id.") var id: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getObjectStorageKey(
                path: .init(projectID: place.project(global), siteId: place.site, keyId: id)
            ).ok.body.json
        }
    }

    /// When a new key ends.
    struct Expiry: ParsableArguments {
        @Option(name: .long, help: "ISO 8601 timestamp from which the key is refused.") var expiresAt: String?

        func validate() throws { _ = try date }
        var date: Date? { get throws { try expiresAt.map(checkedInternetDate) } }
    }

    struct KeyCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Create an access key for some of a project's buckets.",
            discussion: "Prints the secret, which can't be shown again. The key works once its status is ready.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: ObjectStorageCommand.Place
        @OptionGroup var expiry: Expiry
        @Argument(help: "Name, unique among the project's keys at the site.") var name: String
        @Option(name: .long, help: "Id of a bucket that the key opens. Repeat for more.") var bucket: [String]
        @Flag(name: .long, help: "Let the key write and delete objects too.") var write = false
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createObjectStorageKey(
                path: .init(projectID: place.project(global), siteId: place.site),
                body: .json(
                    .init(
                        name: name, access: write ? .readWrite : .read, bucketIds: bucket, expiresAt: expiry.date))
            ).created.body.json
        }
    }

    struct KeyRotate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "rotate", abstract: "Replace an access key with a new one that can do the same.",
            discussion: "Prints the new secret, which can't be shown again.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: ObjectStorageCommand.Place
        @OptionGroup var expiry: Expiry
        @Argument(help: "Key id.") var id: String
        @Option(name: .long, help: "How long the old key keeps working. 0 revokes it at once.") var overlapHours = 24
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.rotateObjectStorageKey(
                path: .init(projectID: place.project(global), siteId: place.site, keyId: id),
                body: .json(.init(overlapHours: overlapHours, expiresAt: expiry.date))
            ).created.body.json
        }
    }

    struct KeyRevoke: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "revoke", abstract: "Revoke an access key.",
            discussion: "The key works until the gateway has forgotten it. Then it is no longer listed.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: ObjectStorageCommand.Place
        @Argument(help: "Key id.") var id: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let answer = try await client.revokeObjectStorageKey(
                path: .init(projectID: place.project(global), siteId: place.site, keyId: id))
            if case .noContent = answer { return ["status": "completed", "keyId": id] }
            return try await ["status": answer.accepted.body.json.status.rawValue, "keyId": id]
        }
    }
}

struct ObjectStorageWait: ParsableArguments {
    @Flag(name: .long, help: "Return immediately instead of waiting until the gateway has the bucket as wanted.")
    var noWait = false

    func settled(
        _ bucket: Components.Schemas.Bucket, _ client: any APIProtocol
    ) async throws -> Components.Schemas.Bucket {
        var bucket = bucket
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(120)
        while !noWait, bucket.status == .pending {
            guard clock.now < deadline else {
                throw CLIError.timedOut("Still waiting for the bucket. See 'strato bucket get \(bucket.id)'.")
            }
            try await clock.sleep(for: .seconds(1))
            bucket = try await client.getBucket(path: .init(bucketId: bucket.id)).ok.body.json
        }
        if !noWait, bucket.status == .error {
            throw CLIError.operationFailed(
                kind: "bucket \(bucket.name)", message: bucket.lastError ?? "See 'strato bucket get \(bucket.id)'.")
        }
        return bucket
    }
}
