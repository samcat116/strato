import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

/// A gateway with buckets and keys, for as much of S3 as Strato uses.
final class BucketGateway: ObjectGatewayTransport {
    struct Bucket {
        var versioning = "off"
        var objectLock = false
        var settings: [String: String] = [:]
        /// Versions of objects.
        var objects: [String] = []
        var locked: Set<String> = []
        var uploads: [String] = []
    }

    struct State {
        var users: Set<String> = []
        /// What was asked for to make each user.
        var orders: [String: [String: String]] = [:]
        var policies: [String: String] = [:]
        var roles: [String: (trust: String, policy: String?)] = [:]
        var issuers: Set<String> = []
        var givesTemporaryCredentials = true
        /// The account that they are in.
        var usersAccount = "RGW00000000000000001"
        var buckets: [String: Bucket] = [:]
        /// What it says is in buckets. Nil when it can't tell.
        var sizes: [String: Int64]? = [:]
        /// The usage log. Without one, the administrator may not see it.
        var log: String?
        var pageSize = 2
        var changes: [String] = []
    }

    let accounts = ScriptedGateway()
    let state = Mutex(State())
    let onDelete: @Sendable () -> Void

    init(onDelete: @escaping @Sendable () -> Void = {}) { self.onDelete = onDelete }

    func close() async {}

    func send(_ request: ObjectGatewayHTTPRequest) async throws -> ObjectGatewayHTTPResponse {
        let url = try #require(URLComponents(string: request.url))
        let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let answer: (Int, String)
        switch url.path {
        case "/admin/user" where query["uid"] != nil:
            answer = state.withLock { state in
                let id = query["uid"]!
                if request.method == "PUT" {
                    state.users.insert(id)
                    state.orders[id] = query
                }
                guard state.users.contains(id) else { return (404, #"{"Code":"NoSuchUser"}"#) }
                if request.method == "DELETE" {
                    state.users.remove(id)
                    state.policies[id] = nil
                    state.changes.append("DELETE user")
                }
                let key = state.orders[id]?["access-key"] ?? "MK"
                return (
                    200,
                    #"{"account_id":"\#(state.usersAccount)","keys":[{"access_key":"\#(key)","secret_key":"MS"}]}"#
                )
            }
        case "/admin/bucket" where query["uid"] != nil:
            #expect(query["uid"] == "k3mt9$strato-00000000000000001" && query["stats"] == "true")
            answer = state.withLock {
                guard let sizes = $0.sizes else { return (500, #"{"Code":"InternalError"}"#) }
                let buckets = sizes.sorted { $0.key < $1.key }.map {
                    #"{"bucket":"\#($0.key)","owner":"RGW00000000000000001","usage":{"rgw.main":{"size":1,"size_actual":\#($0.value),"#
                        + #""num_objects":2},"rgw.multimeta":{"size":1,"size_actual":27,"num_objects":1}}}"#
                }
                return (200, "[\(buckets.joined(separator: ","))]")
            }
        case "/admin/usage":
            #expect(query["uid"] == "RGW00000000000000001" && query["show-entries"] == "False")
            answer = state.withLock {
                $0.log.map { (200, #"{"summary":[\#($0)]}"#) } ?? (403, #"{"Code":"AccessDenied"}"#)
            }
        case "/admin/bucket":
            answer = state.withLock {
                guard let bucket = $0.buckets[String(query["bucket"]!.dropFirst("k3mt9/".count))] else {
                    return (404, #"{"Code":"NoSuchBucket"}"#)
                }
                return (
                    200,
                    #"{"owner":"RGW00000000000000001","versioning":"\#(bucket.versioning)","#
                        + #""object_lock_enabled":\#(bucket.objectLock)}"#
                )
            }
        case "/" where request.method == "POST":
            #expect(request.headers["authorization"]?.contains("Credential=MK/") == true)
            let isSTS = request.headers["authorization"]?.contains("/sts/") == true
            #expect(isSTS || request.headers["authorization"]?.contains("/iam/") == true)
            answer = state.withLock {
                guard isSTS else { return Self.iam(request, &$0) }
                return $0.givesTemporaryCredentials
                    ? (200, Self.session) : (400, "<Error><Code>InvalidArgument</Code></Error>")
            }
        case "/" where request.headers["x-amz-security-token"] != nil:
            #expect(request.headers["authorization"]?.contains("Credential=TK/") == true)
            answer = (200, "")
        case "/",
            _ where url.path.hasPrefix("/admin/"):
            return try await accounts.send(request)
        default:
            #expect(request.headers["authorization"]?.contains("Credential=MK/") == true)
            if request.method == "POST" { onDelete() }
            answer = state.withLock { Self.s3(request, String(url.path.dropFirst()), query, &$0) }
        }
        return ObjectGatewayHTTPResponse(
            status: answer.0, server: "Ceph Object Gateway (tentacle)", body: Data(answer.1.utf8))
    }

    static let session = """
        <GetSessionTokenResponse><GetSessionTokenResult><Credentials><AccessKeyId>TK</AccessKeyId>\
        <Expiration>2026-12-29T07:37:03.427564454Z</Expiration><SecretAccessKey>TS</SecretAccessKey>\
        <SessionToken>TT</SessionToken></Credentials></GetSessionTokenResult></GetSessionTokenResponse>
        """

    private static func roles(_ values: [String: String], _ state: inout State) -> (Int, String)? {
        let missing = (404, "<Error><Code>NoSuchEntity</Code></Error>")
        let escaped = { (text: String) in text.replacing("\"", with: "&quot;") }
        switch values["Action"] {
        case "ListRoles":
            let names = state.roles.keys.map { "<member><RoleName>k3mt9$\($0)</RoleName></member>" }
            return (200, "<ListRolesResult>\(names.joined())</ListRolesResult>")
        case "ListOpenIDConnectProviders":
            return (200, state.issuers.map { "<member><Arn>\($0)</Arn></member>" }.joined())
        case "CreateOpenIDConnectProvider":
            let name = values["Url"]!.replacing("https://", with: "")
            state.issuers.insert("arn:aws:iam::RGW00000000000000001:oidc-provider/\(name)")
        case "DeleteOpenIDConnectProvider": state.issuers.remove(values["OpenIDConnectProviderArn"]!)
        case "CreateRole": state.roles[values["RoleName"]!] = (values["AssumeRolePolicyDocument"]!, nil)
        default:
            guard let name = values["RoleName"] else { return nil }
            guard let role = state.roles[name] else { return missing }
            switch values["Action"] {
            case "GetRole":
                return (200, "<AssumeRolePolicyDocument>\(escaped(role.trust))</AssumeRolePolicyDocument>")
            case "GetRolePolicy":
                return role.policy.map { (200, "<PolicyDocument>\(escaped($0))</PolicyDocument>") } ?? missing
            case "UpdateAssumeRolePolicy": state.roles[name]?.trust = values["PolicyDocument"]!
            case "PutRolePolicy": state.roles[name]?.policy = values["PolicyDocument"]
            case "DeleteRolePolicy":
                guard role.policy != nil else { return missing }
                state.roles[name]?.policy = nil
            case "DeleteRole":
                guard role.policy == nil else { return (409, "<Error><Code>DeleteConflict</Code></Error>") }
                state.roles[name] = nil
            default: return (400, "")
            }
        }
        return (200, "")
    }

    private static func iam(_ request: ObjectGatewayHTTPRequest, _ state: inout State) -> (Int, String) {
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: request.body, as: UTF8.self)
        let values = Dictionary(uniqueKeysWithValues: form.queryItems!.map { ($0.name, $0.value ?? "") })
        let action = values["Action"]!
        if !action.hasPrefix("Get"), !action.hasPrefix("List") { state.changes.append(action) }
        if let answer = roles(values, &state) { return answer }
        let id = "k3mt9$" + values["UserName"]!
        switch values["Action"] {
        case "PutUserPolicy": state.policies[id] = values["PolicyDocument"]
        case "DeleteUserPolicy": state.policies[id] = nil
        default:
            guard let policy = state.policies[id] else { return (404, "<Error><Code>NoSuchEntity</Code></Error>") }
            return (200, "<PolicyDocument>\(policy.replacing("\"", with: "&quot;"))</PolicyDocument>")
        }
        return (200, "")
    }

    private static func s3(
        _ request: ObjectGatewayHTTPRequest, _ name: String, _ query: [String: String], _ state: inout State
    ) -> (Int, String) {
        let body = String(decoding: request.body, as: UTF8.self)
        let setting = ["policy", "publicAccessBlock", "lifecycle", "versioning"].first { query[$0] != nil }
        if request.method != "GET" { state.changes.append("\(request.method) \(setting ?? name)") }
        if let upload = query["uploadId"], let slash = name.firstIndex(of: "/") {
            state.buckets[String(name[..<slash])]?.uploads.removeAll { "u-\($0)" == upload }
            return (204, "")
        }
        guard var bucket = state.buckets[name] else {
            guard request.method == "PUT", setting == nil else {
                return (404, "<Error><Code>NoSuchBucket</Code></Error>")
            }
            let locks = request.headers["x-amz-bucket-object-lock-enabled"] == "true"
            state.buckets[name] = Bucket(versioning: locks ? "enabled" : "off", objectLock: locks)
            return (200, "")
        }
        defer { if state.buckets[name] != nil { state.buckets[name] = bucket } }
        switch (request.method, setting) {
        case ("GET", let setting?):
            return bucket.settings[setting].map { (200, $0) } ?? (404, "<Error><Code>NoSuchThing</Code></Error>")
        case ("PUT", "policy"?)
        where bucket.settings["publicAccessBlock"]?.contains("<BlockPublicPolicy>true") == true:
            return (403, "<Error><Code>AccessDenied</Code></Error>")
        case ("PUT", "versioning"?): bucket.versioning = body.contains("Enabled") ? "enabled" : "suspended"
        case ("PUT", let setting?): bucket.settings[setting] = body
        case ("DELETE", let setting?): bucket.settings[setting] = nil
        case ("DELETE", nil):
            guard bucket.objects.isEmpty else { return (409, "<Error><Code>BucketNotEmpty</Code></Error>") }
            state.buckets[name] = nil
        case ("GET", nil) where query["uploads"] != nil:
            let page = bucket.uploads.prefix(state.pageSize)
            let items = page.map { "<Upload><Key>\($0)</Key><UploadId>u-\($0)</UploadId></Upload>" }.joined()
            let next =
                bucket.uploads.count > page.count
                ? "<NextKeyMarker>\(page.last!)</NextKeyMarker><IsTruncated>true</IsTruncated>" : ""
            return (200, "<ListMultipartUploadsResult>\(next)\(items)</ListMultipartUploadsResult>")
        case ("GET", nil):
            let rest = bucket.objects.sorted().filter { $0 > query["key-marker"] ?? "" }
            let page = rest.prefix(state.pageSize)
            let items = page.map { "<Version><Key>\($0)</Key><VersionId>v-\($0)</VersionId></Version>" }.joined()
            let next =
                rest.count > page.count
                ? "<NextKeyMarker>\(page.last!)</NextKeyMarker><IsTruncated>true</IsTruncated>" : ""
            return (200, "<ListVersionsResult>\(next)\(items)</ListVersionsResult>")
        case ("POST", nil):
            let named = bucket.objects.filter { body.contains("<Key>\($0)</Key><VersionId>v-\($0)</VersionId>") }
            bucket.objects.removeAll { named.contains($0) && !bucket.locked.contains($0) }
            let refused = named.filter(bucket.locked.contains).map { _ in "<Error><Code>AccessDenied</Code></Error>" }
            return (200, "<DeleteResult>\(refused.joined())</DeleteResult>")
        default: return (200, "")
        }
        return (200, "")
    }
}

extension DesiredObjectStorage {
    private static let testGatewayID = UUID()

    /// A gateway with one account, which holds these.
    static func test(
        buckets: [DesiredObjectBucket] = [], keys: [DesiredObjectKey] = [], roles: [DesiredObjectRole] = [],
        accountDeleted: Bool = false, identityIssuer: String? = nil
    ) -> DesiredObjectStorage {
        DesiredObjectStorage(
            gatewayId: testGatewayID, generation: 1, endpoint: "https://s3.example.com",
            adminEndpoint: "http://10.0.0.9:7480", accessKey: "AK", secretKey: "very-secret", clusterId: "cluster-1",
            accounts: [
                DesiredObjectAccount(
                    accountId: "RGW00000000000000001", tenant: "k3mt9", name: "strato-p", generation: 1,
                    maxBytes: 1 << 30, isDeleted: accountDeleted, buckets: buckets, keys: keys, roles: roles)
            ], identityIssuer: identityIssuer)
    }
}

@Suite("Managing projects' buckets")
struct ObjectStorageBucketTests {
    private let clock = ManualClock()
    private let id = UUID()

    private func bucket(
        generation: Int64 = 1, isDeleted: Bool = false, objectLock: Bool = false, versioning: Bool = false,
        publicRead: Bool = false, days: Int32? = nil, noncurrentDays: Int32? = nil, emptying: Int64? = nil
    ) -> DesiredObjectBucket {
        DesiredObjectBucket(
            bucketId: id, name: "assets", generation: generation, isDeleted: isDeleted, objectLock: objectLock,
            versioning: versioning, publicRead: publicRead, expirationDays: days,
            noncurrentExpirationDays: noncurrentDays, emptying: emptying)
    }

    /// What the manager says about the bucket once it has acted on this.
    private func report(
        _ manager: ObjectStorageManager, _ bucket: DesiredObjectBucket
    ) async throws -> ObservedObjectBucket {
        await manager.apply(.test(buckets: [bucket]))
        await manager.settle()
        return try #require(await manager.observed?.accounts.values.first?.buckets.values.first)
    }

    @Test("A bucket is made, changed and deleted, and one that is right is left alone")
    func lifecycle() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        var report = try await report(manager, bucket(days: 30))
        #expect(report == ObservedObjectBucket(bucketId: id.uuidString, generation: 1))
        #expect(gateway.state.withLock { $0.users } == ["k3mt9$strato-00000000000000001"])
        let made = try #require(gateway.state.withLock { $0.buckets["assets"] })
        #expect(made.versioning == "off")
        #expect(made.settings["policy"] == nil)
        #expect(made.settings["publicAccessBlock"]?.contains("<BlockPublicPolicy>true") == true)
        #expect(made.settings["lifecycle"]?.contains("<Expiration><Days>30</Days>") == true)

        let changes = gateway.state.withLock { $0.changes }
        clock.advance(by: ObjectStorageManager.accountInterval)
        _ = try await self.report(manager, bucket(days: 30))
        #expect(gateway.state.withLock { $0.changes } == changes)

        report = try await self.report(
            manager, bucket(generation: 2, versioning: true, publicRead: true, noncurrentDays: 7))
        #expect(report.generation == 2 && !report.hasLastError)
        let open = try #require(gateway.state.withLock { $0.buckets["assets"] })
        #expect(open.versioning == "enabled")
        #expect(open.settings["policy"]?.contains(#""arn:aws:s3::k3mt9:assets/*""#) == true)
        #expect(open.settings["lifecycle"]?.contains("<NoncurrentDays>7</NoncurrentDays>") == true)
        #expect(open.settings["lifecycle"]?.contains("<Expiration>") == false)

        _ = try await self.report(manager, bucket(generation: 3))
        let closed = try #require(gateway.state.withLock { $0.buckets["assets"] })
        #expect(closed.versioning == "suspended")
        #expect(Set(closed.settings.keys) == ["publicAccessBlock"])
        #expect(
            gateway.state.withLock {
                $0.changes.suffix(4) == [
                    "PUT publicAccessBlock", "DELETE policy", "PUT versioning", "DELETE lifecycle",
                ]
            })

        report = try await self.report(manager, bucket(generation: 4, isDeleted: true))
        #expect(report == ObservedObjectBucket(bucketId: id.uuidString, generation: 4))
        #expect(gateway.state.withLock { $0.buckets.isEmpty })
        await manager.apply(.test(buckets: [], accountDeleted: true))
        await manager.settle()
        #expect(gateway.state.withLock { $0.users.isEmpty })
        await manager.stop()
    }

    @Test("A bucket with objects isn't deleted, and nothing deletes them unasked")
    func notEmpty() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, bucket())
        gateway.state.withLock { $0.buckets["assets"]?.objects = ["a"] }
        let refused = try await report(manager, bucket(generation: 2, isDeleted: true))
        #expect(refused.holdsObjects && !refused.hasLastError)
        #expect(gateway.state.withLock { $0.buckets["assets"]?.objects } == ["a"])
        await manager.stop()
    }

    @Test("Emptying goes page by page, once for each request")
    func emptying() async throws {
        // Each page takes longer than one look has for it.
        let clock = clock
        let gateway = BucketGateway { clock.advance(by: ObjectStorageManager.emptyingTime) }
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, bucket())
        gateway.state.withLock { $0.buckets["assets"]?.objects = ["a", "b", "c", "d", "e"] }
        gateway.state.withLock { $0.buckets["assets"]?.uploads = ["f", "g", "h"] }
        var looks = 0
        while try await !report(manager, bucket(emptying: 1)).hasEmptied {
            looks += 1
            try #require(looks < 5)
        }
        #expect(gateway.state.withLock { $0.buckets["assets"]?.objects.isEmpty } == true)
        #expect(gateway.state.withLock { $0.buckets["assets"]?.uploads.isEmpty } == true)

        // The control plane may not have heard yet that it is over.
        gateway.state.withLock { $0.buckets["assets"]?.objects = ["new"] }
        clock.advance(by: .seconds(61))
        #expect(try await report(manager, bucket(emptying: 1)).emptied == 1)
        #expect(gateway.state.withLock { $0.buckets["assets"]?.objects } == ["new"])

        gateway.state.withLock { $0.buckets["assets"]?.objects = ["kept", "new"] }
        gateway.state.withLock { $0.buckets["assets"]?.locked = ["kept"] }
        _ = try await report(manager, bucket(emptying: 2))
        let outcome = try await report(manager, bucket(emptying: 2))
        #expect(outcome.emptied == 2)
        #expect(outcome.emptyingError.contains("still protects 1 version of"))
        #expect(gateway.state.withLock { $0.buckets["assets"]?.objects } == ["kept"])
        await manager.stop()
    }

    @Test("What is in buckets is measured every five minutes")
    func usage() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        #expect(try await !report(manager, bucket()).hasUsage)
        func look(after time: Duration) async throws -> ObservedObjectAccount {
            clock.advance(by: time)
            _ = try await report(manager, bucket())
            return try #require(await manager.observed?.accounts.values.first)
        }
        gateway.state.withLock { $0.sizes = ["assets": 1000, "leaving": 500] }
        #expect(try await look(after: .seconds(61)).usage.bytes == 0)
        var account = try await look(after: ObjectStorageManager.usageInterval)
        #expect((account.usage.bytes, account.usage.objects, account.usage.hasTraffic) == (1554, 6, false))
        #expect(account.buckets.values.first?.usage == ObservedObjectBucketUsage(bytes: 1027, objects: 3))

        // An empty log means that none is kept.
        gateway.state.withLock { $0.log = "" }
        #expect(try await !look(after: ObjectStorageManager.usageInterval).usage.hasTraffic)
        gateway.state.withLock {
            $0.log = #"""
                {"categories":[
                {"category":"get_obj","ops":3,"bytes_sent":300,"bytes_received":1},
                {"category":"list_bucket","ops":1,"bytes_sent":20,"bytes_received":0},
                {"category":"get_bucket_policy","ops":9,"bytes_sent":900,"bytes_received":0}]}
                """#
        }
        account = try await look(after: ObjectStorageManager.usageInterval)
        #expect(
            account.usage.traffic == ObservedObjectAccountTraffic(requests: 4, receivedBytes: 1, sentBytes: 320))

        // What is known stays, with its time, and the bucket isn't in trouble.
        gateway.state.withLock { $0.sizes = nil }
        let later = try await look(after: ObjectStorageManager.usageInterval)
        #expect(later == account)
        await manager.stop()
    }

    @Test("Only requests about objects count as clients' traffic")
    func traffic() {
        for name in ["get_obj", "multi_object_delete", "list_bucket", "init_multipart", "list_bucket_multiparts"] {
            #expect(ObjectGatewayClient.isAboutObjects(name))
        }
        for name in ["put_bucket_object_lock", "get_lifecycle", "create_bucket", "list_buckets", "put_role_policy"] {
            #expect(!ObjectGatewayClient.isAboutObjects(name))
        }
    }

    @Test("What others changed on a bucket is put right, without opening it further on the way")
    func drift() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, bucket(days: 30))
        // The rule keeps its name, and says something else.
        gateway.state.withLock {
            let rule = $0.buckets["assets"]?.settings["lifecycle"]
            $0.buckets["assets"]?.settings["lifecycle"] = rule?.replacing("<Days>30<", with: "<Days>1<")
            $0.buckets["assets"]?.settings["policy"] = "anyone may do anything"
        }
        _ = try await report(manager, bucket(generation: 2, publicRead: true, days: 30))
        let state = gateway.state.withLock { $0 }
        #expect(state.changes.suffix(4) == ["DELETE policy", "PUT publicAccessBlock", "PUT policy", "PUT lifecycle"])
        #expect(state.buckets["assets"]?.settings["lifecycle"]?.contains("<Days>30<") == true)
        await manager.stop()
    }

    @Test("Only the very rule that Strato sets is left as it is")
    func rules() {
        func isRight(_ rules: String, _ days: Int32? = 30, _ noncurrentDays: Int32? = nil) -> Bool {
            ObjectGatewayClient.isOnlyRule(
                in: "<LifecycleConfiguration xmlns=\"s3\">\(rules)</LifecycleConfiguration>", days: days,
                noncurrentDays: noncurrentDays)
        }
        let start = "<Rule><ID>strato-30-0</ID><Status>Enabled</Status><Expiration><Days>30</Days></Expiration>"
        #expect(isRight(start + "<Filter><Prefix/></Filter></Rule>"))
        #expect(isRight(start + "<Prefix></Prefix></Rule>"))
        #expect(!isRight(start + "<Filter><Prefix>logs/</Prefix></Filter></Rule>"))
        #expect(!isRight(start + "<Filter><Prefix> </Prefix></Filter></Rule>"))
        #expect(!isRight(start + "<Filter><Prefix>&#10;</Prefix></Filter></Rule>"))
        #expect(isRight(start.replacing("><", with: ">\n  <") + "\n  <Filter>\n    <Prefix/>\n  </Filter>\n</Rule>\n"))
        #expect(!isRight(start + "</Rule>" + start + "</Rule>"))
        #expect(!isRight(start.replacing("Enabled", with: "Disabled") + "</Rule>"))
        #expect(!isRight(start + "</Rule>", 30, 7))
        #expect(!isRight(""))
    }

    @Test("An account goes without a user of the same name who isn't its own")
    func foreignUser() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, bucket())
        gateway.state.withLock { $0.usersAccount = "RGW00000000000000002" }
        await manager.apply(.test(buckets: [], accountDeleted: true))
        await manager.settle()
        #expect(await manager.observed?.accounts.values.first?.hasLastError == false)
        #expect(gateway.state.withLock { $0.users.count } == 1)
        await manager.stop()
    }

    @Test("A bucket that Strato didn't make is left alone")
    func foreign() async throws {
        let gateway = BucketGateway()
        gateway.state.withLock { $0.buckets["assets"] = .init(objectLock: true) }
        let manager = ObjectStorageManager(gateway, clock: clock)
        #expect(try await report(manager, bucket()).lastError.contains("another object lock setting"))
        #expect(gateway.state.withLock { $0.changes.isEmpty })
        await manager.stop()
    }

    @Test("Names in listings are decoded when the gateway says that it encoded them")
    func listing() throws {
        let versions = """
            <?xml version="1.0"?><ListVersionsResult><IsTruncated>true</IsTruncated><EncodingType>url</EncodingType>\
            <NextKeyMarker>a%2Bb</NextKeyMarker><NextVersionIdMarker>v1</NextVersionIdMarker>\
            <Version><Key>a%2Bb</Key><VersionId>v1</VersionId><Owner><ID>x</ID></Owner></Version>\
            <DeleteMarker><Key>%01</Key><VersionId>null</VersionId></DeleteMarker></ListVersionsResult>
            """
        let listing = try #require(ObjectListing(Data(versions.utf8)))
        #expect(listing.items == [.init(key: "a+b", id: "v1"), .init(key: "\u{1}", id: "null")])
        #expect(listing.next == ["key-marker": "a+b", "version-id-marker": "v1"])
        let uploads =
            "<ListMultipartUploadsResult><Upload><Key>a%2Bb &amp; c</Key><UploadId>u</UploadId></Upload>"
            + "<IsTruncated>false</IsTruncated></ListMultipartUploadsResult>"
        #expect(ObjectListing(Data(uploads.utf8))?.items == [.init(key: "a%2Bb & c", id: "u")])
        #expect(ObjectListing(Data("<html></html>".utf8)) == nil)
        #expect(ObjectListing(Data("<ListVersionsResult><IsTruncated>true".utf8)) == nil)
    }
}

@Suite("Buckets on a Ceph Object Gateway", .serialized, .enabled(if: RealGateway.settings != nil))
struct RealBucketTests {
    /// Every kind of name that needs care somewhere on the way.
    private static let names = [
        "plain", "a b+c%2B&<>'\"", "dir/../up//x", "é/日本", "tab\tline\ncr\r", "\u{1}control", "\u{FFFE}", "?q=1#f",
    ]

    private func put(
        _ key: String, in bucket: DesiredObjectBucket, _ client: ObjectGatewayClient, _ manager: S3Credentials,
        headers: [String: String] = [:]
    ) async throws {
        let response = try await client.signed(
            "PUT", at: client.endpoint, path: "/\(bucket.name)/\(key)", query: [:], headers: headers,
            body: Data("hello".utf8), credentials: manager)
        #expect(response.status == 200, "\(key.debugDescription): \(String(decoding: response.body, as: UTF8.self))")
    }

    private func empty(
        _ bucket: DesiredObjectBucket, _ client: ObjectGatewayClient, _ manager: S3Credentials
    ) async throws {
        var progress: ObjectGatewayClient.EmptyingProgress? = .init()
        while let current = progress {
            progress = try await client.deletePage(of: bucket, from: current, as: manager)
        }
    }

    @Test("A bucket of a real gateway, from its making to its end")
    func lifecycle() async throws {
        try await RealGateway.withAccount { gateway, client, account, manager in
            var bucket = DesiredObjectBucket(
                bucketId: UUID(), name: "b-\(UUID().uuidString.lowercased())", generation: 1, expirationDays: 30)
            func realize() async throws {
                try await client.realize(bucket, in: account, as: manager)
                try await client.realize(bucket, in: account, as: manager)
            }
            func anonymous() async throws -> Int {
                try await gateway.transport.send(
                    ObjectGatewayHTTPRequest(
                        method: "GET", url: "\(gateway.url)/\(account.tenant):\(bucket.name)/plain", headers: [:],
                        body: Data())
                ).status
            }
            try await realize()
            let rules = try await client.signed(
                "GET", at: client.endpoint, path: "/\(bucket.name)", query: ["lifecycle": ""], credentials: manager)
            #expect(
                ObjectGatewayClient.isOnlyRule(
                    in: String(decoding: rules.body, as: UTF8.self), days: 30, noncurrentDays: nil))
            for name in Self.names { try await put(name, in: bucket, client, manager) }
            #expect(try await anonymous() == 403)
            bucket.versioning = true
            bucket.publicRead = true
            bucket.optionalExpirationDays = nil
            bucket.optionalNoncurrentExpirationDays = 7
            try await realize()
            #expect(try await anonymous() == 200)
            // Older versions and delete markers have to go as well.
            for name in Self.names { try await put(name, in: bucket, client, manager) }
            _ = try await client.signed(
                "DELETE", at: client.endpoint, path: "/\(bucket.name)/plain", query: [:], credentials: manager)
            _ = try await client.signed(
                "POST", at: client.endpoint, path: "/\(bucket.name)/unfinished+%", query: ["uploads": ""],
                credentials: manager)
            // Two versions of each, with five bytes that count as 4 KiB, and the
            // upload. The gateway doesn't count the delete marker.
            let usage = try await client.usage(of: account)
            #expect(usage.account.bytes >= Int64(Self.names.count * 2 * 4096))
            #expect(usage.account.objects == Int64(Self.names.count * 2 + 1))
            #expect(usage.buckets[bucket.name]?.bytes == usage.account.bytes)
            bucket.publicRead = false
            bucket.versioning = false
            bucket.optionalNoncurrentExpirationDays = nil
            try await realize()
            #expect(try await anonymous() == 403)

            bucket.isDeleted = true
            await #expect(throws: ObjectGatewayError.holdsObjects) {
                try await client.realize(bucket, in: account, as: manager)
            }
            try await empty(bucket, client, manager)
            try await realize()
        }
    }

    @Test("More objects than fit on a page")
    func pages() async throws {
        try await RealGateway.withAccount { _, client, account, manager in
            var bucket = DesiredObjectBucket(
                bucketId: UUID(), name: "b-\(UUID().uuidString.lowercased())", generation: 1, versioning: true)
            try await client.realize(bucket, in: account, as: manager)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for worker in 0..<8 {
                    group.addTask { [bucket] in
                        for index in 0..<130 { try await put("o \(worker)+\(index)", in: bucket, client, manager) }
                    }
                }
                try await group.waitForAll()
            }
            try await empty(bucket, client, manager)
            bucket.isDeleted = true
            try await client.realize(bucket, in: account, as: manager)
        }
    }

    @Test("Object lock holds against Strato too")
    func objectLock() async throws {
        try await RealGateway.withAccount { _, client, account, manager in
            var bucket = DesiredObjectBucket(
                bucketId: UUID(), name: "b-\(UUID().uuidString.lowercased())", generation: 1, objectLock: true,
                versioning: true)
            try await client.realize(bucket, in: account, as: manager)
            try await client.realize(bucket, in: account, as: manager)
            let until = Date().addingTimeInterval(6)
            try await put(
                "kept", in: bucket, client, manager,
                headers: [
                    "x-amz-object-lock-mode": "COMPLIANCE",
                    "x-amz-object-lock-retain-until-date": until.formatted(.iso8601),
                ])
            try await put("free", in: bucket, client, manager)
            await #expect(throws: ObjectGatewayError.lockedObjects(1)) { try await empty(bucket, client, manager) }
            try await Task.sleep(for: .seconds(7))
            try await empty(bucket, client, manager)
            bucket.isDeleted = true
            try await client.realize(bucket, in: account, as: manager)
        }
    }
}
