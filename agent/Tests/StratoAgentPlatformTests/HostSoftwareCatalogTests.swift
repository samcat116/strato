import Foundation
import StratoShared
import Testing
@testable import StratoAgentCore

@Suite("Host software catalog")
struct HostSoftwareCatalogTests {
    /// install.sh is still the bootstrap mirror until it hands host setup to
    /// the downloaded agent. Read that actual file; do not run the installer.
    private func installer() throws -> String {
        let root = (1...4).reduce(URL(fileURLWithPath: #filePath)) { path, _ in path.deletingLastPathComponent() }
        return try String(contentsOf: root.appendingPathComponent("deploy/agent/install.sh"), encoding: .utf8)
    }

    private func assignments(_ name: String, in text: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: "(?m)^\\s*(?:local\\s+)?\(name)=\"([^\"]+)\"$")
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private func function(_ name: String, in script: String) throws -> String {
        let start = try #require(script.range(of: "\(name)() {"))
        let end = try #require(script.range(of: "\n}\n", range: start.upperBound..<script.endIndex))
        return String(script[start.upperBound..<end.lowerBound])
    }

    @Test("Catalog release pins and fixed checksums match the bootstrap installer")
    func releaseParity() throws {
        let script = try installer()
        for (entry, variable, functionName, assetVariable) in [
            (HostSoftwareCatalog.spireAgent, "SPIRE_VERSION", "download_spire_agent", "name"),
            (HostSoftwareCatalog.alloy, "ALLOY_VERSION", "install_alloy", "zip"),
            (HostSoftwareCatalog.spiffeHelper, "SPIFFE_HELPER_VERSION", "install_spiffe_helper", "tarball"),
            (HostSoftwareCatalog.tayga, "TAYGA_VERSION", "install_tayga", "asset"),
            (HostSoftwareCatalog.coredns, "COREDNS_VERSION", "install_coredns", "tarball"),
            (HostSoftwareCatalog.firecracker, "FIRECRACKER_VERSION", "install_firecracker", "tarball"),
        ] {
            let release = try #require(entry.release)
            #expect(try assignments(variable, in: script) == [release.version])
            let body = try function(functionName, in: script)
            let template = try #require(try assignments(assetVariable, in: body).first)
            #expect(Set(release.assets.map(\.architecture)) == Set(HostSoftwareCatalog.Architecture.allCases))
            for asset in release.assets {
                let filename =
                    template
                    .replacingOccurrences(of: "${release}", with: "v${\(variable)}-${garch}")
                    .replacingOccurrences(of: "${garch}", with: asset.architecture.gnu)
                    .replacingOccurrences(of: "${\(variable)}", with: release.version)
                    .replacingOccurrences(of: "${GOARCH}", with: asset.architecture.go)
                    .replacingOccurrences(of: "${ARCH}", with: asset.architecture.rawValue)
                // SPIRE's filename variable omits the .tar.gz suffix.
                #expect(asset.name == (entry.id == "spire-agent" ? filename + ".tar.gz" : filename))
                // Strato installs these by itself, so the list has their checksums.
                #expect(asset.checksum.kind == .pinnedSHA256)
                let digest = try #require(asset.checksum.sha256)
                #expect(digest.count == 64 && digest.allSatisfy { $0.isHexDigit })
                switch entry.id {
                case "spire-agent":
                    #expect(body.contains("${name}_sha256sum.txt"))
                case "alloy":
                    #expect(body.contains("${base}/SHA256SUMS"))
                case "tayga": #expect(body.contains(digest))
                case "firecracker":
                    #expect(
                        body.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains(
                            "\(asset.architecture.go)) garch=\(asset.architecture.gnu) expected=\(digest)"))
                case "coredns":
                    #expect(body.contains("${base}/${tarball}.sha256"))
                case "spiffe-helper":
                    #expect(
                        body.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains(
                            "\(release.version)/\(asset.architecture.rawValue)) expected=\(digest)"))
                default:
                    Issue.record("Unexpected release software: \(entry.id)")
                }
            }
        }
        #expect(try assignments("FIRECRACKER_DIR", in: script) == [FirecrackerInstallations.stratoDirectory])
        #expect(
            try assignments("HOST_FIRECRACKERS", in: script) == [
                FirecrackerInstallations.hostDirectories.map { "\($0)/firecracker" }.joined(separator: " ")
            ])
    }

    @Test("The complete apt request set matches the installer on both architectures and every option combination")
    func packageParity() throws {
        let script = try installer()
        let body = try function("apt_packages", in: script)
        let qemu = try assignments("qemu_system", in: body)
        let firmware = try assignments("firmware", in: body)
        #expect(qemu.count == 2 && firmware.count == 2)
        let groups = try NSRegularExpression(pattern: "pkgs(?:\\+)?=\\(([^)]+)\\)")
        let matches = groups.matches(in: body, range: NSRange(body.startIndex..., in: body))
        #expect(matches.count == 6)  // base, libvirt/TPM, OVN, FRR, Ceph cluster, telemetry
        guard matches.count == 6, qemu.count == 2, firmware.count == 2 else { return }
        let lists = try matches.map { match in
            let range = try #require(Range(match.range(at: 1), in: body))
            return body[range].split(whereSeparator: \.isWhitespace).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        for architecture in HostSoftwareCatalog.Architecture.allCases {
            // The shell's arm64 branch comes first, x86_64 is the else branch.
            let archIndex = architecture == .arm64 ? 0 : 1
            let base =
                lists[0].map {
                    switch $0 {
                    case "$qemu_system": qemu[archIndex]
                    case "$firmware": firmware[archIndex]
                    default: $0
                    }
                } + lists[1]
            for ovn in [false, true] {
                for ceph in [false, true] {
                    for telemetry in [false, true] {
                        let expected =
                            base + (ovn ? lists[2] + lists[3] : [])
                            + (ceph ? lists[4] : []) + (telemetry ? lists[5] : [])
                        // Project the manifest's package data only in the test.
                        // The installer handoff will own production selection.
                        var enabled: Set<HostSoftwareCatalog.InstallWhen> = [.base]
                        if ovn { enabled.insert(.ovn) }
                        if ceph { enabled.insert(.cephCluster) }
                        if telemetry { enabled.insert(.telemetry) }
                        let actual = HostSoftwareCatalog.document.software
                            .filter { $0.provisioning == .apt && enabled.contains($0.installWhen) }
                            .flatMap(\.packages).filter { $0.architectures.contains(architecture) }
                            .map(\.name).sorted()
                        #expect(actual == expected.sorted())
                    }
                }
            }
        }
        let noRecommends = HostSoftwareCatalog.document.software.flatMap(\.packages)
            .filter(\.noInstallRecommends).map(\.name)
        #expect(noRecommends == ["cephadm"])
        #expect(script.contains("--no-install-recommends cephadm"))
    }

    @Test("Agent release archive patterns encode the installer's release-type and architecture restrictions")
    func agentReleaseParity() throws {
        let script = try installer()
        let agent = try #require(HostSoftwareCatalog.document.software.first { $0.id == "strato-agent" })
        let guest = try #require(HostSoftwareCatalog.document.software.first { $0.id == "sandbox-guest" })
        #expect(script.contains("ASSET=\"strato-${OS}-${ARCH}.tar.gz\""))
        #expect(script.contains("ASSET=\"strato-agent-${OS}-${ARCH}.tar.gz\""))
        #expect(script.contains("--sandbox-guest is unavailable for agent-only main prereleases"))
        for arch in HostSoftwareCatalog.Architecture.allCases {
            let taggedAgent = try #require(
                agent.agentReleaseAssets.first {
                    $0.releaseKind == .versionTag && $0.architectures.contains(arch)
                })
            let mainAgent = try #require(
                agent.agentReleaseAssets.first {
                    $0.releaseKind == .mainPrerelease && $0.architectures.contains(arch)
                })
            #expect(taggedAgent.name == "strato-linux-{arch}.tar.gz")
            #expect(mainAgent.name == "strato-agent-linux-{arch}.tar.gz")
            let taggedGuest = try #require(
                guest.agentReleaseAssets.first {
                    $0.releaseKind == .versionTag && $0.architectures.contains(arch)
                })
            #expect(
                taggedGuest.name == (arch == .arm64 ? "sandbox-guest-aarch64.tar.gz" : "sandbox-guest-x86_64.tar.gz"))
            #expect(!guest.agentReleaseAssets.contains { $0.releaseKind == .mainPrerelease })
            for asset in [taggedAgent, mainAgent, taggedGuest] {
                #expect(asset.checksum.file == asset.name + ".sha256")
            }
        }
    }

    @Test("The installer and agent's actual version gates consume the catalog's floors")
    func versions() throws {
        let script = try installer()
        #expect(try assignments("LIBVIRT_MIN_VERSION", in: script) == [LibvirtProbe.minimumVersion.description])
        #expect(
            try assignments("LIBVIRT_NAMESPACED_RBD_MIN_VERSION", in: script) == [
                CephClientNodeDependencyModule.minimumNamespacedRBDLibvirtVersion.description
            ])
        #expect(
            HostSoftwareCatalog.libvirt.versionPolicy.minimum?.description == LibvirtProbe.minimumVersion.description)
        #expect(HostSoftwareCatalog.libvirt.featureMinimums["qemuNamespacedRBD"]?.description == "11.6.0")
        #expect(DependencyVersionPolicy.ovnHost.minimum == AdvertiserRouter.minimumOVN)
        #expect(DependencyVersionPolicy.ovnCentral.minimum == nil)  // advisory only
        #expect(DependencyVersionPolicy.ovnCentral.warning(for: "26.03.2") != nil)
        #expect(DependencyVersionPolicy.ovnCentral.warning(for: "26.03.3") == nil)
        #expect(DependencyVersionPolicy.frr.minimum == "10.0")
        #expect(
            DependencyVersionPolicy.firecracker.minimum
                == SoftwareVersion(parsing: FirecrackerSnapshotFeatures.networkOverridesMinimumVersion))
        #expect(DependencyVersionPolicy.spireAgent.minimum == nil)
    }

    @Test("Versioned manifest JSON contains static metadata, never observed host state")
    func json() throws {
        let json = try HostSoftwareCatalog.json()
        #expect(try HostSoftwareCatalog.json() == json)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(payload["schemaVersion"] as? Int == 1)
        #expect(payload["managedInstallerPlatforms"] as? [String] == ["linux"])
        let entries = try #require(payload["software"] as? [[String: Any]])
        #expect(entries.count == HostSoftwareCatalog.document.software.count)
        let ids = entries.compactMap { $0["id"] as? String }
        #expect(Set(ids).count == entries.count)
        #expect(entries.allSatisfy { !($0["functionalCheck"] as? String ?? "").isEmpty })
        let apple = try #require(entries.first { $0["id"] as? String == "apple-virtualization" })
        #expect(apple["platforms"] as? [String] == ["macos"])
        #expect(apple["installWhen"] as? String == "external")
        let sandbox = try #require(entries.first { $0["id"] as? String == "sandbox-guest" })
        let assets = try #require(sandbox["agentReleaseAssets"] as? [[String: Any]])
        #expect(assets.count == 2)
        #expect(assets.allSatisfy { $0["releaseKind"] as? String == "versionTag" })
        for asset in assets {
            let name = try #require(asset["name"] as? String)
            let checksum = try #require(asset["checksum"] as? [String: Any])
            #expect(checksum["kind"] as? String == "releaseSHA256File")
            #expect(checksum["file"] as? String == name + ".sha256")
        }
        let firecracker = try #require(entries.first { $0["id"] as? String == "firecracker" })
        #expect(
            firecracker["configurationKeys"] as? [String] == ["firecracker_binary_path", "sandbox_jailer_binary_path"])
        #expect(entries.allSatisfy { ($0["configuration"] as? [String] ?? []).allSatisfy { $0.hasPrefix("/") } })
        let libvirt = try #require(entries.first { $0["id"] as? String == "libvirt" })
        let policy = try #require(libvirt["versionPolicy"] as? [String: Any])
        #expect(policy["minimum"] as? String == "11.5.0")
    }
}
