import Foundation
import Testing
import StratoShared

@testable import StratoAgentCore

/// A checkpoint-forked sandbox is a new principal and must not inherit its
/// parent's identity (STR-173). The design makes that tractable by never
/// putting identity material where a fork copies it: guest SVIDs are meant to
/// be pushed over a live vsock channel, never baked into the archive
/// (`docs/architecture/guest-identity.md`, "Forks and clones").
///
/// These tests pin that property for everything the host writes into a
/// checkpoint, so it is verified rather than assumed. If identity ever moves
/// into the config drive, the archive, or the payloads that seed a guest's
/// identity, one of them fails, and the failure message says why that is not a
/// schema change to wave through.
///
/// What they cannot pin is guest memory: once SVIDs are delivered, a checkpoint
/// taken while one was live holds its key in `memory.snap`. That half of the
/// rule is a fork-admission fence fed by `SandboxCredentialLedger` (STR-382),
/// not a host schema.
@Suite("Sandbox fork identity safety")
struct SandboxForkIdentitySafetyTests {

    private static let reason = """
        Everything a checkpoint archives is copied into every fork of it. A new key here must \
        not carry identity material (an SVID, private key, bundle, token or any credential): \
        guest identity is delivered over the live vsock channel precisely so a fork cannot \
        clone it (STR-173). If the key is safe, add it to the reviewed list.
        """

    /// Every key path in a JSON document, intermediate objects included.
    private func keyPaths(_ data: Data) throws -> Set<String> {
        let object = try JSONSerialization.jsonObject(with: data)
        var paths: Set<String> = []
        func walk(_ value: Any, prefix: String) {
            guard let dict = value as? [String: Any] else { return }
            for (key, child) in dict {
                let path = prefix.isEmpty ? key : prefix + "." + key
                paths.insert(path)
                walk(child, prefix: path)
            }
        }
        walk(object, prefix: "")
        return paths
    }

    /// Every optional populated, so the encoder emits its full key set.
    private let network = SandboxConfigDrive.NetworkConfig(
        macAddress: "52:54:00:00:00:01",
        ipv4: .init(address: "10.0.0.2", prefixLength: 24, gateway: "10.0.0.1"),
        ipv6: .init(address: "fd00::2", prefixLength: 64, gateway: "fd00::1"),
        mtu: 1400,
        nameservers: ["10.0.0.53"],
        linkResolvers: ["169.254.1.1"],
        searchDomains: ["internal"])

    private let imageConfig = SandboxConfigDrive.ImageConfig(
        env: ["PATH=/usr/bin"], entrypoint: ["/bin/app"], cmd: ["--serve"], workingDir: "/app", user: "1000")

    /// User-supplied environment is data, not a host-injected credential, and
    /// its names are the caller's — kept empty so they cannot pose as schema.
    private let overrides = SandboxConfigDrive.ProcessOverrides(
        entrypoint: ["/bin/override"], cmd: ["--flag"], env: [:], workdir: "/srv", user: "0")

    @Test("A checkpoint archive is exactly the four Firecracker artifacts")
    func archiveHoldsNoIdentityArtifact() {
        // The set a fork stages, exports and imports. An identity artifact
        // added here would be copied into every fork of the checkpoint.
        #expect(
            SandboxSnapshotArtifactKind.knownCases.map(\.filename)
                == ["memory.snap", "vmstate.snap", "rootfs.ext4", "config.img"],
            Comment(rawValue: Self.reason))
    }

    @Test("The config drive names the sandbox and carries no credential")
    func configDriveCarriesNoCredential() throws {
        let drive = SandboxConfigDrive(
            sandboxId: "sb-1", identityNonce: "nonce-1", imageConfig: imageConfig, overrides: overrides,
            warmHold: true, hostname: "strato-sb1", network: network)

        // The drive is archived as `config.img` and copied verbatim into a
        // fork's jail; the guest reads it once at cold boot. `sandbox_id` is a
        // name and `identity_nonce` a host↔guest liveness challenge that the
        // fork's `reidentify` replaces — neither authenticates anything
        // outside this host.
        let reviewed: Set<String> = [
            "schema_version", "sandbox_id", "identity_nonce", "vsock_port", "warm_hold", "hostname",
            "rootfs", "rootfs.device", "rootfs.fstype", "rootfs.readonly",
            "image_config", "image_config.Env", "image_config.Entrypoint", "image_config.Cmd",
            "image_config.WorkingDir", "image_config.User",
            "overrides", "overrides.entrypoint", "overrides.cmd", "overrides.env", "overrides.workdir",
            "overrides.user",
            "network", "network.mac_address", "network.mtu", "network.nameservers", "network.link_resolvers",
            "network.search_domains",
            "network.ipv4", "network.ipv4.address", "network.ipv4.prefix_length", "network.ipv4.gateway",
            "network.ipv6", "network.ipv6.address", "network.ipv6.prefix_length", "network.ipv6.gateway",
        ]
        let actual = try keyPaths(drive.encoded())
        #expect(
            actual == reviewed,
            Comment(rawValue: "\(Self.reason)\nUnreviewed: \(actual.subtracting(reviewed).sorted())"))
    }

    @Test("Re-identification hands a fork only its own identity")
    func reidentifyCarriesOnlyTheTargetIdentity() throws {
        let line = GuestControlProtocol.Request.reidentify(
            .init(
                expectedSandboxId: "source", expectedNonce: "source-nonce", sandboxId: "fork",
                identityNonce: "fork-nonce", hostname: "strato-fork", entropy: Data(repeating: 7, count: 32),
                unixNanos: 1, network: network)
        ).encodedLine()

        // The `expected_*` pair is the source's *public* name and nonce, which
        // bind the request to the checkpoint the host just verified; the rest
        // is the fork's own. A field carrying the source's credential would be
        // exactly the inheritance this request exists to break.
        let reviewed: Set<String> = [
            "type", "expected_sandbox_id", "expected_nonce", "sandbox_id", "identity_nonce", "hostname",
            "entropy", "unix_nanos",
            "network", "network.mac_address", "network.mtu", "network.nameservers", "network.link_resolvers",
            "network.search_domains",
            "network.ipv4", "network.ipv4.address", "network.ipv4.prefix_length", "network.ipv4.gateway",
            "network.ipv6", "network.ipv6.address", "network.ipv6.prefix_length", "network.ipv6.gateway",
        ]
        let actual = try keyPaths(line)
        #expect(
            actual == reviewed,
            Comment(rawValue: "\(Self.reason)\nUnreviewed: \(actual.subtracting(reviewed).sorted())"))
    }

    @Test("A warm launch seeds identity by name and nonce only")
    func warmLaunchSeedsNoCredential() throws {
        // A warm template's held guest is shared by every sandbox restored
        // from it, so the launch that personalizes one is the "seed" this
        // design must keep credential-free, as it keeps the drive.
        let line = GuestControlProtocol.Request.launch(
            .init(
                sandboxId: "sb-1", identityNonce: "nonce-1", imageConfig: imageConfig, overrides: overrides,
                entropy: Data(repeating: 1, count: 32), hostname: "strato-sb1", network: network)
        ).encodedLine()
        let reviewed: Set<String> = [
            "type", "sandbox_id", "identity_nonce", "entropy", "hostname",
            "image_config", "image_config.Env", "image_config.Entrypoint", "image_config.Cmd",
            "image_config.WorkingDir", "image_config.User",
            "overrides", "overrides.entrypoint", "overrides.cmd", "overrides.env", "overrides.workdir",
            "overrides.user",
            "network", "network.mac_address", "network.mtu", "network.nameservers", "network.link_resolvers",
            "network.search_domains",
            "network.ipv4", "network.ipv4.address", "network.ipv4.prefix_length", "network.ipv4.gateway",
            "network.ipv6", "network.ipv6.address", "network.ipv6.prefix_length", "network.ipv6.gateway",
        ]
        let actual = try keyPaths(line)
        #expect(
            actual == reviewed,
            Comment(rawValue: "\(Self.reason)\nUnreviewed: \(actual.subtracting(reviewed).sorted())"))
    }
}
