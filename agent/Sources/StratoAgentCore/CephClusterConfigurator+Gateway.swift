import Crypto
import Foundation
import StratoShared

/// The S3 gateway that a cluster runs for its site (#1679).
///
/// Each host with a monitor runs a Ceph Object Gateway, and in front of it HAProxy
/// and Keepalived, which cephadm calls an ingress. Keepalived has the gateway's
/// address on one of the hosts and moves it when that one fails. HAProxy there
/// spreads the requests over all gateways that answer.
struct CephObjectGatewayPlan {
    /// Every name Ceph knows the gateway by ends like this.
    static let id = "strato"
    static let gatewayService = "rgw.\(id)"
    static let ingressService = "ingress.\(id)"
    /// Where Ceph looks for the objects of a gateway that belongs to no realm.
    static let dataPool = "default.rgw.buckets.data"
    /// The gateways' own port. Clients only see HAProxy's.
    static let gatewayPort = 7480
    static let monitorPort = 1967
    static let administrator = "strato"
    static let capabilities = "accounts=*;buckets=read;info=read;usage=read;users=*"
    /// Raise it when something below changes, so that clusters get it.
    private static let revision = 1

    /// The parts of cephadm's service specs that Strato uses. The names are Ceph's.
    struct Spec: Encodable {
        struct Settings: Encodable {
            var rgw_frontend_port: Int?
            var ssl: Bool?
            var rgw_frontend_ssl_certificate: String?
            var backend_service: String?
            var virtual_ip: String?
            var frontend_port: Int64?
            var monitor_port: Int?
            var ssl_cert: String?
        }
        let service_type: String
        let service_id: String
        let placement: CephServiceSpec.Placement
        let spec: Settings
    }

    let wanted: DesiredCephObjectGateway

    /// Settings that the gateways read when they start.
    private var options: KeyValuePairs<String, String> {
        [
            "rgw_dns_name": wanted.hostname, "rgw_enable_apis": "s3, iam, sts, admin", "rgw_s3_auth_use_sts": "true",
            "rgw_sts_key": sessionKey, "rgw_enable_usage_log": "true",
        ]
    }

    var configuration: String {
        "[client.\(Self.gatewayService)]\n" + options.map { "\($0.key) = \($0.value)\n" }.joined()
    }

    /// Takes the settings from a file, as one of them is a secret. Ceph keeps an
    /// option that it already has and still reports success, so the old ones go
    /// first. If this ends halfway, the next pass does it again.
    var configurationCommand: [String] {
        [
            "sh", "-c",
            """
            for option in \(options.map(\.key).joined(separator: " ")); do
                ceph --connect-timeout 20 config rm client.\(Self.gatewayService) $option || exit
            done
            ceph --connect-timeout 20 config assimilate-conf -i \(CephClusterHost.inputPath)
            """,
        ]
    }

    /// Encrypts the temporary credentials that the gateways hand out. All of them
    /// need the same one, of 16 characters.
    private var sessionKey: String {
        let code = HMAC<SHA256>.authenticationCode(
            for: Data("rgw_sts_key".utf8), using: SymmetricKey(data: Data(wanted.secretKey.utf8)))
        return String(Data(code).base64EncodedString().prefix(16)).replacing("+", with: "-").replacing("/", with: "_")
    }

    func specs(on hosts: [String]) -> [Spec] {
        let placement = CephServiceSpec.Placement(hosts: hosts)
        return [
            // Also between the hosts, objects travel encrypted.
            Spec(
                service_type: "rgw", service_id: Self.id, placement: placement,
                spec: .init(
                    rgw_frontend_port: Self.gatewayPort, ssl: true,
                    rgw_frontend_ssl_certificate: wanted.certificateAndKey)),
            Spec(
                service_type: "ingress", service_id: Self.id, placement: placement,
                spec: .init(
                    backend_service: Self.gatewayService, virtual_ip: wanted.virtualAddress, frontend_port: wanted.port,
                    monitor_port: Self.monitorPort, ssl_cert: wanted.certificateAndKey)),
        ]
    }

    /// Creates the gateway's administrator, or gives the one that is there the
    /// wanted key. The keys come from a file, because every process on the host can
    /// read a command's arguments, and the answer has them too.
    static let administratorCommand = [
        "sh", "-c",
        """
        user() {
            CEPH_ARGS="$(cat \(CephClusterHost.inputPath))" timeout 80 radosgw-admin user "$1" \
                --uid=\(administrator) --display-name=Strato --caps='\(capabilities)' > /dev/null
        }
        if timeout 30 radosgw-admin user info --uid=\(administrator) > /dev/null 2>&1; then
            user modify
        else
            user create
        fi
        """,
    ]
    var administratorInput: String { "--access-key \(wanted.accessKey) --secret \(wanted.secretKey)\n" }

    /// Under which name Ceph keeps how the objects are split.
    static func profile(_ code: DesiredCephErasureCode) -> String {
        "strato-\(code.dataParts)-\(code.codingParts)"
    }

    /// What the storage controller notes in the cluster once it has set all of this
    /// up. The part before the space is about `configuration`.
    var mark: String {
        let others = [
            "\(Self.revision)", wanted.virtualAddress, "\(wanted.port)", wanted.certificateAndKey, wanted.accessKey,
            wanted.secretKey,
        ].joined(separator: "\n")
        return "\(CephClusterConfigurator.digest(configuration)) \(CephClusterConfigurator.digest(others))"
    }

    static func configurationPart(of mark: String?) -> Substring? { mark?.split(separator: " ").first }
}

extension CephClusterConfigurator {
    /// Sets up the S3 gateway, or stops one that isn't wanted anymore. The pools
    /// stay in any case, as they hold the projects' objects.
    func keepObjectGateway(_ settings: CephClusterSettings, poolIsReady: Bool, _ outcome: inout Outcome) async {
        do {
            guard let wanted = desired.optionalObjectGateway else { return try await removeObjectGateway(settings) }
            outcome.objectGateway = ObservedCephObjectGateway(revision: wanted.revision, isRunning: false)
            // What it waits for is what the cluster waits for.
            guard poolIsReady, let pool = desired.optionalPool else { return }
            try await setUp(CephObjectGatewayPlan(wanted: wanted), beside: pool, settings, &outcome)
        } catch {
            let reason = Self.describe(error)
            outcome.objectGateway?.lastError = reason
            outcome.problems.append("The S3 gateway: \(reason)")
        }
    }

    private func setUp(
        _ plan: CephObjectGatewayPlan, beside pool: DesiredCephPool, _ settings: CephClusterSettings,
        _ outcome: inout Outcome
    ) async throws {
        let enrolled = Set(outcome.look.hosts.filter { !$0.isLeaving }.map(\.hostname))
        let hosts = desired.hosts.values.filter { $0.runsMonitor && enrolled.contains($0.hostname) }.map(\.hostname)
            .sorted()
        guard !hosts.isEmpty else {
            outcome.waits.append("waiting for a host that can run the S3 gateway")
            return
        }
        guard try await ensureDataPool(plan, beside: pool, settings, &outcome) else { return }

        let services = [CephObjectGatewayPlan.gatewayService, CephObjectGatewayPlan.ingressService].map {
            settings.services[$0]
        }
        let mark = plan.mark
        let current = settings.work.objectGateway
        guard current == mark, services.allSatisfy({ $0?.placement?.hosts?.sorted() == hosts }) else {
            outcome.waits.append("starting the S3 gateway")
            let part = CephObjectGatewayPlan.configurationPart
            let isConfigured = part(current) == part(mark)
            if !isConfigured {
                try await host.change(plan.configurationCommand, input: plan.configuration, fsid: fsid)
            }
            if current != mark {
                try await host.change(
                    CephObjectGatewayPlan.administratorCommand, input: plan.administratorInput, fsid: fsid)
            }
            let text = try plan.specs(on: hosts).map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
                .joined(separator: "\n---\n")
            try await host.change(
                ["ceph", "orch", "apply", "-i", CephClusterHost.inputPath], input: text + "\n", fsid: fsid)
            // They read their settings only once. With a new certificate, the
            // orchestrator does this by itself.
            if !isConfigured, services[0] != nil {
                try await host.change(
                    ["ceph", "orch", "restart", CephObjectGatewayPlan.gatewayService], input: nil, fsid: fsid)
            }
            if current != mark {
                try await host.change(
                    ["ceph", "config-key", "set", CephClusterWork.objectGatewayKey, mark], input: nil, fsid: fsid)
                logger.notice("Set up the site's S3 gateway", metadata: ["hosts": "\(hosts.joined(separator: ","))"])
            }
            return
        }

        let running = settings.work.daemons.filter { $0.status == 1 }
        let gateways = running.filter { $0.daemon_type == "rgw" && $0.service_name == services[0]?.service_name }
        let ingress = Set(
            running.filter { $0.service_name == services[1]?.service_name }.map(\.daemon_type))
        // Without all of them it still works, and Ceph's health tells what is missing.
        var isRunning = !gateways.isEmpty && ingress.isSuperset(of: ["haproxy", "keepalived"])
        if !isRunning {
            outcome.waits.append("starting the S3 gateway")
        } else if let problem = await host.problem(serving: plan.wanted) {
            // These may still be the daemons from before the last change.
            isRunning = false
            outcome.waits.append("waiting for the S3 gateway to use its settings: \(problem)")
        }
        outcome.objectGateway = ObservedCephObjectGateway(
            revision: plan.wanted.revision, isRunning: isRunning,
            hostnames: Set(gateways.compactMap(\.hostname)).sorted())
    }

    /// Whether the pool for objects is there. Ceph would make one with the first
    /// bucket, but only one that holds copies.
    private func ensureDataPool(
        _ plan: CephObjectGatewayPlan, beside pool: DesiredCephPool, _ settings: CephClusterSettings,
        _ outcome: inout Outcome
    ) async throws -> Bool {
        let name = CephObjectGatewayPlan.dataPool
        let code = plan.wanted.optionalErasureCode
        let profile = code.map(CephObjectGatewayPlan.profile)
        let current = settings.pools[name]
        if let current {
            guard (current.erasure_code_profile.flatMap { $0.isEmpty ? nil : $0 }) == profile else {
                throw CephClusterError.commandFailed(
                    "The cluster already has a pool for objects that spreads them over its hosts in another way, and "
                        + "Ceph can't change that")
            }
        } else if let code, let profile {
            let count = Int(code.dataParts + code.codingParts)
            guard outcome.look.hostsWithDisks.count >= count else {
                outcome.waits.append("waiting for disks on \(count) hosts for the S3 gateway")
                return false
            }
            try await host.change(
                [
                    "ceph", "osd", "erasure-code-profile", "set", profile, "k=\(code.dataParts)",
                    "m=\(code.codingParts)", "crush-failure-domain=host",
                ], input: nil, fsid: fsid)
            try await host.change(
                ["ceph", "osd", "pool", "create", name, "erasure", profile, "--bulk"], input: nil, fsid: fsid)
        } else {
            try await host.change(
                ["ceph", "osd", "pool", "create", name, "--bulk", "--size", "\(pool.replicaCount)"], input: nil,
                fsid: fsid)
        }
        if current?.application_metadata?["rgw"] == nil {
            try await host.change(
                ["ceph", "osd", "pool", "application", "enable", name, "rgw"], input: nil, fsid: fsid)
        }
        return true
    }

    private func removeObjectGateway(_ settings: CephClusterSettings) async throws {
        // The address goes first, so that nobody connects to a gateway that stops.
        for service in [CephObjectGatewayPlan.ingressService, CephObjectGatewayPlan.gatewayService]
        where settings.services[service] != nil {
            try await host.change(["ceph", "orch", "rm", service], input: nil, fsid: fsid)
            logger.notice("Stopped a part of the site's S3 gateway", metadata: ["service": "\(service)"])
        }
        if settings.work.objectGateway != nil {
            try await host.change(
                ["ceph", "config-key", "rm", CephClusterWork.objectGatewayKey], input: nil, fsid: fsid)
        }
    }
}
