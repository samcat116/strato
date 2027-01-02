import CryptoExtras
import Foundation
import Logging
import NIOCore
import NIOPosix
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Managing VMs' roles on an S3 gateway")
struct ObjectStorageRoleTests {
    private static let issuer = "https://strato.example.com/api/public/identity"
    private let clock = ManualClock()
    private let id = UUID()
    private var name: String { "vm-\(id.uuidString.lowercased())" }

    private func role(
        generation: Int64 = 1, spiffeID: String? = "spiffe://strato.local/vm/1", reads: [String] = ["assets"],
        writes: [String] = []
    ) -> DesiredObjectRole {
        DesiredObjectRole(roleId: id, generation: generation, spiffeId: spiffeID, reads: reads, writes: writes)
    }

    private func report(
        _ manager: ObjectStorageManager, _ roles: [DesiredObjectRole], buckets: [String] = ["assets"],
        issuer: String? = issuer, accountDeleted: Bool = false
    ) async throws -> ObservedObjectAccount {
        let buckets = buckets.map { DesiredObjectBucket(bucketId: UUID(), name: $0, generation: 1) }
        var desired = DesiredObjectStorage.test(
            buckets: accountDeleted ? [] : buckets, roles: roles, accountDeleted: accountDeleted,
            identityIssuer: issuer)
        desired.managesServiceRoles = true
        await manager.apply(desired)
        await manager.settle()
        return try #require(await manager.observed?.accounts.values.first)
    }

    @Test("A role trusts one VM alone, opens its buckets, and goes")
    func lifecycle() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        let done = { (generation: Int64) in
            [ObservedObjectRole(roleId: self.id.uuidString, generation: generation)]
        }
        #expect(try await report(manager, [role()]).roles.values == done(1))
        var made = try #require(gateway.state.withLock { $0.roles }[name])
        let host = "strato.example.com/api/public/identity"
        #expect(gateway.state.withLock { $0.issuers } == ["arn:aws:iam::RGW00000000000000001:oidc-provider/\(host)"])
        #expect(made.trust.contains(#""\#(host):sub":"spiffe://strato.local/vm/1""#))
        #expect(made.trust.contains(#""\#(host):aud":"strato-object-storage""#))
        #expect(made.policy?.contains(#""arn:aws:s3::k3mt9:assets/*""#) == true)
        #expect(made.policy?.contains("PutObject") == false)

        let changes = gateway.state.withLock { $0.changes }
        clock.advance(by: ObjectStorageManager.accountInterval)
        _ = try await report(manager, [role()])
        #expect(gateway.state.withLock { $0.changes } == changes)

        #expect(try await report(manager, [role(generation: 2, writes: ["logs"])]).roles.values == done(2))
        made = try #require(gateway.state.withLock { $0.roles }[name])
        #expect(made.policy?.components(separatedBy: "s3:PutObject\"").count == 2)
        #expect(made.policy?.contains(#""arn:aws:s3::k3mt9:logs/*""#) == true)

        #expect(try await report(manager, [role(generation: 3, reads: [])]).roles.values == done(3))
        #expect(gateway.state.withLock { $0.roles.isEmpty })
        await manager.stop()
    }

    @Test("A role that isn't wanted goes, and one of nobody else's does not")
    func leftover() async throws {
        let gateway = BucketGateway()
        gateway.state.withLock {
            $0.roles = ["vm-gone": ("", "old"), "somebody": ("", nil)]
            $0.issuers = ["arn:aws:iam::RGW00000000000000001:oidc-provider/old.example.com"]
        }
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, [role()])
        #expect(Set(gateway.state.withLock { $0.roles }.keys) == [name, "somebody"])
        let issuers = gateway.state.withLock { $0.issuers }
        #expect(issuers.count == 2)
        #expect(issuers.contains("arn:aws:iam::RGW00000000000000001:oidc-provider/old.example.com"))
        let account = try #require(DesiredObjectStorage.test().accounts.values.first)
        #expect(issuers.contains(ObjectGatewayClient.providerARN(Self.issuer, in: account)))
        // The VM is gone.
        _ = try await report(manager, [])
        #expect(Array(gateway.state.withLock { $0.roles }.keys) == ["somebody"])
        #expect(gateway.state.withLock { $0.issuers } == issuers)
        await manager.stop()
    }

    @Test("A smaller issuer set leaves existing registrations alone")
    func sharedProviders() async throws {
        let gateway = BucketGateway()
        let settings = DesiredObjectStorage.test()
        let account = try #require(settings.accounts.values.first)
        let manager = S3Credentials(accessKey: "MK", secretKey: "MS")
        let client = ObjectGatewayClient(
            endpoint: settings.endpoint, adminEndpoint: settings.adminEndpoint, administrator: manager,
            transport: gateway)
        let second = "https://strato.example.com/api/public/identity-v2"
        let both: Set<String> = [Self.issuer, second]
        let added = try await client.ensureIssuers(both, in: account, as: manager)
        let providers = Set(both.map { ObjectGatewayClient.providerARN($0, in: account) })
        #expect(added == providers)
        let repeated = try await client.ensureIssuers(both, in: account, as: manager)
        #expect(repeated.isEmpty)
        try await client.ensureIssuers([Self.issuer], in: account, as: manager)
        try await client.ensureIssuers([], in: account, as: manager)
        #expect(gateway.state.withLock { $0.issuers } == providers)
        let changes = gateway.state.withLock { $0.changes }
        #expect(changes == ["CreateOpenIDConnectProvider", "CreateOpenIDConnectProvider"])
    }

    @Test("A v5 sync revokes VM access without pruning service roles until authority returns")
    func legacySync() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        var service = DesiredObjectRole(
            roleId: UUID(), generation: 1, spiffeId: nil, reads: ["assets"], writes: [])
        service.serviceAccountSubjects.values = ["spiffe://strato.local/ci/build"]
        _ = try await report(manager, [role(), service])
        let bucket = DesiredObjectBucket(bucketId: UUID(), name: "assets", generation: 1)
        let legacy = DesiredObjectStorage.test(buckets: [bucket], roles: [], identityIssuer: Self.issuer)
        #expect(!legacy.hasManagesServiceRoles)
        await manager.apply(legacy)
        await manager.settle()
        let key = service.gatewayName
        #expect(gateway.state.withLock { $0.roles[key] != nil && $0.roles[name] == nil })
        var upgraded = legacy
        upgraded.managesServiceRoles = true
        await manager.apply(upgraded)
        await manager.settle()
        #expect(gateway.state.withLock { $0.roles.isEmpty })
        await manager.stop()
    }

    @Test("Service roles bind each local subject, issuer and storage audience without changing VM access")
    func serviceRole() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        let subjects = ["spiffe://strato.local/ci/build", "spiffe://strato.local/ci/test"]
        var service = DesiredObjectRole(
            roleId: UUID(), generation: 1, spiffeId: nil, reads: ["assets"], writes: ["logs"])
        service.serviceAccountSubjects.values = subjects
        _ = try await report(manager, [role(), service])
        let vm = try #require(gateway.state.withLock { $0.roles }[name])
        let made = try #require(gateway.state.withLock { $0.roles }[service.gatewayName])
        #expect(made.policy?.contains("arn:aws:s3::k3mt9:logs/*") == true)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(made.trust.utf8)) as? [String: Any])
        let statements = try #require(json["Statement"] as? [[String: Any]])
        #expect(statements.count == subjects.count)
        let host = "strato.example.com/api/public/identity"
        for (statement, subject) in zip(statements, subjects) {
            let principal = try #require(statement["Principal"] as? [String: [String]])
            #expect(principal["Federated"] == ["arn:aws:iam::RGW00000000000000001:oidc-provider/\(host)"])
            let conditions = try #require(statement["Condition"] as? [String: [String: String]])
            #expect(
                conditions["StringEquals"] == [
                    "\(host):iss": Self.issuer, "\(host):aud": "strato-object-storage", "\(host):sub": subject,
                ])
        }
        let old = service.gatewayName
        service.roleID = UUID().uuidString
        service.serviceAccountSubjects.values = [subjects[1]]
        _ = try await report(manager, [role(), service])
        #expect(gateway.state.withLock { $0.roles[old] == nil && $0.roles[name]?.trust == vm.trust })
        service.serviceAccountSubjects.values = []
        let revoked = try await report(manager, [role(), service], buckets: ["assets", "unrelated"])
        #expect(revoked.roles.values.last?.hasLastError == true)
        #expect(revoked.buckets.values.allSatisfy { !$0.hasLastError })
        #expect(gateway.state.withLock { $0.roles.count == 1 && $0.buckets["unrelated"] != nil })
        for invalid in ["spiffe://strato.local/ci/*", "spiffe://strato.local/vm/1", "repo:owner/repo", ""] {
            service.serviceAccountSubjects.values = [invalid]
            let result = try await report(manager, [role(), service])
            #expect(result.roles.values.last?.hasLastError == true)
            #expect(gateway.state.withLock { $0.roles.count == 1 && $0.roles[name]?.trust == vm.trust })
        }
        #expect(!DesiredObjectRole.supportsIssuer("http://strato.example.com/api/public/identity"))
        #expect(!DesiredObjectRole.supportsIssuer("https://gitlab.com"))
        #expect(!DesiredObjectRole.supportsIssuer("https://token.actions.githubusercontent.com"))
        await manager.stop()
    }

    @Test("A VM without an identity can't use its role")
    func revoked() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, [role()])
        _ = try await report(manager, [role(spiffeID: nil)])
        #expect(gateway.state.withLock { $0.roles.isEmpty && $0.issuers.count == 1 })
        _ = try await report(manager, [role()])
        #expect(gateway.state.withLock { $0.roles.count == 1 && $0.issuers.count == 1 })
        await manager.stop()
    }

    @Test("The report says what the installation or the gateway lacks, and buckets are still made")
    func missing() async throws {
        let gateway = BucketGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        var report = try await report(manager, [role()], issuer: nil)
        #expect(report.roles.values.first?.lastError.contains("publishes no keys") == true)
        #expect(gateway.state.withLock { $0.roles.isEmpty })

        gateway.state.withLock { $0.givesTemporaryCredentials = false }
        report = try await self.report(manager, [role()], buckets: ["assets", "logs"])
        #expect(report.roles.values.first?.lastError.contains("rgw_sts_key") == true)
        #expect(report.buckets.values.allSatisfy { !$0.hasLastError })
        #expect(gateway.state.withLock { $0.buckets.count } == 2)

        gateway.state.withLock { $0.givesTemporaryCredentials = true }
        clock.advance(by: ObjectStorageManager.interval)
        report = try await self.report(manager, [role()])
        #expect(report.roles.values.first?.hasLastError == false)
        await manager.stop()
    }

    @Test("Account deletion revokes VM roles and waits for provider ownership review")
    func accountDeleted() async throws {
        let gateway = BucketGateway()
        let other = "arn:aws:iam::RGW00000000000000001:oidc-provider/other.example.org"
        gateway.state.withLock { $0.issuers = [other] }
        let manager = ObjectStorageManager(gateway, clock: clock)
        _ = try await report(manager, [role()])
        let before = gateway.state.withLock { $0.issuers }
        #expect(before.count == 2 && before.contains(other))
        let held = try await report(manager, [], accountDeleted: true)
        #expect(held.lastError.contains("OIDC providers"))
        #expect(gateway.state.withLock { $0.roles.isEmpty && $0.issuers == before && !$0.users.isEmpty })
        #expect(gateway.state.withLock { !$0.changes.contains("DeleteOpenIDConnectProvider") })

        // Simulate the operator resolving ownership outside Strato.
        gateway.state.withLock { $0.issuers = [] }
        clock.advance(by: ObjectStorageManager.interval)
        let deleted = try await report(manager, [], accountDeleted: true)
        #expect(!deleted.hasLastError)
        #expect(gateway.state.withLock { $0.users.isEmpty })
        await manager.stop()
    }
}

@Suite("Temporary S3 credentials of VMs")
struct BucketCredentialsTests {
    /// Gives out credentials that are numbered.
    private final class TokenService: ObjectGatewayTransport {
        let requests = Mutex<[ObjectGatewayHTTPRequest]>([])
        let fails = Mutex(false)
        let clock: Mutex<Date>

        init(at date: Date) { clock = Mutex(date) }

        func send(_ request: ObjectGatewayHTTPRequest) async throws -> ObjectGatewayHTTPResponse {
            let count = requests.withLock {
                $0.append(request)
                return $0.count
            }
            guard !fails.withLock({ $0 }) else {
                return ObjectGatewayHTTPResponse(
                    status: 403, body: Data("<Error><Code>AccessDenied</Code></Error>".utf8))
            }
            let end = clock.withLock { $0 }.addingTimeInterval(3600).formatted(.iso8601).dropLast()
            return ObjectGatewayHTTPResponse(
                status: 200,
                body: Data(
                    """
                    <Credentials><AccessKeyId>K\(count)</AccessKeyId><Expiration>\(end).123456789Z</Expiration>\
                    <SecretAccessKey>S/+=</SecretAccessKey><SessionToken>T</SessionToken></Credentials>
                    """.utf8))
        }

        func close() async {}
    }

    private let vm = UUID()
    private let access = InstanceBucketAccess(
        endpoint: "https://s3.example.com", roleARN: "arn:aws:iam::RGW00000000000000001:role/vm-1")
    private let service = TokenService(at: Date(timeIntervalSince1970: 1_800_000_000))

    private func credentials() -> BucketCredentials {
        BucketCredentials(
            token: { "token-of-\($0.uuidString)" }, makeTransport: { [service] _ in service },
            now: { [service] in service.clock.withLock { $0 } }, logger: Logger(label: "test"))
    }

    @Test("Credentials are fetched once, and again before they end")
    func renewal() async throws {
        let credentials = credentials()
        await credentials.update([vm: access])
        let first = try await credentials.credentials(for: vm)
        #expect((first.accessKey, first.secretKey, first.sessionToken) == ("K1", "S/+=", "T"))
        #expect(first.expiresAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(try await credentials.credentials(for: vm) == first)
        let request = try #require(service.requests.withLock { $0 }.first)
        let body = String(decoding: request.body, as: UTF8.self)
        #expect(request.url == "https://s3.example.com/")
        #expect(body.contains("WebIdentityToken=token-of-\(vm.uuidString)"))
        #expect(body.contains("RoleArn=arn%3Aaws%3Aiam%3A%3ARGW00000000000000001%3Arole%2Fvm-1"))

        await credentials.renew()
        #expect(service.requests.withLock { $0.count } == 1)
        service.clock.withLock { $0 += 1800 }
        // They still work, so a gateway that doesn't answer is no problem yet.
        service.fails.withLock { $0 = true }
        await credentials.renew()
        #expect(try await credentials.credentials(for: vm) == first)
        service.fails.withLock { $0 = false }
        await credentials.renew()
        #expect(try await credentials.credentials(for: vm).accessKey == "K3")
        await credentials.stop()
    }

    @Test(
        "A queued renewal skips a VM refreshed on demand, unless those credentials ran out as well",
        .timeLimit(.minutes(1)), arguments: [false, true])
    func demandOvertakesRenewal(sweepIsSlow: Bool) async throws {
        let workers = BucketCredentials.maxAtOnce
        let roles = Dictionary(uniqueKeysWithValues: (0...workers).map { _ in (UUID(), access) })
        let (started, notify) = AsyncStream<UUID>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer {
            notify.finish()
            release.finish()
        }
        let hold = Mutex(false)
        let credentials = BucketCredentials(
            token: { id in
                if hold.withLock({ $0 }) {
                    notify.yield(id)
                    for await _ in gate {}
                }
                return "token-of-\(id.uuidString)"
            }, makeTransport: { [service] _ in service },
            now: { [service] in service.clock.withLock { $0 } }, sweepsByItself: false, logger: Logger(label: "test"))
        await credentials.update(roles)
        await credentials.renew()
        let initial = service.requests.withLock { $0.count }
        service.clock.withLock { $0 += 3600 }

        // Occupy every worker. The remaining VM asks for a refresh before
        // the sweep can reach it, regardless of dictionary iteration order.
        hold.withLock { $0 = true }
        let sweep = Task { await credentials.renew() }
        var queued = Set(roles.keys)
        for await id in started.prefix(workers) { queued.remove(id) }
        hold.withLock { $0 = false }
        try #require(queued.count == 1)
        let last = try #require(queued.first)
        _ = try await credentials.credentials(for: last)
        if sweepIsSlow { service.clock.withLock { $0 += 3600 } }
        release.finish()
        await sweep.value
        let requests = service.requests.withLock { $0.count } - initial
        #expect(requests == roles.count + (sweepIsSlow ? 1 : 0))
        await credentials.stop()
    }

    @Test("A VM without its role has no credentials, and another role has others")
    func roles() async throws {
        let credentials = credentials()
        await credentials.update([vm: access])
        _ = try await credentials.credentials(for: vm)
        await credentials.update([vm: InstanceBucketAccess(endpoint: access.endpoint, roleARN: "arn:other")])
        #expect(try await credentials.credentials(for: vm).accessKey == "K2")
        await credentials.update([:])
        await #expect(throws: GuestIdentityMintingError.unavailable) {
            _ = try await credentials.credentials(for: vm)
        }
    }

    @Test("A problem shows once the VM has no credentials for long, and goes when it has new ones")
    func problems() async throws {
        let credentials = BucketCredentials(
            token: { "token-of-\($0.uuidString)" }, makeTransport: { [service] _ in service },
            now: { [service] in service.clock.withLock { $0 } }, sweepsByItself: false, logger: Logger(label: "test"))
        await credentials.update([vm: access])
        service.fails.withLock { $0 = true }
        await credentials.renew()
        #expect(await credentials.problems().keys.map { $0 } == [vm])
        service.fails.withLock { $0 = false }
        await credentials.renew()
        #expect(await credentials.problems().isEmpty)

        // The ones it has work for another 30 minutes, then for 10.
        service.fails.withLock { $0 = true }
        service.clock.withLock { $0 += 1800 }
        await credentials.renew()
        #expect(await credentials.problems().isEmpty)
        service.clock.withLock { $0 += 1200 }
        await credentials.renew()
        #expect(await credentials.problems().count == 1)
        await credentials.update([:])
        #expect(await credentials.problems().isEmpty)
    }

    @Test(
        "A refused token says what the gateway needs",
        arguments: [
            ("ES256", "only RSA keys"), ("RS256", "reach https://strato.example.com/api/public/identity"),
        ])
    func refusedToken(algorithm: String, expected: String) async throws {
        func part(_ json: String) -> String {
            Data(json.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
        let token =
            part(#"{"alg":"\#(algorithm)","kid":"1"}"#) + "."
            + part(#"{"iss":"https://strato.example.com/api/public/identity"}"#) + ".c2ln"
        let credentials = BucketCredentials(
            token: { _ in token }, makeTransport: { [service] _ in service },
            now: { [service] in service.clock.withLock { $0 } }, sweepsByItself: false, logger: Logger(label: "test"))
        service.fails.withLock { $0 = true }
        await credentials.update([vm: access])
        await credentials.renew()
        #expect(await credentials.problems()[vm]?.contains(expected) == true)
    }

    @Test("A guest that keeps asking doesn't reach the gateway each time")
    func pause() async throws {
        let credentials = credentials()
        service.fails.withLock { $0 = true }
        await credentials.update([vm: access])
        for _ in 0..<3 {
            await #expect(throws: ObjectGatewayError.self) { _ = try await credentials.credentials(for: vm) }
        }
        #expect(service.requests.withLock { $0.count } == 1)
        service.clock.withLock { $0 += BucketCredentials.pause }
        service.fails.withLock { $0 = false }
        _ = try await credentials.credentials(for: vm)
        await credentials.stop()
    }

    @Test("The metadata service has them where S3 clients look, for a session alone")
    func metadata() async throws {
        let (network, vm) = (UUID(), UUID())
        func instance(_ access: InstanceBucketAccess?) -> InstanceMetadata {
            InstanceMetadata(
                instanceId: vm, projectId: UUID(),
                nics: [
                    MetadataNIC(
                        deviceName: "net0", macAddress: "52:54:00:00:00:01", networkId: network,
                        networkName: "tenant", ipAddress: "10.0.0.5", prefixLength: 24)
                ], serviceEnabled: true, bucketAccess: access)
        }
        let copy = try JSONDecoder().decode(InstanceMetadata.self, from: JSONEncoder().encode(instance(access)))
        #expect(copy.optionalBucketAccess == access)
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(networkId: network, origin: .live, instances: [copy]),
            identityMinter: GuestIdentityMinter(
                { _, _, _ in throw GuestIdentityMintingError.unavailable },
                bucketCredentials: { id in
                    guard id == vm else { throw GuestIdentityMintingError.unavailable }
                    return TemporaryS3Credentials(
                        accessKey: "AK", secretKey: "S/+=", sessionToken: "TOKEN",
                        expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
                }), logger: Logger(label: "test"))
        let source = try #require(MetadataCallerAddress("10.0.0.5"))
        let now = ContinuousClock.now
        func send(_ method: String, _ path: String, _ headers: [(String, String)]) async -> MetadataResponse {
            await responder.respond(
                to: MetadataRequest(
                    method: method, target: path, headers: MetadataHeaders(headers.map { (name: $0.0, value: $0.1) }),
                    source: source), at: now)
        }
        let path = "/latest/meta-data/iam/security-credentials/"
        #expect(await send("GET", path + "vm-1", []).status == 401)
        let session = await send("PUT", MetadataRouter.tokenPath, [(MetadataHeaderName.tokenTTL, "600")]).body
        func get(_ path: String) async -> MetadataResponse {
            await send("GET", path, [(MetadataHeaderName.token, session)])
        }
        #expect(await get(path).body == "vm-1")
        #expect(await get("/latest/meta-data/").body.contains("iam/"))
        let answer = await get(path + "vm-1")
        #expect(answer.status == 200)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(answer.body.utf8))
        #expect(fields["AccessKeyId"] == "AK" && fields["SecretAccessKey"] == "S/+=" && fields["Token"] == "TOKEN")
        #expect(fields["Code"] == "Success" && fields["Expiration"] == "2027-01-15T08:00:00Z")
        #expect(await get(path + "vm-2").status == 404)

        await responder.update(MetadataSnapshot(networkId: network, origin: .live, instances: [instance(nil)]))
        for path in [path, path + "vm-1"] { #expect(await get(path).status == 404) }
        #expect(await !get("/latest/meta-data/").body.contains("iam/"))
    }
}

/// Needs `rgw_sts_key` and `rgw_s3_auth_use_sts` on the gateway, which must
/// reach this host's loopback address.
@Suite("VMs' roles on a Ceph Object Gateway", .serialized, .enabled(if: RealGateway.settings != nil))
struct RealRoleTests {
    /// Signs identity tokens and publishes the key, as SPIRE and the control
    /// plane do together.
    private final class Issuer: Sendable {
        private let key: _RSA.Signing.PrivateKey
        private let channel = Mutex<(any Channel)?>(nil)
        var url: String {
            "http://127.0.0.1:\(channel.withLock { $0?.localAddress?.port ?? 0 })/api/public/identity"
        }

        init() throws { key = try _RSA.Signing.PrivateKey(keySize: .bits2048) }

        func start() async throws {
            let listener = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
                .childChannelInitializer { $0.pipeline.addHandler(Handler(issuer: self)) }
                .bind(host: "127.0.0.1", port: 0).get()
            channel.withLock { $0 = listener }
        }

        func stop() async throws { try await channel.withLock { $0 }?.close().get() }

        static func text(_ data: some Sequence<UInt8>) -> String {
            Data(data).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_")
                .replacing("=", with: "")
        }

        func token(
            for subject: String, audience: String = InstanceBucketAccess.audience, from url: String? = nil
        ) throws -> String {
            let url = url ?? self.url
            let now = Int(Date().timeIntervalSince1970)
            let claims =
                #"{"iss":"\#(url)","sub":"\#(subject)","aud":["\#(audience)"],"iat":\#(now),"exp":\#(now + 300)}"#
            let content = [#"{"alg":"RS256","typ":"JWT","kid":"1"}"#, claims].map { Self.text($0.utf8) }
                .joined(separator: ".")
            let signature = try key.signature(for: Data(content.utf8), padding: .insecurePKCS1v1_5)
            return content + "." + Self.text(signature.rawRepresentation)
        }

        func document(for path: String) throws -> String {
            guard path.hasSuffix("/keys") else {
                return #"{"issuer":"\#(url)","jwks_uri":"\#(url)/keys","#
                    + #""id_token_signing_alg_values_supported":["RS256"]}"#
            }
            let numbers = try key.publicKey.getKeyPrimitives()
            return #"{"keys":[{"kty":"RSA","kid":"1","use":"sig","alg":"RS256","#
                + #""n":"\#(Self.text(numbers.modulus))","e":"\#(Self.text(numbers.publicExponent))"}]}"#
        }

        /// Reads only the first line, as requests have no body.
        private final class Handler: ChannelInboundHandler {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer
            private let issuer: Issuer
            private var text = ""

            init(issuer: Issuer) { self.issuer = issuer }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                text += String(buffer: unwrapInboundIn(data))
                guard text.contains("\r\n\r\n") else { return }
                let path = text.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                text = ""
                let body = (try? issuer.document(for: path)) ?? ""
                let answer =
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: \(body.utf8.count)\r\n"
                    + "connection: close\r\n\r\n\(body)"
                let loop = NIOLoopBound(context, eventLoop: context.eventLoop)
                context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: answer)))
                    .whenComplete { _ in loop.value.close(promise: nil) }
            }
        }
    }

    @Test("A VM's token opens its buckets as far as it should, until the role goes")
    func access() async throws {
        let issuer = try Issuer()
        try await issuer.start()
        try await RealGateway.withAccount { gateway, client, account, manager in
            var buckets = (0..<3).map { _ in
                DesiredObjectBucket(bucketId: UUID(), name: "b-\(UUID().uuidString.lowercased())", generation: 1)
            }
            for bucket in buckets { try await client.realize(bucket, in: account, as: manager) }
            try await client.checkTemporaryCredentials(as: manager)
            let added = try await client.ensureIssuers([issuer.url], in: account, as: manager)
            for _ in 0..<2 { try await client.ensureIssuers([issuer.url], in: account, as: manager) }

            let (id, vm) = (UUID(), "spiffe://strato.local/vm/\(UUID().uuidString.lowercased())")
            func realize(reads: [Int], writes: [Int], as spiffeID: String? = vm) async throws {
                try await client.realize(
                    DesiredObjectRole(
                        roleId: id, generation: 1, spiffeId: spiffeID, reads: reads.map { buckets[$0].name },
                        writes: writes.map { buckets[$0].name }), in: account, issuer: issuer.url, as: manager)
            }
            func session(_ token: String) async throws -> TemporaryS3Credentials {
                try await .exchange(
                    token,
                    for: InstanceBucketAccess(
                        endpoint: gateway.url, roleARN: DesiredObjectRole.arn(roleId: id, accountId: account.accountID)),
                    session: "vm", over: client.transport)
            }
            func status(
                _ method: String, _ bucket: Int?, _ object: String = "/a", _ session: TemporaryS3Credentials
            ) async throws -> Int {
                try await client.signed(
                    method, at: client.endpoint, path: bucket.map { "/\(buckets[$0].name)\(object)" } ?? "/",
                    query: [:], headers: ["x-amz-security-token": session.sessionToken],
                    body: Data((method == "PUT" ? "x" : "").utf8),
                    credentials: S3Credentials(accessKey: session.accessKey, secretKey: session.secretKey)
                ).status
            }

            for _ in 0..<2 { try await realize(reads: [0], writes: [1]) }
            let mine = try await session(issuer.token(for: vm))
            #expect(abs(mine.expiresAt.timeIntervalSinceNow - 3600) < 60)
            #expect(try await status("PUT", 1, "/a", mine) == 200)
            #expect(try await status("GET", 1, "/a", mine) == 200)
            #expect(try await status("GET", 0, "", mine) == 200)
            #expect(try await status("PUT", 0, "/a", mine) == 403)
            #expect(try await status("GET", 2, "", mine) == 403)
            #expect(try await status("DELETE", 1, "", mine) == 403)

            // Nobody else gets in.
            for token in [
                try issuer.token(for: vm + "0"), try issuer.token(for: vm, audience: "https://strato.example"),
                try Issuer().token(for: vm, from: issuer.url),
            ] {
                await #expect(throws: ObjectGatewayError.self) { _ = try await session(token) }
            }

            // Changes apply to a session that is open.
            try await realize(reads: [1], writes: [])
            #expect(try await status("PUT", 1, "/a", mine) == 403)
            #expect(try await status("GET", 1, "/a", mine) == 200)

            // Replace the trusted subject without changing the role or grants.
            // A new exchange by the old subject must fail. Exercise the proposed
            // session cutoff on the real gateway, not the in-memory IAM fixture.
            let replacement = vm + "-replacement"
            try await realize(reads: [1], writes: [], as: replacement)
            await #expect(throws: ObjectGatewayError.self) { _ = try await session(issuer.token(for: vm)) }
            let before = try await session(issuer.token(for: replacement))
            #expect(try await status("GET", 1, "/a", before) == 200)

            // Derive the boundary from the gateway's clock. This exchange
            // requests 3600 seconds. Round the issue time up to the next second.
            let cutoff = before.expiresAt.addingTimeInterval(-3599).formatted(.iso8601)
            let deny =
                #"{"Effect":"Deny","Action":"s3:*","Resource":"*","Condition":"#
                + #"{"DateLessThanEquals":{"aws:TokenIssueTime":"\#(cutoff)"}}}"#
            let policy = try #require(
                ObjectGatewayClient.policy(reads: [buckets[1].name], writes: [], tenant: account.tenant))
            let updated = policy.replacing(#""Statement":["#, with: #""Statement":[\#(deny),"#)
            let response = try await client.iam(
                "PutRolePolicy",
                [
                    "RoleName": DesiredObjectRole.name(roleId: id.uuidString),
                    "PolicyName": ObjectGatewayClient.policyName, "PolicyDocument": updated,
                ], as: manager)
            try #require(response.status == 200)
            #expect(try await status("GET", 1, "/a", mine) == 403)
            #expect(try await status("GET", 1, "/a", before) == 403)
            try await Task.sleep(for: .seconds(2))
            let after = try await session(issuer.token(for: replacement))
            #expect(try await status("GET", 1, "/a", after) == 200)
            #expect(try await status("GET", 2, "", after) == 403)
            #expect(try await status("GET", 1, "/a", mine) == 403)

            try await realize(reads: [1], writes: [], as: nil)
            #expect(try await status("GET", 1, "/a", mine) == 403)
            await #expect(throws: ObjectGatewayError.self) { _ = try await session(issuer.token(for: vm)) }

            #expect(try await status("GET", 1, "/a", after) == 403)

            // The account goes with a role that is left.
            try await realize(reads: [1], writes: [])
            #expect(
                try await client.signed(
                    "DELETE", at: client.endpoint, path: "/\(buckets[1].name)/a", query: [:], credentials: manager
                ).status == 204)
            for index in buckets.indices {
                buckets[index].isDeleted = true
                try await client.realize(buckets[index], in: account, as: manager)
            }
            // Only this disposable fixture knows which registrations it just made.
            for arn in added {
                let removed = try await client.iam(
                    "DeleteOpenIDConnectProvider", ["OpenIDConnectProviderArn": arn], as: manager)
                #expect(removed.status == 200)
            }
        }
        try await issuer.stop()
    }
}
