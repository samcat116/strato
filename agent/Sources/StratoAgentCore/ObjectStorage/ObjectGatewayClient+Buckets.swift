import Crypto
import Foundation
import StratoShared

/// Projects' buckets, through the S3 API.
///
/// The account owns its buckets, and only somebody of the account can change
/// them. So each account has a user for Strato, `strato-` and the end of the
/// account's number, whose key the gateway makes and keeps.
extension ObjectGatewayClient {
    // MARK: Strato's user

    static func managerID(of account: DesiredObjectAccount) -> String {
        "\(account.tenant)$strato-\(account.accountID.suffix(17))"
    }

    /// The key of Strato's user in the account, who is made if need be.
    func manager(of account: DesiredObjectAccount) async throws -> S3Credentials {
        guard let manager = try await manager(of: account, orMake: true) else {
            throw ObjectGatewayError.unexpectedAnswer("make a user")
        }
        return manager
    }

    func manager(of account: DesiredObjectAccount, orMake: Bool) async throws -> S3Credentials? {
        struct User: Decodable {
            struct Key: Decodable { let access_key: String, secret_key: String }
            let account_id: String?
            let keys: [Key]
        }
        let id = Self.managerID(of: account)
        let operation = "make a user"
        var response = try await admin("GET", "/user", ["uid": id])
        if Self.errorCode(response) == "NoSuchUser" {
            guard orMake else { return nil }
            response = try await admin(
                "PUT", "/user",
                [
                    "uid": id, "display-name": "strato", "account-id": account.accountID, "account-root": "true",
                    "key-type": "s3", "generate-key": "true",
                ])
        }
        guard response.status == 200 else { throw refusal(response, to: operation) }
        guard let user = try? JSONDecoder().decode(User.self, from: response.body), let key = user.keys.first else {
            throw ObjectGatewayError.unexpectedAnswer(operation)
        }
        guard user.account_id == account.accountID else {
            guard orMake else { return nil }
            throw ObjectGatewayError.foreignUser(id)
        }
        return S3Credentials(accessKey: key.access_key, secretKey: key.secret_key)
    }

    func deleteManager(of account: DesiredObjectAccount) async throws {
        struct User: Decodable { let account_id: String? }
        let id = Self.managerID(of: account)
        let found = try await admin("GET", "/user", ["uid": id])
        if Self.errorCode(found) == "NoSuchUser" { return }
        guard found.status == 200, let user = try? JSONDecoder().decode(User.self, from: found.body) else {
            throw refusal(found, to: "show a user")
        }
        // Somebody else's, which doesn't keep the account from going.
        guard user.account_id == account.accountID else { return }
        let response = try await admin("DELETE", "/user", ["uid": id])
        guard response.status == 200 || Self.errorCode(response) == "NoSuchUser" else {
            throw refusal(response, to: "delete a user")
        }
    }

    // MARK: Buckets

    /// Makes the gateway have the bucket as it is wanted. Repeating it changes
    /// nothing.
    ///
    /// Keys name their buckets, so one that is out of date may be meant for an
    /// earlier bucket of the same name. `mayCreate` is false while there are any.
    func realize(
        _ bucket: DesiredObjectBucket, in account: DesiredObjectAccount, as manager: S3Credentials,
        mayCreate: Bool = true
    ) async throws {
        let existing = try await self.bucket(bucket.name, in: account)
        if let existing, existing.owner != account.accountID { throw ObjectGatewayError.foreignBucket(bucket.name) }
        if bucket.isDeleted {
            if existing != nil { try await delete(bucket, as: manager) }
            return
        }
        if let existing {
            guard existing.object_lock_enabled == bucket.objectLock else {
                throw ObjectGatewayError.otherObjectLock(bucket.name)
            }
        } else {
            guard mayCreate else { throw ObjectGatewayError.keysFirst }
            let response = try await s3(
                "PUT", bucket.name, headers: bucket.objectLock ? ["x-amz-bucket-object-lock-enabled": "true"] : [:],
                as: manager)
            guard response.status == 200 else {
                if Self.errorCode(response) == "BucketAlreadyExists" {
                    throw ObjectGatewayError.foreignBucket(bucket.name)
                }
                throw refusal(response, to: "create a bucket")
            }
        }
        try await setAccess(to: bucket, in: account, as: manager)
        // Object lock turns versions on, for good.
        let versioned = existing?.versioning == "enabled" || (existing == nil && bucket.objectLock)
        if versioned != (bucket.versioning || bucket.objectLock) {
            let status = bucket.versioning ? "Enabled" : "Suspended"
            try await configure(
                bucket, "versioning", "<VersioningConfiguration><Status>\(status)</Status></VersioningConfiguration>",
                as: manager)
        }
        try await setExpiration(of: bucket, as: manager)
    }

    private struct Bucket: Decodable {
        let owner: String
        let versioning: String
        let object_lock_enabled: Bool
    }

    private func bucket(_ name: String, in account: DesiredObjectAccount) async throws -> Bucket? {
        let response = try await admin("GET", "/bucket", ["bucket": "\(account.tenant)/\(name)"])
        guard Self.errorCode(response) != "NoSuchBucket" else { return nil }
        guard response.status == 200 else { throw refusal(response, to: "show a bucket") }
        guard let bucket = try? JSONDecoder().decode(Bucket.self, from: response.body) else {
            throw ObjectGatewayError.unexpectedAnswer("show a bucket")
        }
        return bucket
    }

    /// Not through the Admin Ops API, which can delete the objects too, even
    /// those that object lock protects.
    private func delete(_ bucket: DesiredObjectBucket, as manager: S3Credentials) async throws {
        let response = try await s3("DELETE", bucket.name, as: manager)
        switch Self.errorCode(response) {
        case nil where response.status < 300: return
        case "NoSuchBucket": return
        case "BucketNotEmpty": throw ObjectGatewayError.holdsObjects
        default: throw refusal(response, to: "delete a bucket")
        }
    }

    /// Lists nothing to the public, only the objects themselves can be read.
    /// ACLs that would let more happen are off either way.
    private func setAccess(
        to bucket: DesiredObjectBucket, in account: DesiredObjectAccount, as manager: S3Credentials
    ) async throws {
        let block = { (isPrivate: Bool) in
            "<PublicAccessBlockConfiguration><BlockPublicAcls>true</BlockPublicAcls>"
                + "<IgnorePublicAcls>true</IgnorePublicAcls><BlockPublicPolicy>\(isPrivate)</BlockPublicPolicy>"
                + "<RestrictPublicBuckets>\(isPrivate)</RestrictPublicBuckets></PublicAccessBlockConfiguration>"
        }
        let policy =
            #"{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":"s3:GetObject","#
            + #""Resource":"arn:aws:s3::\#(account.tenant):\#(bucket.name)/*"}]}"#
        let currentPolicy = try await setting(bucket, "policy", as: manager)
        let currentBlock = try await setting(bucket, "publicAccessBlock", as: manager)
        // The gateway refuses a public policy while the block is on. The other
        // way round, the block goes first, as it alone closes the bucket.
        if currentBlock?.contains(block(!bucket.publicRead)) != true {
            // A policy that isn't Strato's must not become effective in between.
            if bucket.publicRead, let currentPolicy, currentPolicy != policy {
                try await configure(bucket, "policy", nil, as: manager)
            }
            try await configure(bucket, "publicAccessBlock", block(!bucket.publicRead), as: manager)
        }
        if bucket.publicRead {
            if currentPolicy != policy { try await configure(bucket, "policy", policy, as: manager) }
        } else if currentPolicy != nil {
            try await configure(bucket, "policy", nil, as: manager)
        }
    }

    /// A rule that is right stays: the gateway starts over with a bucket whose
    /// rules are set again.
    private func setExpiration(of bucket: DesiredObjectBucket, as manager: S3Credentials) async throws {
        let days = bucket.hasExpirationDays ? bucket.expirationDays : nil
        let noncurrentDays = bucket.hasNoncurrentExpirationDays ? bucket.noncurrentExpirationDays : nil
        let current = try await setting(bucket, "lifecycle", as: manager)
        guard days != nil || noncurrentDays != nil else {
            if current != nil { try await configure(bucket, "lifecycle", nil, as: manager) }
            return
        }
        if let current, Self.isOnlyRule(in: current, days: days, noncurrentDays: noncurrentDays) { return }
        let rule = [
            "<ID>\(Self.ruleID(days, noncurrentDays))</ID>",
            "<Filter><Prefix></Prefix></Filter><Status>Enabled</Status>",
            days.map { "<Expiration><Days>\($0)</Days></Expiration>" },
            noncurrentDays.map {
                "<NoncurrentVersionExpiration><NoncurrentDays>\($0)</NoncurrentDays></NoncurrentVersionExpiration>"
            },
        ].compactMap { $0 }.joined()
        try await configure(
            bucket, "lifecycle", "<LifecycleConfiguration><Rule>\(rule)</Rule></LifecycleConfiguration>", as: manager)
    }

    private static func ruleID(_ days: Int32?, _ noncurrentDays: Int32?) -> String {
        "strato-\(days ?? 0)-\(noncurrentDays ?? 0)"
    }

    /// Whether a bucket's rules are the one that Strato sets, for all objects.
    /// Gateways write the same rule in different ways, but with the same values.
    static func isOnlyRule(in lifecycle: String, days: Int32?, noncurrentDays: Int32?) -> Bool {
        var expected = ["Rule/ID": ruleID(days, noncurrentDays), "Rule/Status": "Enabled"]
        expected["Rule/Expiration/Days"] = days.map { "\($0)" }
        expected["Rule/NoncurrentVersionExpiration/NoncurrentDays"] = noncurrentDays.map { "\($0)" }
        let values = XMLValues(Data(lifecycle.utf8))?.values ?? []
        return values.count == expected.count && values.allSatisfy { expected[$0.path] == $0.text }
    }

    /// Nil if the bucket has no such setting.
    private func setting(
        _ bucket: DesiredObjectBucket, _ name: String, as manager: S3Credentials
    ) async throws -> String? {
        let response = try await s3("GET", bucket.name, [name: ""], as: manager)
        if response.status == 200 { return String(decoding: response.body, as: UTF8.self) }
        let code = Self.errorCode(response)
        guard response.status == 404, let code, code.hasPrefix("NoSuch"), code != "NoSuchBucket" else {
            throw refusal(response, to: "show a bucket's \(name)")
        }
        return nil
    }

    private func configure(
        _ bucket: DesiredObjectBucket, _ name: String, _ value: String?, as manager: S3Credentials
    ) async throws {
        let response = try await s3(
            value == nil ? "DELETE" : "PUT", bucket.name, [name: ""], body: Data((value ?? "").utf8), as: manager)
        guard response.status < 300 else { throw refusal(response, to: "set a bucket's \(name)") }
    }

    // MARK: Emptying

    /// Where the next page starts.
    struct EmptyingProgress: Sendable, Equatable {
        fileprivate var markers: [String: String] = [:]
        /// Objects that the gateway didn't delete, which object lock protects.
        fileprivate(set) var kept = 0
        /// Whether it has been through all versions of objects.
        fileprivate var isAtUploads = false
    }

    /// Deletes up to a thousand versions of objects, or some unfinished uploads
    /// after those. Returns nil when it has been through the whole bucket.
    func deletePage(
        of bucket: DesiredObjectBucket, from progress: EmptyingProgress, as manager: S3Credentials
    ) async throws -> EmptyingProgress? {
        if progress.isAtUploads {
            guard try await abortUploads(to: bucket, as: manager) else { return progress }
            guard progress.kept == 0 else { throw ObjectGatewayError.lockedObjects(progress.kept) }
            return nil
        }
        let listing = try await list(bucket, "versions", from: progress.markers, as: manager)
        var progress = progress
        // XML has no way to write some characters, so names with those go one by
        // one.
        let (single, together) = (
            listing.items.filter { !Self.fitsXML($0.key) }, listing.items.filter { Self.fitsXML($0.key) }
        )
        for item in single {
            let response = try await s3("DELETE", bucket.name, ["versionId": item.id], object: item.key, as: manager)
            if Self.errorCode(response) == "AccessDenied" {
                progress.kept += 1
            } else if response.status >= 300 {
                throw refusal(response, to: "delete an object")
            }
        }
        if !together.isEmpty {
            let objects = together.map {
                "<Object><Key>\(Self.escaped($0.key))</Key><VersionId>\(Self.escaped($0.id))</VersionId></Object>"
            }
            let response = try await s3(
                "POST", bucket.name, ["delete": ""],
                body: Data("<Delete><Quiet>true</Quiet>\(objects.joined())</Delete>".utf8), as: manager)
            guard response.status == 200 else { throw refusal(response, to: "delete objects") }
            let answer = String(decoding: response.body, as: UTF8.self)
            let locked = answer.ranges(of: "<Code>AccessDenied</Code>").count
            guard answer.ranges(of: "<Error>").count == locked else {
                throw ObjectGatewayError.unexpectedAnswer("delete objects")
            }
            progress.kept += locked
        }
        if let next = listing.next {
            guard next != progress.markers else { throw ObjectGatewayError.unexpectedAnswer("list objects") }
            progress.markers = next
        } else {
            progress.isAtUploads = true
        }
        return progress
    }

    /// Unfinished uploads take space too, but aren't listed as objects. Aborts up
    /// to a hundred, and returns whether those were the last.
    private func abortUploads(to bucket: DesiredObjectBucket, as manager: S3Credentials) async throws -> Bool {
        let listing = try await list(bucket, "uploads", from: ["max-uploads": "100"], as: manager)
        for upload in listing.items {
            let response = try await s3("DELETE", bucket.name, ["uploadId": upload.id], object: upload.key, as: manager)
            guard response.status < 300 || Self.errorCode(response) == "NoSuchUpload" else {
                throw refusal(response, to: "abort an upload")
            }
        }
        return listing.next == nil || listing.items.isEmpty
    }

    private func list(
        _ bucket: DesiredObjectBucket, _ what: String, from markers: [String: String], as manager: S3Credentials
    ) async throws -> ObjectListing {
        let response = try await s3(
            "GET", bucket.name, markers.merging([what: "", "encoding-type": "url"]) { $1 }, as: manager)
        guard response.status == 200 else { throw refusal(response, to: "list objects") }
        guard let listing = ObjectListing(response.body) else {
            throw ObjectGatewayError.unexpectedAnswer("list objects")
        }
        return listing
    }

    private static func fitsXML(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            $0.value >= 32 && $0.value & 0xFFFE != 0xFFFE || [9, 10, 13].contains($0.value)
        }
    }

    static func escaped(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            switch scalar {
            case "&", "<", ">", "\"", "'": "&#\(scalar.value);"
            case _ where scalar.value < 32: "&#\(scalar.value);"
            default: String(scalar)
            }
        }.joined()
    }

    // MARK: Requests

    private func s3(
        _ method: String, _ bucket: String, _ query: [String: String] = [:], object: String? = nil,
        headers: [String: String] = [:], body: Data = Data(), as manager: S3Credentials
    ) async throws -> ObjectGatewayHTTPResponse {
        if method != "GET", await !mayChange() { throw ObjectGatewayError.superseded }
        var headers = headers
        if !body.isEmpty { headers["content-md5"] = Data(Insecure.MD5.hash(data: body)).base64EncodedString() }
        // The admin address, as that is where agents reach the gateway. The
        // bucket is in the path, which takes no name of its own.
        return try await signed(
            method, at: adminEndpoint, path: "/\(bucket)" + (object.map { "/\($0)" } ?? ""), query: query,
            headers: headers, body: body, credentials: manager)
    }
}
