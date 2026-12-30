import Foundation
import Testing
import Vapor

@testable import App

/// One write request against the seeded world, ready to be fired.
struct DoubleFireRequest: Sendable, CustomTestStringConvertible {
    /// `METHOD /path`, with `{name}` for what the world holds.
    let line: String
    var body: String?
    var type: HTTPMediaType = .json
    var token: String? = "{adminToken}"
    var headers: [String: String] = [:]
    /// SQL that puts the world in the state this request needs.
    var before: String?
    /// Who is signed in with a browser session, instead of a token.
    var session: String?
    /// The host whose certificate the request carries. It then goes over a socket.
    var agent: String?

    /// Tells two cases of one endpoint apart.
    var note: String?

    var testDescription: String { note.map { "\(line) (\($0))" } ?? line }
    var method: HTTPMethod { HTTPMethod(rawValue: String(line.split(separator: " ")[0])) }
    var path: String { String(line.split(separator: " ")[1]) }

    init(
        _ line: String, _ body: String? = nil, type: HTTPMediaType = .json, token: String? = "{adminToken}",
        headers: [String: String] = [:], before: String? = nil, session: String? = nil, agent: String? = nil,
        note: String? = nil
    ) {
        self.line = line
        self.body = body
        self.type = type
        self.token = session == nil && agent == nil ? token : nil
        self.headers = headers
        self.before = before
        self.session = session
        self.agent = agent
        self.note = note
    }

    /// Whether this request is served by `route`.
    func matches(_ route: Route) -> Bool {
        guard route.method == method else { return false }
        let parts = path.split(separator: "?")[0].split(separator: "/").map(String.init)
        for (index, component) in route.path.enumerated() {
            if case .catchall = component { return parts.count >= index }
            guard index < parts.count else { return false }
            switch component {
            case .constant(let name): if name != parts[index] { return false }
            default: continue
            }
        }
        return parts.count == route.path.count
    }
}

extension DoubleFireRequest {
    /// What a plain second call may add, with the reason. Any other case that
    /// adds something the second time fails.
    static let repeating: [String: String] = {
        let action = "asks the host again; an Idempotency-Key makes it one request"
        let update = "the same update counts as a new version of the same settings"
        let begin = "each sign-in attempt gets its own challenge"
        return [
            "DELETE /api/vms/{stoppedVM}": action,
            "POST /api/vms": action,
            "POST /api/vms/{stoppedVM}/start": action,
            "POST /api/vms/{runningVM}/stop": action,
            "POST /api/vms/{runningVM}/restart": action,
            "POST /api/vms/{runningVM}/pause": action,
            "POST /api/vms/{pausedVM}/resume": action,
            "POST /api/vms/{runningVM}/interfaces": action,
            "POST /api/vms/{runningVM}/exec": "each call opens its own session",
            "POST /api/vms/{runningVM}/snapshots": action,
            "POST /api/sandboxes": action,
            "DELETE /api/sandboxes/{stoppedSandbox}": action,
            "POST /api/sandboxes/{stoppedSandbox}/start": action,
            "POST /api/sandboxes/{runningSandbox}/stop": action,
            "POST /api/sandboxes/{runningSandbox}/restart": action,
            "POST /api/sandboxes/{runningSandbox}/exec": "each call opens its own session",
            "POST /api/sandboxes/{runningSandbox}/snapshots": action,
            "POST /api/vm-fleet-runs": "each preview is its own; nothing runs before it is confirmed",
            "DELETE /api/vms/{runningVM}/snapshots/{vmSnapshot}": action,
            "POST /api/vms/{runningVM}/snapshots/{vmSnapshot}/restore": action,
            "POST /api/vms/{runningVM}/actions/run":
                "without a key, runs the command again; the caller decides whether that is safe",
            "DELETE /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}": action,
            "POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/restore": action,
            "POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/export": action,
            "POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/fork": action,
            "DELETE /api/volumes/{volume}": action,
            "POST /api/volumes/{volume}/io-limits": action,
            "DELETE /api/volumes/{volume}/snapshots/{volumeSnapshot}": action,
            "POST /api/volumes/{volume}/snapshots/{volumeSnapshot}/restore": action,
            "POST /api/volumes/{volume}/snapshots/{volumeSnapshot}/export": action,
            "DELETE /api/vms/{runningVM}/interfaces/{runningVMInterface}": action,
            "PUT /api/sites/{cephSite}/ceph-cluster/upgrade": "asks the cluster again for the same release",
            "POST /api/organizations/{org}/webhooks/{webhook}/test": "sends another test event",
            "PUT /api/sites/{emptySite}/object-storage": update,
            "PUT /api/sites/{cephSite}/object-storage/managed": update,
            "PUT /api/load-balancers/{loadBalancer}": update,
            "PUT /api/load-balancers/{loadBalancer}/listeners/{listener}": update,
            "POST /api/floating-ips": "without a key, a second address is a valid request",
            "PUT /api/dns-zones/{zone}/records/{record}": update,
            "POST /organizations/{org}/settings/scim-tokens":
                "every key is shown once, so a retry has to make another",
            "POST /api/api-keys": "every key is shown once, so a retry has to make another",
            "POST /oauth/device_authorization": "each device code is its own sign-in",
            "PATCH /api/iam/roles/{role}": update,
            "PATCH /api/iam/guardrails/{guardrail}": update,
            "POST /oauth/token (refresh)": "a refresh token that is used twice ends the session",
            "POST /auth/login/begin": begin,
            "PATCH /api/iam/policies/{policy}": update,
            "POST /auth/claim/begin": begin,
            "POST /api/users/me/passkeys/begin": begin,
            "POST /auth/register/begin": begin,
        ]
    }()

    var repeats: String? { Self.repeating[testDescription] }

    /// Write routes that no case fires, with the reason.
    static let excused: [String: String] = [
        "POST /api/authorization/check": "a read that takes a body",
        "POST /api/authorization/who-can": "a read that takes a body",
        "POST /api/policies/preview": "a read that takes a body",
        "POST /api/policies/lookup": "a read that takes a body",
        "POST /api/policies/plan": "a read that takes a body",
        "POST /api/iam/policies/validate": "a read that takes a body",
        "POST /api/iam/roles/validate": "a read that takes a body",
        "POST /agent/sandboxes/:sandboxID/idle-admission": "a read that takes a body",
        "POST /api/vms/:vmID/console/vnc": "needs the host's own socket on the replica; the ticket is kept in memory",
        "POST /api/sandboxes/:sandboxID/exec/run": "needs a guest that answers; it stores nothing exec does not",
        "PUT /api/sandboxes/:sandboxID/files": "needs a guest that answers; it stores nothing",
        "POST /auth/dbsc/start": "changes the session only, which Valkey stores with compare-and-set (ValkeySessions)",
        "POST /auth/dbsc/refresh":
            "changes the session only, which Valkey stores with compare-and-set (ValkeySessions)",
    ]

    /// `DOUBLE_FIRE_ONLY=volumes` runs the cases whose line contains that text.
    static let selected: [DoubleFireRequest] = {
        guard let only = Environment.get("DOUBLE_FIRE_ONLY") else { return all }
        let pattern = try! NSRegularExpression(pattern: only)
        return all.filter {
            pattern.firstMatch(in: $0.line, range: NSRange($0.line.startIndex..., in: $0.line)) != nil
        }
    }()

    static let all: [DoubleFireRequest] =
        workloads + volumes + networks + people + sites + ceph + integrations + directory + access
        + signIn + agents

    static let workloads: [DoubleFireRequest] = [
        .init(
            "POST /api/vms",
            """
            {"name":"fresh","imageId":"{image}","projectId":"{project}","cpu":1,"memory":1073741824,
             "disk":10737418240,"networkId":"{network}"}
            """),
        .init("PUT /api/vms/{runningVM}", #"{"description":"changed"}"#),
        .init("PATCH /api/vms/{runningVM}", #"{"tags":{"a":"b"}}"#),
        .init("DELETE /api/vms/{stoppedVM}"),
        .init(
            "PUT /api/vms/{runningVM}/guest-config",
            #"{"guestConfig":{"packages":[],"files":[],"services":[],"sysctls":[{"key":"vm.swappiness","value":"10"}]}}"#
        ),
        .init("PUT /api/vms/{runningVM}/certificate-issuance", #"{"enabled":true}"#),
        .init("POST /api/vms/{stoppedVM}/start"),
        .init(
            "POST /api/vms/{stoppedVM}/retry-placement",
            before: """
                UPDATE vms SET hypervisor_id = NULL, status = 'Error', convergence_phase = 'degraded',
                  failed_generation = generation, generation = generation + 1 WHERE id = '{stoppedVM}';
                DELETE FROM volume_replicas WHERE volume_id IN (SELECT id FROM volumes WHERE vm_id = '{stoppedVM}');
                UPDATE volumes SET attached_agent_id = NULL, reconciler_agent_id = NULL WHERE vm_id = '{stoppedVM}'
                """),
        .init("POST /api/vms/{runningVM}/stop"),
        .init("POST /api/vms/{runningVM}/restart"),
        .init("POST /api/vms/{runningVM}/pause"),
        .init("POST /api/vms/{pausedVM}/resume"),
        .init("POST /api/vms/{runningVM}/interfaces", #"{"networkId":"{emptyNetwork}"}"#),
        .init("DELETE /api/vms/{runningVM}/interfaces/{runningVMInterface}"),
        .init(
            "POST /api/vms/{runningVM}/interfaces/{runningVMInterface}/retry",
            before: """
                UPDATE vms SET generation = 9, observed_generation = 8, failed_generation = 9,
                  convergence_phase = 'degraded' WHERE id = '{runningVM}';
                UPDATE vm_network_interfaces SET attach_generation = 9 WHERE id = '{runningVMInterface}'
                """),
        .init("POST /api/vms/{runningVM}/exec", #"{"command":["true"]}"#),
        .init("POST /api/vms/{runningVM}/actions/run", #"{"command":["true"]}"#),
        .init("POST /api/vms/{movableVM}/migrate", #"{"targetAgentId":"{target}"}"#),
        .init("POST /api/vms/{runningVM}/snapshots", #"{"name":"s"}"#),
        .init(
            "POST /api/sandboxes",
            """
            {"name":"fresh","image":"docker.io/library/alpine:3","projectId":"{project}","cpus":1,
             "memory":268435456,"networkId":"{network}"}
            """),
        .init("PUT /api/sandboxes/{runningSandbox}", #"{"name":"renamed"}"#),
        .init("PUT /api/sandboxes/{runningSandbox}/certificate-issuance", #"{"enabled":true}"#),
        .init("DELETE /api/sandboxes/{stoppedSandbox}"),
        .init("POST /api/sandboxes/{stoppedSandbox}/start"),
        .init("POST /api/sandboxes/{runningSandbox}/stop"),
        .init("POST /api/sandboxes/{runningSandbox}/restart"),
        .init("POST /api/sandboxes/{runningSandbox}/exec", #"{"command":["true"]}"#),
        .init("POST /api/sandboxes/{runningSandbox}/snapshots", #"{"name":"s"}"#),
        .init("POST /api/vm-fleet-runs", #"{"selector":"project={project}","command":["true"]}"#),
        .init("POST /api/vm-fleet-runs/{fleetRun}/confirm", #"{"vmIDs":[{fleetVMs}]}"#),
        .init("POST /api/vms/{runningVM}/exec-sessions/{execSession}/terminate"),
        .init("POST /api/vms/{movingVM}/migrations/{migration}/cancel", #"{}"#),
        .init("PUT /api/vms/{runningVM}/snapshots/{vmSnapshot}", #"{"labels":{"tier":"web"}}"#),
        .init("DELETE /api/vms/{runningVM}/snapshots/{vmSnapshot}"),
        .init("POST /api/vms/{runningVM}/snapshots/{vmSnapshot}/restore"),
        .init("POST /api/sandboxes/{runningSandbox}/ports/3000/preview", #"{"path":"/"}"#),
        .init("PUT /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}", #"{"labels":{"tier":"web"}}"#),
        .init("DELETE /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}"),
        .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/restore"),
        .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/fork", #"{"count":2}"#),
        .init("POST /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/export"),
    ]

    static let volumes: [DoubleFireRequest] = [
        .init("POST /api/volumes", #"{"name":"fresh","projectId":"{project}","sizeGB":1}"#),
        .init("PUT /api/volumes/{volume}", #"{"description":"changed"}"#),
        .init("DELETE /api/volumes/{volume}"),
        .init("POST /api/volumes/{volume}/attach", #"{"vmId":"{stoppedVM}"}"#),
        .init("POST /api/volumes/{attachedVolume}/detach"),
        .init("POST /api/volumes/{volume}/resize", #"{"sizeGB":20}"#),
        .init("POST /api/volumes/{volume}/io-limits", #"{"iopsTotal":100}"#),
        .init("POST /api/volumes/{volume}/snapshot", #"{"name":"s"}"#),
        .init("POST /api/volumes/{volume}/clone", #"{"name":"copy"}"#),
        .init("PUT /api/volumes/{volume}/snapshots/{volumeSnapshot}", #"{"labels":{"tier":"web"}}"#),
        .init("DELETE /api/volumes/{volume}/snapshots/{volumeSnapshot}"),
        .init("POST /api/volumes/{volume}/snapshots/{volumeSnapshot}/restore"),
        .init("POST /api/volumes/{volume}/snapshots/{volumeSnapshot}/export"),
        .init(
            "POST /api/projects/{project}/images",
            #"{"name":"fresh","sourceURL":"https://images.example.com/a.qcow2"}"#),
        .init(
            "POST /api/projects/{project}/images",
            """
            --x\r\nContent-Disposition: form-data; name="name"\r\n\r\nuploaded\r\n--x\r\n\
            Content-Disposition: form-data; name="file"; filename="a.raw"\r\n\
            Content-Type: application/octet-stream\r\n\r\nraw disk\r\n--x--\r\n
            """, type: HTTPMediaType(type: "multipart", subType: "form-data", parameters: ["boundary": "x"])),
        .init("PUT /api/projects/{project}/images/{image}", #"{"description":"changed"}"#),
        .init("DELETE /api/projects/{project}/images/{spareImage}"),
        .init(
            "POST /api/projects/{project}/images/{spareImage}/artifacts/fetch",
            #"{"kind":"kernel","sourceURL":"https://images.example.com/k"}"#),
        .init("DELETE /api/projects/{project}/images/{spareImage}/artifacts/disk-image"),
        .init(
            "POST /api/projects/{project}/images/{spareImage}/artifacts",
            """
            --x\r\nContent-Disposition: form-data; name="kind"\r\n\r\nkernel\r\n--x\r\n\
            Content-Disposition: form-data; name="file"; filename="vmlinux"\r\n\
            Content-Type: application/octet-stream\r\n\r\n\u{7f}ELFkernel\r\n--x--\r\n
            """, type: HTTPMediaType(type: "multipart", subType: "form-data", parameters: ["boundary": "x"])),
    ]

    static let networks: [DoubleFireRequest] = [
        .init(
            "POST /api/networks",
            #"{"name":"fresh","subnet":"10.9.0.0/24","projectId":"{project}","siteId":"{site}"}"#),
        .init("PUT /api/networks/{emptyNetwork}", #"{"name":"renamed"}"#),
        .init("DELETE /api/networks/{emptyNetwork}"),
        .init("PUT /api/networks/{emptyNetwork}/announcement", #"{}"#),
        .init("POST /api/networks/{emptyNetwork}/acl"),
        .init("DELETE /api/networks/{aclNetwork}/acl"),
        .init(
            "POST /api/networks/{aclNetwork}/acl/rules",
            #"{"ruleNumber":200,"direction":"ingress","ethertype":"ipv4","action":"deny","remoteCIDR":"10.0.0.0/8"}"#),
        .init("DELETE /api/networks/{aclNetwork}/acl/rules/{aclRule}"),
        .init(
            "POST /api/load-balancers",
            #"{"name":"fresh","projectId":"{project}","logicalNetworkId":"{network}","protocol":"tcp"}"#),
        .init("PUT /api/load-balancers/{loadBalancer}", #"{"name":"renamed"}"#),
        .init("DELETE /api/load-balancers/{loadBalancer}"),
        .init("POST /api/load-balancers/{loadBalancer}/listeners", #"{"port":443,"backendPort":8443}"#),
        .init(
            "PUT /api/load-balancers/{loadBalancer}/listeners/{listener}", #"{"port":81,"backendPort":8081}"#),
        .init("DELETE /api/load-balancers/{loadBalancer}/listeners/{listener}"),
        .init("POST /api/load-balancers/{loadBalancer}/backends", #"{"ipAddress":"10.1.0.201"}"#),
        .init("DELETE /api/load-balancers/{loadBalancer}/backends/{backend}"),
        .init(
            "POST /api/floating-ip-pools",
            #"{"name":"fresh","cidr":"192.0.2.0/28","siteId":"{site}","organizationId":"{org}"}"#),
        .init("PUT /api/floating-ip-pools/{sparePool}", #"{"siteId":"{emptySite}"}"#),
        .init("DELETE /api/floating-ip-pools/{sparePool}"),
        .init("POST /api/floating-ips", #"{"poolId":"{pool}","projectId":"{project}"}"#),
        .init("PUT /api/floating-ips/{usedAddress}", #"{"labels":{"tier":"web"}}"#),
        .init("DELETE /api/floating-ips/{freeAddress}"),
        .init("POST /api/floating-ips/{freeAddress}/attach", #"{"vmId":"{runningVM}"}"#),
        .init("POST /api/floating-ips/{usedAddress}/detach"),
        .init("POST /api/security-groups", #"{"name":"fresh","projectId":"{project}"}"#),
        .init("PUT /api/security-groups/{securityGroup}", #"{"name":"renamed"}"#),
        .init("DELETE /api/security-groups/{spareSecurityGroup}"),
        .init(
            "POST /api/security-groups/{securityGroup}/rules",
            #"{"direction":"ingress","ethertype":"ipv4","protocolName":"tcp","portRangeMin":443,"portRangeMax":443}"#),
        .init("DELETE /api/security-groups/{securityGroup}/rules/{securityGroupRule}"),
        .init("POST /api/security-groups/{securityGroup}/attach", #"{"vmId":"{runningVM}"}"#),
        .init("POST /api/security-groups/{securityGroup}/detach", #"{"vmId":"{stoppedVM}"}"#),
        .init("POST /api/dns-zones", #"{"name":"fresh.internal","projectId":"{project}"}"#),
        .init("PUT /api/dns-zones/{zone}", #"{"description":"changed"}"#),
        .init("DELETE /api/dns-zones/{spareZone}"),
        .init("PUT /api/dns-zones/{zone}/inbound", #"{"enabled":true}"#),
        .init("POST /api/dns-zones/{zone}/records", #"{"name":"b","type":"A","value":"10.1.0.10"}"#),
        .init("PUT /api/dns-zones/{zone}/records/{record}", #"{"value":"10.1.0.11"}"#),
        .init("DELETE /api/dns-zones/{zone}/records/{record}"),
        .init("POST /api/dns-zones/{zone}/networks", #"{"networkId":"{emptyNetwork}","primary":true}"#),
        .init("DELETE /api/dns-zones/{zone}/networks/{zonedNetwork}"),
    ]

    static let people: [DoubleFireRequest] = [
        .init("POST /api/users", #"{"username":"fresh","email":"fresh@example.com","displayName":"Fresh"}"#),
        .init(
            "POST /api/users/register",
            #"{"username":"signup","email":"signup@example.com","displayName":"Sign Up"}"#, token: nil),
        .init("PUT /api/users/{member}", #"{"displayName":"Changed"}"#),
        .init("DELETE /api/users/{leaver}"),
        .init("POST /api/organizations", #"{"name":"Fresh","description":""}"#),
        .init("PUT /api/organizations/{org}", #"{"description":"changed"}"#),
        .init(
            "DELETE /api/organizations/{thirdOrg}",
            before: "DELETE FROM sites WHERE organization_id = '{thirdOrg}'"),
        .init("POST /api/organizations/{secondOrg}/switch"),
        .init(
            "POST /api/organizations/{org}/members", #"{"userEmail":"outsider@example.com","role":"{viewerRole}"}"#),
        .init("PATCH /api/organizations/{org}/members/{member}", #"{"role":"{editorRole}"}"#),
        .init("DELETE /api/organizations/{org}/members/{member}"),
        .init("POST /api/organizations/{org}/invitations/{invitation}/accept", token: "{inviteeToken}"),
        .init("DELETE /api/organizations/{org}/invitations/{invitation}"),
        .init("POST /api/organizations/{org}/ous", #"{"name":"Fresh","description":""}"#),
        .init("PUT /api/organizations/{org}/ous/{folder}", #"{"description":"changed"}"#),
        .init("DELETE /api/organizations/{org}/ous/{emptyFolder}"),
        .init("POST /api/organizations/{org}/ous/{movingFolder}/move", #"{"newParentOuId":"{folder}"}"#),
        .init("POST /api/organizations/{org}/ous/{folder}/ous", #"{"name":"Child","description":""}"#),
        .init(
            "POST /api/organizations/{org}/ous/{folder}/members", #"{"userID":"{member}","role":"{viewerRole}"}"#),
        .init("PATCH /api/organizations/{org}/ous/{folder}/members/{grouped}", #"{"role":"{editorRole}"}"#),
        .init("DELETE /api/organizations/{org}/ous/{folder}/members/{grouped}"),
        .init(
            "POST /api/organizations/{org}/ous/{folder}/groups", #"{"groupID":"{group}","role":"{viewerRole}"}"#),
        .init("DELETE /api/organizations/{org}/ous/{folder}/groups/{spareGroup}"),
        .init("POST /api/organizations/{org}/groups", #"{"name":"Fresh","description":""}"#),
        .init("PUT /api/organizations/{org}/groups/{group}", #"{"name":"Renamed"}"#),
        .init("DELETE /api/organizations/{org}/groups/{group}"),
        .init("POST /api/organizations/{org}/groups/{group}/members", #"{"userIds":["{member}"]}"#),
        .init("DELETE /api/organizations/{org}/groups/{group}/members", #"{"userIds":["{grouped}"]}"#),
        .init("DELETE /api/organizations/{org}/groups/{group}/members/{grouped}"),
        .init(
            "POST /api/organizations/{org}/groups/{group}/machines",
            #"{"machines":[{"type":"virtual_machine","id":"{runningVM}"}]}"#),
        .init("DELETE /api/organizations/{org}/groups/{machineGroup}/machines/service_account/{serviceAccount}"),
        .init("POST /api/hierarchy/repair", #"{"repairAll":true}"#),
        .init("PUT /api/projects/{project}", #"{"description":"changed"}"#),
        .init("DELETE /api/projects/{emptyProject}"),
        .init("POST /api/projects/{emptyProject}/transfer", #"{"organizationalUnitId":"{folder}"}"#),
        .init("POST /api/projects/{project}/environments", #"{"environment":"fresh"}"#),
        .init("DELETE /api/projects/{project}/environments/spare"),
        .init("POST /api/organizations/{org}/projects", #"{"name":"Fresh","description":""}"#),
        .init("POST /api/organizations/{org}/ous/{folder}/projects", #"{"name":"Fresh","description":""}"#),
        .init("POST /api/projects/{project}/members", #"{"userID":"{member}","role":"{viewerRole}"}"#),
        .init("PATCH /api/projects/{project}/members/{grouped}", #"{"role":"{editorRole}"}"#),
        .init("DELETE /api/projects/{project}/members/{grouped}"),
        .init("DELETE /api/projects/{project}/resource-bindings/{resourceBinding}"),
        .init("POST /api/projects/{project}/groups", #"{"groupID":"{group}","role":"{viewerRole}"}"#),
        .init("DELETE /api/projects/{project}/groups/{spareGroup}"),
    ]

    private static let quotaBody =
        #"{"name":"fresh","maxVCPUs":10,"maxMemoryGB":10,"maxStorageGB":100,"maxVMs":5}"#
    private static let policy =
        """
        {"kind":"burstable","cpuAllocationRatio":2,"memoryAllocationRatio":1,"cpuWeight":100,"memoryHighPercent":90,
         "hardLimitPolicy":"guestAndBackend","maxCPUPressure10":50,"maxMemoryPressure10":50,
         "maxTelemetryAgeSeconds":60}
        """

    static let sites: [DoubleFireRequest] = [
        .init("POST /api/sites", #"{"name":"fresh","organizationId":"{org}"}"#),
        .init("PUT /api/sites/{site}", #"{"description":"changed"}"#),
        .init("DELETE /api/sites/{emptySite}"),
        .init(
            "PUT /api/sites/{emptySite}/burstable-policy", #"{"expectedRevision":1,"policy":\#(policy)}"#),
        .init("PUT /api/sites/{emptySite}/uplink", #"{"type":"lan","gateway":"192.0.2.1/24"}"#),
        .init("PUT /api/sites/{emptySite}/uplink-addresses", #"{"cidr":"192.0.2.0/24"}"#),
        .init(
            "POST /api/sites/{site}/uplink-addresses/move",
            before: """
                UPDATE sites SET uplink_cidr = '192.0.2.0/24' WHERE id = '{site}';
                INSERT INTO site_uplink_addresses (id, site_id, project_id, address, on_uplink_switch)
                SELECT gen_random_uuid(), '{site}', id, host('192.0.2.10'::inet + row_number() OVER ()::int), false
                FROM projects
                """),
        .init("POST /api/sites/{emptySite}/agents/{idleHost}"),
        .init(
            "POST /api/sites/{emptySite}/ceph-cluster",
            """
            {"fsid":"21111111-2222-3333-4444-555555555555","monEndpoints":["v2:10.0.0.1:3300"],
             "clientName":"client.strato","keyring":"[client.strato]\\nkey = AQBSdFhcAAAAABAAzO1T3NFuXzPwNQIlnKAuzw==\\n"}
            """),
        .init(
            "POST /api/sites/{bareSite}/ceph-cluster/managed",
            #"{"storageControllerAgentId":"{bareHost}","replicaCount":1}"#),
        .init("PATCH /api/storage-devices/{disk}", #"{"osdEligible":true}"#),
        .init(
            "POST /api/agent-enrollments", #"{"agentName":"fresh-host","siteId":"{site}","organizationId":"{org}"}"#),
        .init("POST /api/agent-enrollments/bootstrap", token: "{enrollmentToken}"),
        .init("DELETE /api/agent-enrollments/{enrollment}"),
        .init("PATCH /api/agents/{idleHost}", #"{"autoUpdate":true}"#),
        .init("DELETE /api/agents/{idleHost}"),
        .init("POST /api/agents/{idleHost}/actions/force-offline"),
        .init("POST /api/agents/{idleHost}/actions/resume"),
        .init("POST /api/agents/{host}/actions/cordon"),
        .init(
            "POST /api/agents/{host}/actions/uncordon",
            before: "UPDATE agents SET cordoned = true, drain_status = 'finished' WHERE id = '{host}'"),
        .init("POST /api/agents/{host}/actions/drain"),
        .init(
            "DELETE /api/agents/{host}/actions/drain",
            before: "UPDATE agents SET cordoned = true, drain_status = 'running' WHERE id = '{host}'"),
        .init("POST /api/agents/{idleHost}/actions/renew-credentials"),
        .init("POST /api/agents/{idleHost}/actions/update", #"{"targetVersion":"9.9.9"}"#),
        .init("DELETE /api/agents/{idleHost}/actions/update"),
        .init("POST /api/release/actions/check-hosts"),
        .init("POST /api/agents/{idleHost}/actions/adopt-workloads", #"{"fromAgentId":"{deadHost}"}"#),
        .init("PUT /api/quotas/{quota}", #"{"maxVMs":60}"#),
        .init(
            "DELETE /api/quotas/{emptyQuota}"),
        .init("POST /api/organizations/{org}/quotas", quotaBody),
        .init("POST /api/organizations/{org}/ous/{folder}/quotas", quotaBody),
        .init("POST /api/projects/{project}/quotas", quotaBody),
    ]

    static let ceph: [DoubleFireRequest] = [
        .init(
            "PUT /api/sites/{externalSite}/ceph-cluster",
            #"{"monEndpoints":["v2:10.0.0.1:3300"],"clientName":"client.strato"}"#),
        .init(
            "DELETE /api/sites/{externalSite}/ceph-cluster",
            before: """
                DELETE FROM vm_migrations; DELETE FROM volumes WHERE name LIKE 'root-%';
                DELETE FROM storage_pools WHERE mode = 'ceph'; DELETE FROM ceph_project_accesses
                """),
        .init(
            "PUT /api/sites/{externalSite}/ceph-cluster/projects/{emptyProject}",
            """
            {"clientName":"client.q","keyring":"[client.q]\\nkey = AQBSdFhcAAAAABAAzO1T3NFuXzPwNQIlnKAuzw==\\n\
             caps mon = \\"profile rbd\\"\\ncaps mgr = \\"profile rbd pool=rbd namespace=q\\"\\n\
             caps osd = \\"profile rbd pool=rbd namespace=q\\"\\n",
             "storagePoolName":"fresh","cephPoolName":"rbd","namespace":"q"}
            """),
        .init(
            "DELETE /api/sites/{externalSite}/ceph-cluster/projects/{project}?cephxRevoked=true",
            before: """
                DELETE FROM vm_migrations; DELETE FROM volumes WHERE name LIKE 'root-%';
                """),
        .init(
            "PUT /api/sites/{emptySite}/object-storage",
            #"{"endpoint":"https://s3.example.com","accessKey":"admin","secretKey":"secret"}"#),
        .init(
            "PUT /api/sites/{cephSite}/object-storage/managed",
            """
            {"hostname":"s3.example.com","virtualAddress":"10.0.0.250","certificate":"{gatewayCertificate}",
             "privateKey":"{gatewayCertificateKey}"}
            """),
        .init(
            "DELETE /api/sites/{externalSite}/object-storage",
            before:
                "DELETE FROM object_storage_keys; DELETE FROM object_storage_buckets; DELETE FROM object_storage_accounts"
        ),
        .init("PUT /api/projects/{project}/object-storage/{externalSite}", #"{"reservedGB":7}"#),
        .init(
            "DELETE /api/projects/{project}/object-storage/{externalSite}",
            before: "DELETE FROM object_storage_keys; DELETE FROM object_storage_buckets"),
        .init(
            "POST /api/buckets",
            #"{"name":"fresh","projectId":"{project}","siteId":"{externalSite}","publicRead":true}"#),
        .init("PUT /api/buckets/{bucket}", #"{"versioning":true,"expirationDays":7,"labels":{"tier":"prod"}}"#),
        .init("DELETE /api/buckets/{bucket}"),
        .init("POST /api/buckets/{bucket}/empty"),
        .init(
            "POST /api/projects/{project}/object-storage/{externalSite}/keys",
            #"{"name":"fresh","access":"readWrite","bucketIds":["{bucket}"]}"#),
        .init("DELETE /api/projects/{project}/object-storage/{externalSite}/keys/{storageKey}"),
        .init(
            "POST /api/projects/{project}/object-storage/{externalSite}/keys/{storageKey}/rotate",
            #"{"overlapHours":1}"#),
        .init("PUT /api/vms/{runningVM}/buckets/{bucket}", #"{"access":"readWrite"}"#),
        .init("DELETE /api/vms/{stoppedVM}/buckets/{bucket}"),
        .init(
            "PUT /api/sites/{cephSite}/ceph-cluster/storage-controller",
            #"{"storageControllerAgentId":"{cephMonitorHost}"}"#),
        .init("PUT /api/sites/{cephSite}/ceph-cluster/hosts/{cephHost}"),
        .init("DELETE /api/sites/{cephSite}/ceph-cluster/hosts/{cephHost}"),
        .init("PUT /api/sites/{cephSite}/ceph-cluster/osds/3"),
        .init("DELETE /api/sites/{cephSite}/ceph-cluster/osds/3"),
        .init("PUT /api/sites/{cephSite}/ceph-cluster/replica-count", #"{"replicaCount":3}"#),
        .init(
            "PUT /api/sites/{cephSite}/ceph-cluster/upgrade", #"{"containerImage":"quay.io/ceph/ceph:v20.2.1"}"#),
        .init("DELETE /api/sites/{cephSite}/ceph-cluster/upgrade"),
        .init(
            "PUT /api/sites/{cephSite}/ceph-cluster/projects/{project}/managed", #"{"storagePoolName":"fresh"}"#),
    ]

    private static let scim = HTTPMediaType(type: "application", subType: "scim+json")
    private static let user = "urn:ietf:params:scim:schemas:core:2.0:User"
    private static let group = "urn:ietf:params:scim:schemas:core:2.0:Group"
    private static let patch = "urn:ietf:params:scim:api:messages:2.0:PatchOp"

    static let directory: [DoubleFireRequest] = [
        .init(
            "POST /organizations/{org}/scim/v2/Users",
            """
            {"schemas":["\(user)"],"userName":"hired","externalId":"ext-2","displayName":"Hired",
             "emails":[{"value":"hired@example.com","primary":true}],"active":true}
            """, type: scim, token: "{directoryToken}"),
        .init(
            "PUT /organizations/{org}/scim/v2/Users/{provisioned}",
            """
            {"schemas":["\(user)"],"userName":"provisioned","externalId":"ext-1","displayName":"Changed",
             "emails":[{"value":"provisioned@example.com","primary":true}],"active":true}
            """, type: scim, token: "{directoryToken}"),
        .init(
            "PATCH /organizations/{org}/scim/v2/Users/{provisioned}",
            #"{"schemas":["\#(patch)"],"Operations":[{"op":"replace","path":"active","value":false}]}"#,
            type: scim, token: "{directoryToken}"),
        .init(
            "DELETE /organizations/{org}/scim/v2/Users/{provisioned}", token: "{directoryToken}"),
        .init(
            "POST /organizations/{org}/scim/v2/Groups",
            """
            {"schemas":["\(group)"],"displayName":"Hires","externalId":"ext-3",
             "members":[{"value":"{provisioned}"}]}
            """, type: scim, token: "{directoryToken}"),
        .init(
            "PUT /organizations/{org}/scim/v2/Groups/{group}",
            """
            {"schemas":["\(group)"],"displayName":"Group","externalId":"ext-group",
             "members":[{"value":"{provisioned}"},{"value":"{member}"}]}
            """, type: scim, token: "{directoryToken}"),
        .init(
            "PATCH /organizations/{org}/scim/v2/Groups/{group}",
            """
            {"schemas":["\(patch)"],"Operations":[{"op":"add","path":"members","value":[{"value":"{provisioned}"}]}]}
            """, type: scim, token: "{directoryToken}"),
        .init("DELETE /organizations/{org}/scim/v2/Groups/{group}", token: "{directoryToken}"),
        .init(
            "POST /api/organizations/{org}/ssf-streams",
            #"{"name":"fresh","transmitterURL":"https://login.example.com","deliveryMethod":"push"}"#),
        .init("PUT /api/organizations/{org}/ssf-streams/{pushStream}", #"{"name":"renamed"}"#),
        .init("DELETE /api/organizations/{org}/ssf-streams/{pushStream}"),
        .init("POST /api/organizations/{org}/ssf-streams/{newStream}/register"),
        .init("POST /api/organizations/{org}/ssf-streams/{pushStream}/verify"),
        .init("POST /api/organizations/{org}/ssf-streams/{pollStream}/poll"),
        .init(
            "POST /ssf/events/{pushStream}", "{securityEvent}",
            type: HTTPMediaType(type: "application", subType: "secevent+jwt"), token: "{pushToken}"),
    ]

    static let signIn: [DoubleFireRequest] = [
        .init(
            "POST /oauth/token",
            #"{"grant_type":"urn:ietf:params:oauth:grant-type:device_code","device_code":"{approvedDeviceCode}"}"#,
            token: nil),
        .init(
            "POST /oauth/token", #"{"grant_type":"refresh_token","refresh_token":"{cliRefresh}"}"#, token: nil,
            note: "refresh"),
        .init("POST /oauth/revoke", #"{"token":"{spareCLIRefresh}"}"#, token: nil),
        .init("POST /api/oauth/device/{pendingCode}/approve", session: "{admin}"),
        .init("POST /api/oauth/device/{pendingCode}/deny"),
        .init("DELETE /api/oauth/sessions/{spareCLISession}"),
        .init("POST /auth/login/begin", #"{"username":"member"}"#, token: nil),
        .init("POST /auth/claim/begin", #"{"token":"{claim}"}"#, token: nil),
        .init("POST /auth/register/begin", #"{"username":"member"}"#, session: "{member}"),
        .init(
            "POST /auth/login/finish", #"{"challenge":"{loginChallenge}","response":{loginResponse}}"#, token: nil),
        .init(
            "POST /auth/claim/finish",
            #"{"token":"{claim}","challenge":"{claimChallenge}","response":{claimResponse}}"#, token: nil),
        .init(
            "POST /auth/register/finish",
            #"{"challenge":"{registrationChallenge}","response":{registrationResponse}}"#, session: "{member}"),
        .init(
            "POST /api/users/me/passkeys/finish",
            #"{"challenge":"{passkeyAddChallenge}","response":{passkeyAddResponse}}"#, session: "{member}"),
        .init("POST /api/users/me/passkeys/begin", session: "{member}"),
        .init("PATCH /api/users/me/passkeys/{passkey}", #"{"name":"renamed"}"#, session: "{member}"),
        .init("DELETE /api/users/me/passkeys/{sparePasskey}", session: "{member}"),
        .init("POST /auth/logout", session: "{member}"),
    ]

    private static let signingRequest =
        "MIH8MIGjAgEAMAwxCjAIBgNVBAMMAXgwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQEGnzc2nPmvyPKLK4DSQg7LBCbGSKJLj1F1ngxtbso"
        + "c5ybJx56yNWL2Xdrw3qLfQRm2Cz4SQJPziXrdlWmlMapoDUwMwYJKoZIhvcNAQkOMSYwJDAiBgNVHREEGzAZhhdzcGlmZmU6Ly9zdHJhdG8u"
        + "bG9jYWwveDAKBggqhkjOPQQDAgNIADBFAiAHy6AQfCKrhZomQPxMR0xsrAg42opckKSxqNkofxX4lgIhALuTCqTZ5XzZx2fPt32yHyWgjkOp"
        + "CmT7OrTOYmzX5aSW"

    private static let wantedExport = """
        UPDATE volume_snapshots SET export_desired = true WHERE id = '{volumeSnapshot}';
        INSERT INTO volume_snapshot_exports (id, snapshot_id, project_id, environment, chain_length, volume_size)
        VALUES (gen_random_uuid(), '{volumeSnapshot}', '{project}', 'development', 1, 1073741824)
        """

    static let agents: [DoubleFireRequest] = [
        .init("POST /agent/vms/{runningVM}/jwt-svid", #"{"audiences":["strato"]}"#, agent: "host"),
        .init(
            "POST /agent/vms/{certifiedVM}/x509-svid",
            #"{"placementGeneration":{certifiedVMPlacement},"certificateSigningRequest":"\#(signingRequest)"}"#,
            agent: "host"),
        .init(
            "POST /agent/sandboxes/{certifiedSandbox}/x509-svid",
            #"{"placementGeneration":{certifiedSandboxPlacement},"certificateSigningRequest":"\#(signingRequest)"}"#,
            agent: "host"),
        .init(
            "PUT /agent/volume-snapshots/{volumeSnapshot}/exports/00000000-0000-0000-0000-00000000000a/parts/0", "one",
            before: wantedExport, agent: "host"),
        .init(
            "PUT /agent/volume-snapshots/{volumeSnapshot}/exports/00000000-0000-0000-0000-00000000000a",
            #"{"partCount":1,"incremental":false}"#,
            before: wantedExport + """
                ;
                INSERT INTO volume_snapshot_export_parts (export_id, attempt_id, number, object_id, size_bytes, sha256)
                SELECT id, '00000000-0000-0000-0000-00000000000a', 0, gen_random_uuid(), 3, 'aa'
                FROM volume_snapshot_exports
                """, agent: "host"),
        .init(
            "PUT /api/sandboxes/{stoppedSandbox}/snapshots/{sandboxSnapshot}/artifacts/memory", "memory",
            type: HTTPMediaType(type: "application", subType: "octet-stream"),
            before: "UPDATE sandbox_snapshots SET export_desired = true WHERE id = '{sandboxSnapshot}'", agent: "host"),
    ]

    static let integrations: [DoubleFireRequest] = [
        .init(
            "POST /api/organizations/{org}/webhooks",
            #"{"name":"fresh","url":"https://hooks.example.com/b","eventTypes":["operation.failed"]}"#),
        .init("PUT /api/organizations/{org}/webhooks/{webhook}", #"{"name":"renamed"}"#),
        .init("DELETE /api/organizations/{org}/webhooks/{webhook}"),
        .init("POST /api/organizations/{org}/webhooks/{webhook}/rotate-secret"),
        .init("POST /api/organizations/{org}/webhooks/{webhook}/test"),
        .init("POST /api/organizations/{org}/webhooks/{webhook}/deliveries/{delivery}/redeliver"),
        .init(
            "POST /api/organizations/{org}/oidc-providers",
            """
            {"name":"fresh","clientID":"c","clientSecret":"s","authorizationEndpoint":"https://idp.example.com/a",
             "tokenEndpoint":"https://idp.example.com/t","jwksURI":"https://idp.example.com/k"}
            """),
        .init("PUT /api/organizations/{org}/oidc-providers/{oidcProvider}", #"{"name":"renamed"}"#),
        .init("DELETE /api/organizations/{org}/oidc-providers/{oidcProvider}"),
        .init("POST /api/organizations/{org}/oidc-providers/{oidcProvider}/test"),
        .init("POST /organizations/{org}/settings/scim-tokens", #"{"name":"fresh"}"#),
        .init("PATCH /organizations/{org}/settings/scim-tokens/{scimTokenID}", #"{"name":"renamed"}"#),
        .init("DELETE /organizations/{org}/settings/scim-tokens/{scimTokenID}"),
    ]

    static let access: [DoubleFireRequest] = [
        .init("POST /api/api-keys", #"{"name":"fresh"}"#),
        .init("PATCH /api/api-keys/{apiKey}", #"{"name":"renamed"}"#),
        .init("DELETE /api/api-keys/{apiKey}"),
        .init("POST /oauth/device_authorization", #"{"client_name":"cli"}"#, token: nil),
        .init("POST /api/projects/{project}/service-accounts", #"{"name":"fresh"}"#),
        .init("PATCH /api/service-accounts/{serviceAccount}", #"{"description":"changed"}"#),
        .init("DELETE /api/service-accounts/{serviceAccount}"),
        .init("PUT /api/service-accounts/{serviceAccount}/project-role", #"{"role":"viewer"}"#),
        .init("DELETE /api/service-accounts/{serviceAccount}/project-role"),
        .init(
            "POST /api/service-accounts/{serviceAccount}/registrations",
            #"{"spiffeId":"spiffe://strato.local/workload/fresh"}"#),
        .init("DELETE /api/service-accounts/{serviceAccount}/registrations/{accountRegistration}"),
        .init(
            "POST /api/service-accounts/{serviceAccount}/oidc-trusts",
            #"{"name":"fresh","issuer":"https://ci.example.com","subject":"project_path:org/fresh:ref_type:branch:ref:main"}"#
        ),
        .init("DELETE /api/service-accounts/{serviceAccount}/oidc-trusts/{oidcTrust}"),
        .init(
            "POST /api/workload-registrations",
            #"{"spiffeId":"spiffe://strato.local/workload/fresh","organizationId":"{org}"}"#),
        .init("DELETE /api/workload-registrations/{registration}"),
        .init("PUT /api/projects/{emptyProject}/workload-grants/{registration}", #"{"role":"viewer"}"#),
        .init("DELETE /api/projects/{project}/workload-grants/{registration}"),
        .init(
            "POST /api/projects/{project}/registry-credentials",
            #"{"registry":"quay.io","username":"u","secret":"s"}"#),
        .init("PUT /api/projects/{project}/registry-credentials/{registryCredential}", #"{"username":"changed"}"#),
        .init("DELETE /api/projects/{project}/registry-credentials/{registryCredential}"),
        .init(
            "POST /api/iam/roles",
            #"{"name":"fresh","ownerType":"organization","ownerId":"{org}","actions":["vm:read"]}"#),
        .init(
            "POST /api/iam/policies",
            """
            {"name":"fresh","ownerType":"organization","ownerId":"{org}",
             "cedarText":"forbid (principal, action == Action::\\"vm:stop\\",\
             resource in Organization::\\"{lowerOrg}\\");"}
            """),
        .init("PATCH /api/iam/policies/{policy}", #"{"description":"changed"}"#),
        .init("DELETE /api/iam/policies/{policy}"),
        .init("PATCH /api/iam/roles/{role}", #"{"description":"changed"}"#),
        .init("DELETE /api/iam/roles/{role}"),
        .init(
            "POST /api/iam/guardrails",
            """
            {"name":"fresh","effect":"forbid","nodeType":"organization","nodeId":"{org}","actions":["vm:stop"],
             "principalMatch":{"kind":"group","id":"{spareGroup}"},"resourceMatch":{"kind":"any"}}
            """),
        .init("POST /api/organizations/{org}/label-locks", #"{"key":"fresh"}"#),
        .init("POST /api/organizations/{org}/label-locks", #"{"key":"fresh","folderId":"{folder}"}"#, note: "folder"),
        .init("DELETE /api/organizations/{org}/label-locks/{labelLock}"),
        .init("PATCH /api/iam/guardrails/{guardrail}", #"{"description":"changed"}"#),
        .init("DELETE /api/iam/guardrails/{guardrail}"),
        .init(
            "POST /api/policies",
            """
            {"name":"fresh","effect":"allow","permissions":["vm:editor"],"who":[{"type":"group","id":"{spareGroup}"}],
             "where":[{"type":"project","id":"{project}"}]}
            """),
        .init(
            "POST /api/policies",
            """
            {"name":"fresh","effect":"block","permissions":["vm:delete"],"everyone":true,
             "where":[{"type":"project","id":"{project}"}]}
            """, note: "a block"),
        .init("PATCH /api/policies/{accessPolicy}", #"{"revision":1,"permissions":["vm:read"]}"#),
        .init("DELETE /api/policies/{accessPolicy}"),
        .init(
            "POST /api/policies/{accessPolicy}/detach",
            before: "UPDATE policies SET origin = 'files', origin_ref = 'crew' WHERE id = '{accessPolicy}'"),
        .init(
            "POST /api/policies/apply",
            #"{"fingerprint":"{filesPlan}",\#(policyFiles)}"#),
    ]

    /// A set of one policy file, which the world has planned.
    static let policyFiles = """
        "organizationId":"{org}","set":"infra","policies":[{"name":"from-files","effect":"allow",\
        "permissions":["viewer"],"who":["group/{spareGroup}"],"where":["project/{project}"]}]
        """
}
