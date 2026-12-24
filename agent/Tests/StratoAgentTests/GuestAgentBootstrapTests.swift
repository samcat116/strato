import Foundation
import Logging
import StratoShared
import Testing
@testable import StratoAgentCore

@Suite("Strato guest-agent bootstrap")
struct GuestAgentBootstrapTests {
    @Test(
        arguments: [
            nil, "#cloud-config\npackages: [nginx]\n", "#!/bin/sh\necho tenant\n",
            "MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=tenant\n\n--tenant\nContent-Type: text/cloud-config\n\n#cloud-config\nruncmd: [echo tenant]\n--tenant--\n",
        ] as [String?])
    func preservesUserDataAndDeliveryParity(userData: String?) throws {
        let release = GuestAgentBootstrap.defaultRelease
        let iso = try CloudInitProvisioner.seedDocuments(
            metadataSource: .iso, vmId: "test", hostname: nil, sshAuthorizedKeys: [],
            userData: userData, networkAttachments: [], guestAgentRelease: release)
        let metadata = InstanceMetadata(
            instanceId: UUID(), projectId: UUID(), userData: userData,
            guestAgentRelease: release, serviceEnabled: true)
        #expect(iso["user-data"] == CloudInitProvisioner.userDataDocument(for: metadata))
        #expect(iso["user-data"]!.contains("filename=\"strato-guest-agent-install.sh\""))
        if let userData { #expect(iso["user-data"]!.contains(userData.trimmingCharacters(in: .newlines))) }
        let optedOut = CloudInitProvisioner.userDataDocument(sshAuthorizedKeys: [], userData: userData)
        #expect(!optedOut.contains("strato-guest-agent-install.sh"))
        if userData?.hasPrefix("MIME-Version") == true { #expect(optedOut == userData) }
    }

    @Test func nestedMIMEKeepsBothExecutableLeafParts() async throws {
        let tenant =
            "MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=tenant\n\n--tenant\nContent-Type: text/x-shellscript\nContent-Disposition: attachment; filename=tenant.sh\n\n#!/bin/sh\necho tenant\n--tenant--\n"
        let document = CloudInitProvisioner.userDataDocument(
            sshAuthorizedKeys: [], userData: tenant,
            guestAgentRelease: GuestAgentBootstrap.defaultRelease)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("strato-mime-\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try document.write(to: file, atomically: true, encoding: .utf8)
        let arguments = [
            "python3", "-c",
            """
            import email, sys
            with open(sys.argv[1]) as f: message = email.message_from_file(f)
            leaves = [part for part in message.walk() if not part.is_multipart()]
            assert len(leaves) == 2
            assert leaves[0].get_filename() == 'tenant.sh'
            assert leaves[0].get_payload().strip() == '#!/bin/sh\\necho tenant'
            assert leaves[1].get_filename() == 'strato-guest-agent-install.sh'
            assert 'exec-capable ROOT daemon' in leaves[1].get_payload()
            """, file.path,
        ]
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"), arguments: arguments)
        #expect(result.terminationStatus == 0, "\(result.combinedOutput)")
    }

    @Test("Each daemon has an installer of its own, the same from the ISO and the metadata service")
    func identityInstaller() throws {
        let tenant = "#cloud-config\npackages: [nginx]\n"
        let agentInstaller = "filename=\"strato-guest-agent-install.sh\""
        let identityInstaller = "filename=\"strato-guest-identity-install.sh\""
        for agentRelease in [nil, GuestAgentBootstrap.defaultRelease] {
            let iso = try CloudInitProvisioner.seedDocuments(
                metadataSource: .iso, vmId: "test", hostname: nil, sshAuthorizedKeys: [], userData: tenant,
                networkAttachments: [], guestAgentRelease: agentRelease,
                guestIdentityRelease: GuestIdentityBootstrap.defaultRelease)
            let metadata = InstanceMetadata(
                instanceId: UUID(), projectId: UUID(), userData: tenant, guestAgentRelease: agentRelease,
                guestIdentityRelease: GuestIdentityBootstrap.defaultRelease, serviceEnabled: true)
            let document = try #require(iso["user-data"])
            #expect(document == CloudInitProvisioner.userDataDocument(for: metadata))
            #expect(document.components(separatedBy: identityInstaller).count == 2)
            #expect(document.contains(agentInstaller) == (agentRelease != nil))
            #expect(document.contains("packages: [nginx]"))
            // The VM's certificate only ever comes over its channel to the host.
            for marker in ["PRIVATE KEY", "BEGIN CERTIFICATE", "spiffe://"] { #expect(!document.contains(marker)) }
        }
    }

    @Test func imdsStubDoesNotDuplicateInstallation() throws {
        let docs = try CloudInitProvisioner.seedDocuments(
            metadataSource: .imds, noCloudSeedToken: UUID(),
            vmId: "test", hostname: nil, sshAuthorizedKeys: [], userData: "#!/bin/sh\necho tenant",
            networkAttachments: [], guestAgentRelease: GuestAgentBootstrap.defaultRelease,
            guestIdentityRelease: GuestIdentityBootstrap.defaultRelease)
        #expect(docs["user-data"]?.hasPrefix("#include\n") == true)
        #expect(docs.values.allSatisfy { !$0.contains("strato-guest-agent") })
        #expect(docs.values.allSatisfy { !$0.contains("strato-guest-identity") })
    }
}

private actor ProbeConnection: GuestLineConnection {
    let response: String?
    var closed = false
    var requests: [Data] = []
    init(_ response: String?) { self.response = response }
    func write(_ data: Data) { requests.append(data) }
    func nextLine(timeout: TimeInterval?) -> String? { response }
    func close() { closed = true }
}

@Suite("Strato guest-agent reachability")
struct GuestAgentProbeTests {
    @Test(
        arguments: [
            nil, "{}", "{\"type\":\"pong\",\"sandbox_id\":\"vm\",\"nonce\":\"n\",\"control_protocol_version\":4}",
            #"{"type":"pong","sandbox_id":"vm","nonce":"n","control_protocol_version":4,"capabilities":["guest_config_convergence"]}"#,
        ] as [String?])
    func probeRequiresProtocolPong(response: String?) async throws {
        let connection = ProbeConnection(response)
        let result = try await GuestAgentProbe.check(cid: 42, logger: Logger(label: "test")) { _, _, _, _ in connection
        }
        #expect(result.reachable == (response?.contains("pong") == true))
        #expect(await connection.closed)
        #expect(await connection.requests == [GuestControlProtocol.Request.ping.encodedLine()])
    }

    @Test func cancellationIsNotReportedAsUnreachable() async {
        do {
            _ = try await GuestAgentProbe.check(cid: 42, logger: Logger(label: "test")) { _, _, _, _ in
                throw CancellationError()
            }
            // Connector cancellation itself must propagate even if the caller task is not cancelled.
            Issue.record("Cancellation must propagate")
        } catch is CancellationError {} catch { Issue.record("Wrong cancellation error: \(error)") }
    }
}
