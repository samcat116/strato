import AppTestSupport
import Foundation
import Testing
import Vapor

@testable import App

/// Two different requests about the same thing, sent at the same instant.
struct DoubleFirePair: Sendable, CustomTestStringConvertible {
    let first: DoubleFireRequest
    let second: DoubleFireRequest
    var before: String?

    init(_ first: DoubleFireRequest, _ second: DoubleFireRequest, before: String? = nil) {
        self.first = first
        self.second = second
        self.before = before
    }

    var testDescription: String { "\(first.line) + \(second.line)" }

    static let selected: [DoubleFirePair] = {
        guard let only = Environment.get("DOUBLE_FIRE_ONLY") else { return all }
        let pattern = try! NSRegularExpression(pattern: only)
        return all.filter {
            let text = "pair \($0.testDescription)"
            return pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
    }()

    private static let viewer = #""role":"{viewerRole}""#
    private static func rule(_ port: Int) -> DoubleFireRequest {
        .init(
            "POST /api/security-groups/{spareSecurityGroup}/rules",
            """
            {"direction":"ingress","ethertype":"ipv4","protocolName":"tcp","portRangeMin":\(port),\
            "portRangeMax":\(port)}
            """)
    }
    private static func group(_ name: String) -> DoubleFireRequest {
        .init("POST /api/security-groups", #"{"name":"\#(name)","projectId":"{project}"}"#)
    }

    private static func policy(who: String = "group/{spareGroup}", where place: String = "project/{project}")
        -> DoubleFireRequest
    {
        let name = { (text: String) in
            let parts = text.split(separator: "/")
            return #"[{"type":"\#(parts[0])","id":"\#(parts[1])"}]"#
        }
        return .init(
            "POST /api/policies",
            """
            {"name":"fresh","effect":"allow","permissions":["viewer"],"who":\(name(who)),"where":\(name(place))}
            """)
    }

    /// Adds a machine to the group that nothing else uses.
    private static func machine(_ type: String, _ id: String) -> DoubleFireRequest {
        .init(
            "POST /api/organizations/{org}/groups/{spareGroup}/machines",
            #"{"machines":[{"type":"\#(type)","id":"\#(id)"}]}"#)
    }

    /// Deleting something while another request starts to use it.
    private static let deletions: [DoubleFirePair] = [
        .init(
            .init("DELETE /api/networks/{emptyNetwork}"),
            .init("POST /api/vms/{runningVM}/interfaces", #"{"networkId":"{emptyNetwork}"}"#)),
        .init(
            .init("DELETE /api/networks/{emptyNetwork}"),
            .init(
                "POST /api/vms",
                """
                {"name":"fresh","imageId":"{image}","projectId":"{project}","cpu":1,"memory":1073741824,
                 "disk":10737418240,"networkId":"{emptyNetwork}"}
                """)),
        .init(
            .init("DELETE /api/networks/{emptyNetwork}"),
            .init(
                "POST /api/sandboxes",
                """
                {"name":"fresh","image":"docker.io/library/alpine:3","projectId":"{project}","cpus":1,
                 "memory":268435456,"networkId":"{emptyNetwork}"}
                """)),
        .init(
            .init("DELETE /api/networks/{emptyNetwork}"),
            .init(
                "POST /api/load-balancers",
                #"{"name":"fresh","projectId":"{project}","logicalNetworkId":"{emptyNetwork}","protocol":"tcp"}"#)),
        .init(
            .init("DELETE /api/networks/{emptyNetwork}"),
            .init("POST /api/dns-zones/{zone}/networks", #"{"networkId":"{emptyNetwork}"}"#)),
        .init(
            .init("DELETE /api/dns-zones/{spareZone}"),
            .init("POST /api/dns-zones/{spareZone}/networks", #"{"networkId":"{emptyNetwork}"}"#)),
        .init(
            .init("DELETE /api/dns-zones/{spareZone}"),
            .init("POST /api/dns-zones/{spareZone}/records", #"{"name":"b","type":"A","value":"10.1.0.10"}"#)),
        .init(
            .init("DELETE /api/floating-ips/{freeAddress}"),
            .init("POST /api/floating-ips/{freeAddress}/attach", #"{"vmId":"{runningVM}"}"#)),
        .init(
            .init("DELETE /api/floating-ip-pools/{sparePool}"),
            .init("POST /api/floating-ips", #"{"poolId":"{sparePool}","projectId":"{project}"}"#)),
        .init(
            .init("DELETE /api/load-balancers/{loadBalancer}"),
            .init("POST /api/load-balancers/{loadBalancer}/backends", #"{"ipAddress":"10.1.0.201"}"#)),
        .init(
            .init("DELETE /api/load-balancers/{loadBalancer}"),
            .init("POST /api/floating-ips/{freeAddress}/attach", #"{"loadBalancerId":"{loadBalancer}"}"#),
            before: "UPDATE floating_ips SET load_balancer_id = NULL WHERE id = '{usedAddress}'"),
        .init(
            .init("DELETE /api/security-groups/{spareSecurityGroup}"),
            .init("POST /api/security-groups/{spareSecurityGroup}/attach", #"{"vmId":"{runningVM}"}"#)),
        .init(.init("DELETE /api/security-groups/{spareSecurityGroup}"), rule(443)),
        .init(
            .init("DELETE /api/volumes/{volume}"),
            .init("POST /api/volumes/{volume}/attach", #"{"vmId":"{stoppedVM}"}"#)),
        .init(
            .init("DELETE /api/volumes/{volume}"),
            .init("POST /api/volumes/{volume}/snapshot", #"{"name":"late"}"#)),
        .init(
            .init("DELETE /api/vms/{stoppedVM}"),
            .init("POST /api/volumes/{volume}/attach", #"{"vmId":"{stoppedVM}"}"#)),
        .init(
            .init("DELETE /api/vms/{stoppedVM}"),
            .init("POST /api/floating-ips/{freeAddress}/attach", #"{"vmId":"{stoppedVM}"}"#)),
        .init(
            .init("DELETE /api/vms/{stoppedVM}"),
            .init("POST /api/vms/{stoppedVM}/interfaces", #"{"networkId":"{emptyNetwork}"}"#)),
        .init(.init("DELETE /api/vms/{stoppedVM}"), .init("POST /api/vms/{stoppedVM}/start")),
        .init(
            .init("DELETE /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}"),
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/fork", #"{"count":1}"#)),
        .init(
            .init("DELETE /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}"),
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/restore")),
        .init(
            .init("DELETE /api/sandboxes/{stoppedSandbox}"),
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/restore")),
        .init(
            .init("DELETE /api/sandboxes/{stoppedSandbox}"),
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/export")),
        .init(
            .init("DELETE /api/volumes/{volume}/snapshots/{volumeSnapshot}"),
            .init("POST /api/volumes/{volume}/snapshots/{volumeSnapshot}/restore")),
        .init(
            .init("DELETE /api/volumes/{volume}/snapshots/{volumeSnapshot}"),
            .init("POST /api/volumes/{volume}/snapshots/{volumeSnapshot}/export")),
        .init(
            .init("DELETE /api/vms/{runningVM}/snapshots/{vmSnapshot}"),
            .init("POST /api/vms/{runningVM}/snapshots/{vmSnapshot}/restore")),
        .init(
            .init("DELETE /api/service-accounts/{serviceAccount}"),
            .init("PUT /api/service-accounts/{serviceAccount}/project-role", #"{"role":"viewer"}"#)),
        .init(
            .init("DELETE /api/projects/{project}/images/{spareImage}"),
            .init(
                "POST /api/vms",
                """
                {"name":"fresh","imageId":"{spareImage}","projectId":"{project}","cpu":1,"memory":1073741824,
                 "disk":10737418240,"networkId":"{network}"}
                """)),
        .init(
            .init("DELETE /api/projects/{emptyProject}"),
            .init("POST /api/security-groups", #"{"name":"fresh","projectId":"{emptyProject}"}"#)),
        .init(
            .init("DELETE /api/projects/{emptyProject}"),
            .init(
                "POST /api/networks",
                """
                {"name":"fresh","subnet":"10.9.0.0/24","projectId":"{emptyProject}","siteId":"{site}"}
                """)),
        .init(
            .init("DELETE /api/projects/{emptyProject}"),
            .init("PUT /api/projects/{emptyProject}/object-storage/{externalSite}", #"{"reservedGB":5}"#)),
        .init(
            .init("DELETE /api/sites/{externalSite}/object-storage"),
            .init("PUT /api/projects/{emptyProject}/object-storage/{externalSite}", #"{"reservedGB":5}"#),
            before:
                "DELETE FROM object_storage_keys; DELETE FROM object_storage_buckets; DELETE FROM object_storage_accounts"
        ),
        .init(
            .init("DELETE /api/projects/{project}/object-storage/{externalSite}"),
            .init("PUT /api/projects/{project}/object-storage/{externalSite}", #"{"reservedGB":7}"#),
            before: "DELETE FROM object_storage_keys; DELETE FROM object_storage_buckets"),
        .init(
            .init("DELETE /api/projects/{project}/object-storage/{externalSite}"),
            .init("POST /api/buckets", #"{"name":"fresh","projectId":"{project}","siteId":"{externalSite}"}"#),
            before: "DELETE FROM object_storage_keys; DELETE FROM object_storage_buckets"),
        .init(
            .init("DELETE /api/buckets/{bucket}"),
            .init("PUT /api/buckets/{bucket}", #"{"versioning":true}"#)),
        .init(.init("DELETE /api/buckets/{bucket}"), .init("POST /api/buckets/{bucket}/empty")),
        .init(
            .init("DELETE /api/buckets/{bucket}"),
            .init(
                "POST /api/projects/{project}/object-storage/{externalSite}/keys",
                #"{"name":"fresh","access":"read","bucketIds":["{bucket}"]}"#)),
        .init(
            .init("DELETE /api/projects/{project}/object-storage/{externalSite}/keys/{storageKey}"),
            .init("POST /api/projects/{project}/object-storage/{externalSite}/keys/{storageKey}/rotate", "{}")),
        .init(
            .init("DELETE /api/buckets/{bucket}"),
            .init("PUT /api/vms/{runningVM}/buckets/{bucket}", #"{"access":"read"}"#)),
        .init(
            .init("DELETE /api/vms/{stoppedVM}"),
            .init("PUT /api/vms/{stoppedVM}/buckets/{bucket}", #"{"access":"readWrite"}"#)),
        .init(
            .init("DELETE /api/vms/{stoppedVM}/buckets/{bucket}"),
            .init("PUT /api/vms/{stoppedVM}/buckets/{bucket}", #"{"access":"readWrite"}"#)),
        .init(
            .init("DELETE /api/organizations/{org}/ous/{emptyFolder}"),
            .init("POST /api/organizations/{org}/ous/{emptyFolder}/projects", #"{"name":"Late","description":""}"#)),
        .init(
            .init("DELETE /api/organizations/{thirdOrg}"),
            .init("POST /api/organizations/{thirdOrg}/projects", #"{"name":"Late","description":""}"#),
            before: "DELETE FROM sites WHERE organization_id = '{thirdOrg}'"),
        .init(
            .init("DELETE /api/organizations/{thirdOrg}"),
            .init("POST /api/projects/{emptyProject}/transfer", #"{"organizationId":"{org}"}"#),
            before: """
                DELETE FROM sites WHERE organization_id = '{thirdOrg}';
                DELETE FROM role_bindings WHERE node_id = '{emptyProject}';
                UPDATE projects SET organization_id = '{thirdOrg}' WHERE id = '{emptyProject}'
                """),
        .init(
            .init("DELETE /api/organizations/{org}/groups/{group}"),
            .init("POST /api/organizations/{org}/groups/{group}/members", #"{"userIds":["{member}"]}"#)),
        .init(
            .init("DELETE /api/organizations/{org}/groups/{group}"),
            .init("POST /api/projects/{project}/groups", #"{"groupID":"{group}",\#(viewer)}"#)),
        .init(.init("DELETE /api/organizations/{org}/groups/{group}"), policy(who: "group/{group}")),
        .init(.init("DELETE /api/organizations/{org}/groups/{spareGroup}"), machine("virtual_machine", "{runningVM}")),
        .init(.init("DELETE /api/service-accounts/{serviceAccount}"), machine("service_account", "{serviceAccount}")),
        // Whichever comes second is refused: sign-in fills a group with people only.
        .init(
            .init(
                "POST /api/organizations/{org}/oidc-providers",
                #"{"name":"fresh","clientID":"id","clientSecret":"secret","authorizationEndpoint":"https://idp.example.com/a","tokenEndpoint":"https://idp.example.com/t","jwksURI":"https://idp.example.com/j","groupsClaim":"groups","groupMappings":[{"claimValue":"a","groupID":"{spareGroup}"}]}"#
            ),
            machine("virtual_machine", "{runningVM}")),
        .init(.init("DELETE /api/users/{leaver}"), policy(who: "user/{leaver}")),
        .init(
            .init("DELETE /api/organizations/{org}/ous/{emptyFolder}"),
            policy(where: "organizational_unit/{emptyFolder}")),
        .init(
            .init("DELETE /api/users/{leaver}"),
            .init("POST /api/projects/{project}/members", #"{"userID":"{leaver}",\#(viewer)}"#)),
        .init(
            .init("DELETE /api/users/{leaver}"),
            .init("POST /api/organizations/{org}/groups/{group}/members", #"{"userIds":["{leaver}"]}"#)),
        .init(
            .init("DELETE /api/users/{leaver}"),
            .init("PATCH /api/organizations/{org}/members/{leaver}", #"{"role":"{editorRole}"}"#)),
        .init(.init("DELETE /api/users/{leaver}"), .init("DELETE /api/organizations/{org}/members/{leaver}")),
        .init(
            .init("DELETE /api/iam/roles/{role}"),
            .init("POST /api/projects/{project}/members", #"{"userID":"{member}","role":"{role}"}"#)),
        .init(
            .init("DELETE /api/sites/{emptySite}"),
            .init(
                "POST /api/networks",
                #"{"name":"fresh","subnet":"10.9.0.0/24","projectId":"{project}","siteId":"{emptySite}"}"#)),
        .init(
            .init("DELETE /api/sites/{emptySite}"),
            .init("POST /api/sites/{emptySite}/agents/{idleHost}")),
    ]

    /// Two requests for the one thing that only one of them can have.
    private static let contests: [DoubleFirePair] = [
        .init(
            .init("POST /api/floating-ips/{freeAddress}/attach", #"{"vmId":"{runningVM}"}"#),
            .init("POST /api/floating-ips/{freeAddress}/attach", #"{"vmId":"{stoppedVM}"}"#)),
        .init(
            .init("POST /api/floating-ips/{freeAddress}/attach", #"{"vmId":"{runningVM}"}"#),
            .init("PUT /api/networks/{network}", #"{"externalAccess":false}"#),
            before: "UPDATE floating_ips SET load_balancer_id = NULL WHERE id = '{usedAddress}'"),
        .init(
            .init("POST /api/volumes/{volume}/attach", #"{"vmId":"{runningVM}"}"#),
            .init("POST /api/volumes/{volume}/attach", #"{"vmId":"{stoppedVM}"}"#)),
        .init(
            .init("POST /api/volumes/{volume}/snapshot", #"{"name":"fresh"}"#),
            .init("POST /api/volumes/{volume}/clone", #"{"name":"copy"}"#)),
        .init(
            group("one"), group("two"),
            before: """
                INSERT INTO security_groups (id, project_id, name, is_default, generation, created_at)
                SELECT gen_random_uuid(), '{project}', 'filler-' || n, false, 1, now() FROM generate_series(1,
                  \(SecurityGroup.maxGroupsPerProject) - 1 - (SELECT count(*) FROM security_groups
                    WHERE project_id = '{project}')::int) n
                """),
        .init(
            rule(1), rule(2),
            before: """
                INSERT INTO security_group_rules (id, security_group_id, direction, ethertype, protocol,
                  port_range_min, port_range_max, created_at)
                SELECT gen_random_uuid(), '{spareSecurityGroup}', 'ingress', 'ipv4', 'tcp', 1000 + n, 1000 + n, now()
                FROM generate_series(1, \(SecurityGroup.maxRulesPerGroup) - 1 -
                  (SELECT count(*) FROM security_group_rules WHERE security_group_id = '{spareSecurityGroup}')::int) n
                """),
        .init(
            .init("POST /api/vms/{runningVM}/stop"), .init("POST /api/vms/{runningVM}/restart")),
        .init(
            .init("PATCH /api/projects/{project}/members/{grouped}", #"{"role":"{editorRole}"}"#),
            .init("DELETE /api/projects/{project}/members/{grouped}")),
        .init(
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/restore"),
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/export")),
        .init(
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/restore"),
            .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/fork", #"{"count":1}"#)),
        .init(
            .init("PUT /api/service-accounts/{serviceAccount}/project-role", #"{"role":"viewer"}"#),
            .init("PUT /api/service-accounts/{serviceAccount}/project-role", #"{"role":"editor"}"#)),
        .init(
            .init("PATCH /api/policies/{accessPolicy}", #"{"revision":1,"permissions":["vm:read"]}"#),
            .init("DELETE /api/policies/{accessPolicy}")),
    ]

    static let all = deletions + contests
}

extension DoubleFireTests {
    @Test("Two different requests at once end like one after the other", arguments: DoubleFirePair.selected)
    func pairs(_ pair: DoubleFirePair) async throws {
        let world = try await DoubleFireWorld.shared()
        let before = [Self.alive, pair.before.map(world.fill)].compactMap(\.self)
        let first = Self.call(pair.first, in: world)
        let second = Self.call(pair.second, in: world)

        // Each order needs a first request that works alone.
        let forward = try await DoubleFire.run(.sequential, world: world, before: before, first, and: second)
        let backward = try await DoubleFire.run(.sequential, world: world, before: before, second, and: first)
        for outcome in [forward, backward] {
            let reply = try #require(outcome.responses.first)
            try #require((200..<300).contains(reply.status), "a request failed alone: \(reply)")
        }
        let together = try await DoubleFire.run(.simultaneous, world: world, before: before, first, and: second)
        // One that was told no must have left nothing, whatever a retry would do.
        let refused = together.responses.map { (400..<500).contains($0.status) }
        let allowed =
            [forward.rows, backward.rows] + (refused == [false, true] ? [forward.rowsAfterFirst] : [])
            + (refused == [true, false] ? [backward.rowsAfterFirst] : [])
        let differences = allowed.map { DoubleFireDiff.between($0, together.rows, world: world) }
        let matches = differences.contains { $0.isEmpty }
        DoubleFire.report(
            "DF|pair \(pair.testDescription)|seq \(forward.responses.map(\.status)) \(backward.responses.map(\.status))"
                + "|sim \(together.responses.map(\.status))|met \(together.met)"
                + "|race \(matches ? [] : differences.map { $0.keys.sorted() })")
        for reply in together.responses where reply.status >= 500 { Issue.record("\(reply)") }
        #expect(matches, "No order gives this: \(differences)")
    }
}
