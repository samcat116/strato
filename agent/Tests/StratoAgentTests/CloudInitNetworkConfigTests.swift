import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Cloud-init network-config generation")
struct CloudInitNetworkConfigTests {

    @Test("NoCloud-net network-config is byte-identical to the IMDS bootstrap renderer")
    func noCloudNetGoldenParity() {
        let networkA = UUID(uuidString: "A8B24755-7A5A-4A0C-A541-5BD8258B1CB6")!
        let networkB = UUID(uuidString: "3D192DA8-984F-4EB7-ACD4-067B93A1354D")!
        let attachments = [
            ResolvedNetworkAttachment(
                network: "front",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:01",
                ipAddress: "10.40.0.5",
                netmask: "255.255.255.0",
                gateway: "10.40.0.1",
                ip6Address: "fd40::5",
                prefixLength6: 64,
                gateway6: "fd40::1",
                mtu: 1442,
                dhcpEnabled: true,
                dnsServers: ["10.40.0.53", "fd40::53"],
                domainName: "front.example",
                metadataEnabled: true,
                resolverAddresses: ["169.254.1.0", "fd00:ec2:1::100"]),
            ResolvedNetworkAttachment(
                network: "back",
                attachment: .tap(interface: "tap1"),
                macAddress: "52:54:00:aa:bb:02",
                ipAddress: "10.41.0.9",
                netmask: "255.255.0.0",
                gateway: "10.41.0.1",
                ip6Address: "fd41::9",
                prefixLength6: 64,
                gateway6: "fd41::1",
                mtu: 9000,
                dnsServers: ["10.41.0.53", "fd41::53"],
                domainName: "back.example",
                metadataEnabled: true,
                resolverAddresses: ["169.254.1.1", "fd00:ec2:1::101"]),
        ]
        let metadata = InstanceMetadata(
            instanceId: UUID(),
            projectId: UUID(),
            nics: [
                MetadataNIC(
                    deviceName: "net0", macAddress: "52:54:00:aa:bb:01",
                    networkId: networkA, networkName: "front",
                    ipAddress: "10.40.0.5", prefixLength: 24, gateway: "10.40.0.1",
                    ipv6Address: "fd40::5", ipv6PrefixLength: 64, gateway6: "fd40::1",
                    mtu: 1442, dnsServers: ["10.40.0.53", "fd40::53"],
                    domainName: "front.example", dhcpEnabled: true, metadataEnabled: true,
                    resolverAddresses: ["169.254.1.0", "fd00:ec2:1::100"]),
                MetadataNIC(
                    deviceName: "net1", macAddress: "52:54:00:aa:bb:02",
                    networkId: networkB, networkName: "back",
                    ipAddress: "10.41.0.9", prefixLength: 16, gateway: "10.41.0.1",
                    ipv6Address: "fd41::9", ipv6PrefixLength: 64, gateway6: "fd41::1",
                    mtu: 9000, dnsServers: ["10.41.0.53", "fd41::53"],
                    domainName: "back.example", metadataEnabled: true,
                    resolverAddresses: ["169.254.1.1", "fd00:ec2:1::101"]),
            ],
            serviceEnabled: true)

        let seedISO = CloudInitProvisioner.networkConfigYAML(
            for: attachments, renameInterfaces: false)
        let noCloudNet = CloudInitProvisioner.networkConfigYAML(for: metadata)
        #expect(seedISO != nil)
        #expect(noCloudNet != nil)
        if let seedISO, let noCloudNet {
            #expect(noCloudNet.utf8.elementsEqual(seedISO.utf8))
            #expect(!noCloudNet.contains("set-name:"))
        }
    }

    @Test("NoCloud-net omits network-config when the seed ISO does")
    func noCloudNetGoldenOmission() {
        let metadata = InstanceMetadata(
            instanceId: UUID(), projectId: UUID(), serviceEnabled: true)
        #expect(CloudInitProvisioner.networkConfigYAML(for: metadata) == nil)
        #expect(CloudInitProvisioner.networkConfigYAML(for: [ResolvedNetworkAttachment]()) == nil)
    }

    @Test("local IMDS bootstrap keeps the kernel interface name")
    func localIMDSBootstrapDoesNotRenameNIC() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0123456789ab"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1")
        ]

        let bootstrap = CloudInitProvisioner.networkConfigYAML(
            for: attachments, renameInterfaces: false)
        let fullSeed = CloudInitProvisioner.networkConfigYAML(for: attachments)

        #expect(bootstrap?.contains("set-name:") == false)
        #expect(fullSeed?.contains("set-name: nic0") == true)
        #expect(bootstrap?.contains("macaddress: \"52:54:00:aa:bb:cc\"") == true)
        #expect(bootstrap?.contains("192.168.1.5/24") == true)
    }

    @Test("gateway and MTU are optional")
    func optionalFields() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tapX"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "10.0.0.9",
                netmask: "255.255.0.0",
                mtu: 9000
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml != nil)
        #expect(yaml?.contains("gateway4") == false)
        #expect(yaml?.contains("mtu: 9000") == true)
        #expect(yaml?.contains("- 10.0.0.9/16") == true)
    }

    @Test("user-mode NICs are skipped (SLIRP provides DHCP)")
    func userModeSkipped() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .userMode,
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0"
            )
        ]
        #expect(CloudInitProvisioner.networkConfigYAML(for: attachments) == nil)
    }

    @Test("NICs without a static allocation produce no network-config")
    func noAllocationNoConfig() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tapX"),
                macAddress: "52:54:00:aa:bb:cc"
            )
        ]
        #expect(CloudInitProvisioner.networkConfigYAML(for: attachments) == nil)
        #expect(CloudInitProvisioner.networkConfigYAML(for: []) == nil)
    }

    @Test("DHCP-managed NIC renders dhcp4:true and no static address, resolvers or search list")
    func dhcpManagedNIC() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                dhcpEnabled: true,
                dnsServers: ["1.1.1.1"],
                domainName: "corp.example.com"
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml != nil)
        #expect(yaml?.contains("macaddress: \"52:54:00:aa:bb:cc\"") == true)
        #expect(yaml?.contains("dhcp4: true") == true)
        // OVN's responder delivers the address, DNS and domain, so no static
        // block is written.
        #expect(yaml?.contains("addresses:") == false)
        #expect(yaml?.contains("nameservers:") == false)
        #expect(yaml?.contains("search:") == false)
    }

    @Test("static NIC with DNS renders nameservers")
    func staticNICWithDNS() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                dhcpEnabled: false,
                dnsServers: ["1.1.1.1", "8.8.8.8"]
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- 192.168.1.5/24") == true)
        #expect(yaml?.contains("nameservers:") == true)
        #expect(yaml?.contains("addresses: [1.1.1.1, 8.8.8.8]") == true)
        // No domain on the network: no search list at all.
        #expect(yaml?.contains("search:") == false)
    }

    @Test("static NIC with a domain renders the search list alongside nameservers")
    func staticNICWithSearchDomain() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                dhcpEnabled: false,
                dnsServers: ["1.1.1.1"],
                domainName: "corp.example.com"
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(
            yaml == """
                version: 2
                ethernets:
                  nic0:
                    match:
                      macaddress: "52:54:00:aa:bb:cc"
                    set-name: nic0
                    addresses:
                      - 192.168.1.5/24
                    gateway4: 192.168.1.1
                    nameservers:
                      search: ["corp.example.com"]
                      addresses: [1.1.1.1]
                """)
    }

    @Test("a domain with no resolvers still renders a nameservers search list")
    func searchDomainWithoutResolvers() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                domainName: "corp.example.com"
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("nameservers:") == true)
        #expect(yaml?.contains(#"search: ["corp.example.com"]"#) == true)
        #expect(yaml?.contains("addresses: [") == false)
    }

    /// A newline counts as blank too: trimming only spaces left it standing, and
    /// rendered an empty `search` entry.
    @Test("a blank domain renders no search list", arguments: ["   ", " \n "])
    func blankSearchDomainOmitted(domainName: String) {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                domainName: domainName
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml != nil)
        #expect(yaml?.contains("nameservers") == false)
    }

    @Test("a structured domain from a row predating validation stays one scalar")
    func searchDomainCannotRestructureTheDocument() {
        // The control plane rejects this on write (issue #876), but rows written
        // before that validation keep whatever they hold, so the renderer has to
        // be safe on its own: the smuggled netplan keys must land inside the
        // search scalar rather than beside it as a sibling `routes:` block.
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                domainName: "corp.example.com\n    routes:\n      - to: 0.0.0.0/0\n        via: 10.0.0.99"
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(
            yaml == """
                version: 2
                ethernets:
                  nic0:
                    match:
                      macaddress: "52:54:00:aa:bb:cc"
                    set-name: nic0
                    addresses:
                      - 192.168.1.5/24
                    gateway4: 192.168.1.1
                    nameservers:
                      search: ["corp.example.com\\n    routes:\\n      - to: 0.0.0.0/0\\n        via: 10.0.0.99"]
                """)
        #expect(yaml?.contains("\n    routes:") == false)
    }

    @Test("resolvers that are not addresses are dropped from the flow sequence")
    func nonAddressResolversDropped() {
        // Same flow sequence the search domain is quoted for, so the entries
        // are filtered the way `OVNDHCPOptionsBuilder` filters them rather than
        // being trusted to be addresses.
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                dnsServers: ["1.1.1.1", "not-an-address]", "fd00::53"]
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("addresses: [1.1.1.1, fd00::53]") == true)
        #expect(yaml?.contains("not-an-address") == false)
    }

    @Test("quoting escapes what would otherwise end the search scalar")
    func searchDomainQuotingEscapesDelimiters() {
        #expect(CloudInitProvisioner.yamlQuoted("corp.example.com") == #""corp.example.com""#)
        // `]`, `,`, and `#` are data inside quotes — unquoted, each one made the
        // flow sequence unparseable and cost the guest its whole network-config.
        #expect(CloudInitProvisioner.yamlQuoted("a],b # c") == #""a],b # c""#)
        // The quote and backslash would end or reinterpret the scalar itself.
        #expect(CloudInitProvisioner.yamlQuoted(#"a"b\c"#) == #""a\"b\\c""#)
        #expect(CloudInitProvisioner.yamlQuoted("a\nb\tc\rd") == #""a\nb\tc\rd""#)
    }

    @Test("v4-only NICs render byte-identical YAML to pre-IPv6 agents")
    func v4OnlyOutputUnchanged() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1"
            )
        ]
        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(
            yaml == """
                version: 2
                ethernets:
                  nic0:
                    match:
                      macaddress: "52:54:00:aa:bb:cc"
                    set-name: nic0
                    addresses:
                      - 192.168.1.5/24
                    gateway4: 192.168.1.1
                """)
    }

    @Test("dual-stack static NIC renders both addresses, gateway6, RA acceptance, and EUI-64")
    func dualStackStaticNIC() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64,
                gateway6: "fd12:3456:789a::1",
                dnsServers: ["1.1.1.1", "fd00::53"]
            )
        ]
        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- 192.168.1.5/24") == true)
        #expect(yaml?.contains("- fd12:3456:789a::100/64") == true)
        #expect(yaml?.contains("gateway4: 192.168.1.1") == true)
        #expect(yaml?.contains("gateway6: fd12:3456:789a::1") == true)
        #expect(yaml?.contains("accept-ra: true") == true)
        // EUI-64 link-locals are what OVN port_security allows; stable-privacy
        // link-locals would be silently dropped.
        #expect(yaml?.contains("ipv6-address-generation: eui64") == true)
        // The nameserver list stays mixed-family.
        #expect(yaml?.contains("addresses: [1.1.1.1, fd00::53]") == true)
    }

    @Test("dual-stack DHCP NIC renders dhcp4 + dhcp6 with RA acceptance and EUI-64")
    func dualStackDHCPNIC() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64,
                gateway6: "fd12:3456:789a::1",
                dhcpEnabled: true
            )
        ]
        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("dhcp4: true") == true)
        #expect(yaml?.contains("dhcp6: true") == true)
        #expect(yaml?.contains("accept-ra: true") == true)
        #expect(yaml?.contains("ipv6-address-generation: eui64") == true)
        #expect(yaml?.contains("addresses:") == false)
    }

    @Test("a static NIC on a metadata network carries an on-link route to the IMDS")
    func staticNICCarriesMetadataRoute() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                metadataEnabled: true
            )
        ]

        #expect(
            CloudInitProvisioner.networkConfigYAML(for: attachments) == """
                version: 2
                ethernets:
                  nic0:
                    match:
                      macaddress: "52:54:00:aa:bb:cc"
                    set-name: nic0
                    addresses:
                      - 192.168.1.5/24
                    gateway4: 192.168.1.1
                    routes:
                      - to: 169.254.169.254/32
                        via: 0.0.0.0
                """)
    }

    @Test("a dual-stack static NIC carries both families' metadata routes")
    func dualStackStaticNICCarriesBothMetadataRoutes() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64,
                gateway6: "fd12:3456:789a::1",
                metadataEnabled: true
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- to: 169.254.169.254/32") == true)
        #expect(yaml?.contains("- to: fd00:ec2::254/128") == true)
        // Quoted, or the document is a YAML scanner error rather than a config.
        #expect(yaml?.contains(#"via: "::""#) == true)
    }

    @Test("a DHCP NIC takes its v4 metadata route from option 121, not the seed")
    func dhcpNICOmitsIPv4MetadataRoute() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                dhcpEnabled: true,
                metadataEnabled: true
            )
        ]

        // v4-only and DHCP-managed: OVN's responder already delivers the route,
        // so this section is byte-identical to a network without the service.
        #expect(
            CloudInitProvisioner.networkConfigYAML(for: attachments) == """
                version: 2
                ethernets:
                  nic0:
                    match:
                      macaddress: "52:54:00:aa:bb:cc"
                    set-name: nic0
                    dhcp4: true
                """)
    }

    @Test("a dual-stack DHCP NIC still needs the seed for its v6 metadata route")
    func dualStackDHCPNICCarriesIPv6MetadataRouteOnly() {
        // DHCPv6 has no option 121 and an RA cannot carry an on-link route to
        // the localport, so this document is the only path the v6 route has.
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64,
                dhcpEnabled: true,
                metadataEnabled: true
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- to: fd00:ec2::254/128") == true)
        #expect(yaml?.contains("169.254.169.254") == false)
    }

    @Test("a NIC whose network has the metadata service off carries no route")
    func metadataDisabledNICCarriesNoRoute() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tap0"),
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64
            )
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("routes:") == false)
    }

    @Test("exactly one NIC carries the metadata routes — the first eligible one")
    func onlyOneNICCarriesTheMetadataRoutes() {
        // Two interfaces claiming the same destination is a duplicate route the
        // guest resolves arbitrarily. NIC 0 is on a network with the service
        // off, so the claim falls to NIC 1 rather than being dropped.
        let attachments = [
            ResolvedNetworkAttachment(
                network: "unmanaged",
                attachment: .tap(interface: "tapA"),
                macAddress: "52:54:00:00:00:01",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0"
            ),
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tapB"),
                macAddress: "52:54:00:00:00:02",
                ipAddress: "10.10.0.5",
                netmask: "255.255.255.0",
                metadataEnabled: true
            ),
            ResolvedNetworkAttachment(
                network: "second",
                attachment: .tap(interface: "tapC"),
                macAddress: "52:54:00:00:00:03",
                ipAddress: "10.20.0.5",
                netmask: "255.255.255.0",
                metadataEnabled: true
            ),
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.components(separatedBy: "169.254.169.254/32").count == 2)
        // ...and it is nic1's section that carries it.
        // (v6 asserted separately in `dualStackNICsRenderOneIPv6MetadataRoute` —
        // it has no option-121 backstop to hide a duplicate.)
        #expect(
            yaml?.contains(
                """
                  nic1:
                    match:
                      macaddress: "52:54:00:00:00:02"
                    set-name: nic1
                    addresses:
                      - 10.10.0.5/24
                    routes:
                      - to: 169.254.169.254/32
                        via: 0.0.0.0
                """) == true)
    }

    @Test("a v4-only NIC does not consume the v6 metadata claim")
    func v4OnlyNICDoesNotConsumeTheIPv6MetadataClaim() {
        // Same class of bug as `skippedNICDoesNotConsumeTheMetadataClaim`, on
        // the family axis: nic0 settles v4 (its DHCP lease carries option 121)
        // while rendering nothing, and one claim covering both families would
        // let it swallow nic1's v6 route — the only v6 delivery path there is.
        let attachments = [
            ResolvedNetworkAttachment(
                network: "v4-only",
                attachment: .tap(interface: "tapA"),
                macAddress: "52:54:00:00:00:01",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                dhcpEnabled: true,
                metadataEnabled: true
            ),
            ResolvedNetworkAttachment(
                network: "dual-stack",
                attachment: .tap(interface: "tapB"),
                macAddress: "52:54:00:00:00:02",
                ipAddress: "10.10.0.5",
                netmask: "255.255.255.0",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64,
                metadataEnabled: true
            ),
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- to: fd00:ec2::254/128") == true)
        // ...while nic0's DHCP lease still settles v4, so the static nic1 does
        // not write a second route to the same v4 destination.
        #expect(yaml?.contains("169.254.169.254") == false)
    }

    @Test("a v4-only static NIC likewise leaves the v6 route to a later NIC")
    func v4OnlyStaticNICDoesNotConsumeTheIPv6MetadataClaim() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "v4-only",
                attachment: .tap(interface: "tapA"),
                macAddress: "52:54:00:00:00:01",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                metadataEnabled: true
            ),
            ResolvedNetworkAttachment(
                network: "dual-stack",
                attachment: .tap(interface: "tapB"),
                macAddress: "52:54:00:00:00:02",
                ipAddress: "10.10.0.5",
                netmask: "255.255.255.0",
                ip6Address: "fd12:3456:789a::100",
                prefixLength6: 64,
                metadataEnabled: true
            ),
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        // v4 rendered once, on the NIC that got there first...
        #expect(yaml?.components(separatedBy: "169.254.169.254/32").count == 2)
        // ...and v6 on the first NIC that actually has an address for it.
        #expect(yaml?.components(separatedBy: "fd00:ec2::254/128").count == 2)
    }

    @Test("two dual-stack NICs render exactly one v6 metadata route")
    func dualStackNICsRenderOneIPv6MetadataRoute() {
        // v6 has no option-121 backstop, so a duplicate here would be visible
        // to the guest rather than absorbed by the DHCP path.
        let attachments = (1...2).map { index in
            ResolvedNetworkAttachment(
                network: "net\(index)",
                attachment: .tap(interface: "tap\(index)"),
                macAddress: "52:54:00:00:00:0\(index)",
                ipAddress: "10.\(index).0.5",
                netmask: "255.255.255.0",
                ip6Address: "fd12:3456:789a::10\(index)",
                prefixLength6: 64,
                metadataEnabled: true
            )
        }

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.components(separatedBy: "fd00:ec2::254/128").count == 2)
        #expect(yaml?.components(separatedBy: "169.254.169.254/32").count == 2)
    }

    @Test("a NIC skipped for want of an address does not consume the metadata claim")
    func skippedNICDoesNotConsumeTheMetadataClaim() {
        // The static branch drops a NIC with no allocation before it renders
        // anything, so claiming the route on it would lose it entirely.
        let attachments = [
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tapA"),
                macAddress: "52:54:00:00:00:01",
                metadataEnabled: true
            ),
            ResolvedNetworkAttachment(
                network: "default",
                attachment: .tap(interface: "tapB"),
                macAddress: "52:54:00:00:00:02",
                ipAddress: "10.10.0.5",
                netmask: "255.255.255.0",
                metadataEnabled: true
            ),
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- to: 169.254.169.254/32") == true)
    }

    @Test("only the first eligible static NIC owns each default route")
    func multipleStaticGatewaysUseOnePrimaryNIC() {
        let attachments = [
            ResolvedNetworkAttachment(
                network: "frontend",
                attachment: .tap(interface: "tapA"),
                macAddress: "52:54:00:00:00:01",
                ipAddress: "192.168.1.5",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1",
                ip6Address: "fd00:1::5",
                prefixLength6: 64,
                gateway6: "fd00:1::1"
            ),
            ResolvedNetworkAttachment(
                network: "backend",
                attachment: .tap(interface: "tapB"),
                macAddress: "52:54:00:00:00:02",
                ipAddress: "10.10.0.5",
                netmask: "255.255.255.0",
                gateway: "10.10.0.1",
                ip6Address: "fd00:2::5",
                prefixLength6: 64,
                gateway6: "fd00:2::1"
            ),
        ]

        let yaml = CloudInitProvisioner.networkConfigYAML(for: attachments)
        #expect(yaml?.contains("- 192.168.1.5/24") == true)
        #expect(yaml?.contains("- 10.10.0.5/24") == true)
        #expect(yaml?.components(separatedBy: "gateway4:").count == 2)
        #expect(yaml?.components(separatedBy: "gateway6:").count == 2)
        #expect(yaml?.contains("gateway4: 192.168.1.1") == true)
        #expect(yaml?.contains("gateway6: fd00:1::1") == true)
        #expect(yaml?.contains("gateway4: 10.10.0.1") == false)
        #expect(yaml?.contains("gateway6: fd00:2::1") == false)
    }

    // MARK: - Default routes of a VM on two networks (#2232)

    private static func nic(
        _ number: Int, dhcp: Bool, external: Bool?, ipv6: Bool = true, metadata: Bool = false, routed: [String] = []
    ) -> ResolvedNetworkAttachment {
        ResolvedNetworkAttachment(
            network: "net\(number)", attachment: .tap(interface: "tap\(number)"),
            macAddress: "52:54:00:00:00:0\(number)",
            ipAddress: "10.\(number).0.5", netmask: "255.255.255.0", gateway: "10.\(number).0.1",
            ip6Address: ipv6 ? "fd00:\(number)::5" : nil, prefixLength6: ipv6 ? 64 : nil,
            gateway6: ipv6 ? "fd00:\(number)::1" : nil,
            dhcpEnabled: dhcp, metadataEnabled: metadata, externalAccess: external, routedSubnets: routed)
    }

    /// The lines of each NIC, without the header.
    private static func sections(_ attachments: [ResolvedNetworkAttachment]) throws -> [String] {
        let yaml = try #require(CloudInitProvisioner.networkConfigYAML(for: attachments))
        return yaml.components(separatedBy: "match:").dropFirst().map { $0 }
    }

    @Test(
        "With DHCP, the NIC without external access gets the worse default route, in either order", arguments: [0, 1])
    func dhcpDefaultRouteLeadsOutside(externalIndex: Int) throws {
        let sections = try Self.sections((0...1).map { Self.nic($0 + 1, dhcp: true, external: $0 == externalIndex) })
        #expect(!sections[externalIndex].contains("overrides"))
        let other = sections[1 - externalIndex]
        // Equal for both families, or netplan refuses the document.
        #expect(other.contains("\n    dhcp4-overrides: {route-metric: 2001}"))
        #expect(other.contains("\n    dhcp6-overrides: {route-metric: 2001}"))
        // Its router advertisements also start DHCPv6.
        #expect(other.contains("accept-ra: true"))
    }

    @Test(
        "With static addresses, the NIC with external access owns both default routes, in either order",
        arguments: [0, 1])
    func staticDefaultRouteLeadsOutside(externalIndex: Int) throws {
        let sections = try Self.sections((0...1).map { Self.nic($0 + 1, dhcp: false, external: $0 == externalIndex) })
        #expect(sections[externalIndex].contains("gateway4: 10.\(externalIndex + 1).0.1"))
        #expect(sections[externalIndex].contains("gateway6: fd00:\(externalIndex + 1)::1"))
        #expect(sections[externalIndex].contains("accept-ra: true"))
        #expect(!sections[1 - externalIndex].contains("gateway"))
        #expect(sections[1 - externalIndex].contains("accept-ra: false"))
    }

    @Test("Without external access anywhere, or from an older control plane, the first NIC is preferred")
    func firstNICIsPreferredOtherwise() throws {
        for external in [false, nil] as [Bool?] {
            let dhcp = try Self.sections((1...3).map { Self.nic($0, dhcp: true, external: external) })
            #expect(!dhcp[0].contains("overrides"))
            #expect(dhcp[1].contains("dhcp4-overrides: {route-metric: 2001}"))
            #expect(dhcp[2].contains("dhcp4-overrides: {route-metric: 2002}"))
            let fixed = try Self.sections((1...2).map { Self.nic($0, dhcp: false, external: external) })
            #expect(fixed[0].contains("gateway4: 10.1.0.1"))
            #expect(!fixed[1].contains("gateway"))
        }
    }

    @Test("A static NIC doesn't take the default route from a preferred DHCP NIC")
    func mixedAddressing() throws {
        let sections = try Self.sections([
            Self.nic(1, dhcp: false, external: false), Self.nic(2, dhcp: true, external: true),
        ])
        #expect(!sections[0].contains("gateway"))
        #expect(!sections[1].contains("overrides"))
    }

    @Test(
        "The NIC without external access routes the project's other internal networks", arguments: [false, true],
        [0, 1])
    func internalNetworksStayReachable(dhcp: Bool, externalIndex: Int) throws {
        let subnets = ["10.9.0.0/24", "fd00:9::/64", "10.8.0.0/24\n  evil: true", "fd00:8::/129"]
        let sections = try Self.sections(
            (0...1).map {
                let external = $0 == externalIndex
                return Self.nic(
                    $0 + 1, dhcp: dhcp, external: external, metadata: true, routed: external ? [] : subnets)
            })
        let number = 2 - externalIndex
        let onLink = dhcp ? "\n        on-link: true" : ""
        let other = sections[1 - externalIndex]
        #expect(
            other.contains(
                """
                      - to: "10.9.0.0/24"
                        via: "10.\(number).0.1"\(onLink)
                      - to: "fd00:9::/64"
                        via: "fd00:\(number)::1"\(onLink)
                """))
        #expect(!other.contains("evil") && !other.contains("/129"))
        // netplan takes one list of routes per NIC.
        #expect(other.components(separatedBy: "routes:").count == 2)
        #expect(!sections[externalIndex].contains("10.9.0.0"))
    }

    @Test("Of two NICs on the internal router, one carries the routes, and a default route needs none")
    func subnetRoutesAreWrittenOnce() throws {
        let subnets = ["10.9.0.0/24", "fd00:9::/64"]
        let sections = try Self.sections([
            Self.nic(1, dhcp: false, external: false, routed: subnets),
            Self.nic(2, dhcp: false, external: false, routed: subnets),
            Self.nic(3, dhcp: false, external: true, ipv6: false),
        ])
        #expect(sections[0].contains("10.9.0.0/24"))
        // It has the IPv6 default route, so the prefix needs no route there.
        #expect(sections[0].contains("gateway6: fd00:1::1"))
        #expect(!sections[0].contains("fd00:9::/64"))
        #expect(!sections[1].contains("10.9.0.0/24"))
        #expect(!sections[2].contains("routes:"))
    }

    @Test("Each family's default route goes to a NIC that has the family")
    func defaultRoutePerFamily() throws {
        let sections = try Self.sections([
            Self.nic(1, dhcp: false, external: true, ipv6: false), Self.nic(2, dhcp: false, external: false),
        ])
        #expect(sections[0].contains("gateway4: 10.1.0.1"))
        #expect(!sections[1].contains("gateway4"))
        #expect(sections[1].contains("gateway6: fd00:2::1"))
        #expect(sections[1].contains("accept-ra: true"))
    }
}

/// The seed's half of the per-network resolver (STR-40): the route to the
/// resolver's link-local address, and — on a statically addressed NIC — the
/// substitution that points the guest at it rather than at the network's
/// upstream forwarders.
@Suite("Cloud-init network-config — per-network resolver")
struct CloudInitResolverConfigTests {

    private func staticNIC(
        mac: String = "52:54:00:aa:bb:cc",
        ip: String = "192.168.1.5",
        ip6: String? = nil,
        dnsServers: [String] = ["1.1.1.1"],
        metadata: Bool = false,
        resolver: [String] = []
    ) -> ResolvedNetworkAttachment {
        ResolvedNetworkAttachment(
            network: "default",
            attachment: .tap(interface: "tap0123456789ab"),
            macAddress: mac,
            ipAddress: ip,
            netmask: "255.255.255.0",
            gateway: "192.168.1.1",
            ip6Address: ip6,
            prefixLength6: ip6 == nil ? nil : 64,
            gateway6: ip6 == nil ? nil : "fd00::1",
            dhcpEnabled: false,
            dnsServers: dnsServers,
            metadataEnabled: metadata,
            resolverAddresses: resolver)
    }

    private func dhcpNIC(
        ip6: String? = nil, metadata: Bool = false, resolver: [String] = []
    ) -> ResolvedNetworkAttachment {
        ResolvedNetworkAttachment(
            network: "default",
            attachment: .tap(interface: "tap0123456789ab"),
            macAddress: "52:54:00:aa:bb:cc",
            ipAddress: "192.168.1.5",
            netmask: "255.255.255.0",
            gateway: "192.168.1.1",
            ip6Address: ip6,
            prefixLength6: ip6 == nil ? nil : 64,
            gateway6: ip6 == nil ? nil : "fd00::1",
            dhcpEnabled: true,
            dnsServers: ["1.1.1.1"],
            metadataEnabled: metadata,
            resolverAddresses: resolver)
    }

    @Test("A static resolver NIC is pointed at the resolver, not at the upstreams")
    func staticNICUsesResolver() throws {
        // The static counterpart of the `dns_server` substitution the DHCP path
        // makes. Without it a statically addressed guest would resolve nothing
        // internal while its DHCP neighbours on the same network resolved
        // everything.
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                staticNIC(dnsServers: ["1.1.1.1"], resolver: ["169.254.1.0", "fd00:ec2:1::100"])
            ]))
        #expect(yaml.contains("addresses: [169.254.1.0]"))
        #expect(!yaml.contains("1.1.1.1"))
    }

    @Test("The v6 resolver address is only added when the NIC has a v6 address")
    func v6ResolverNeedsAV6Address() throws {
        // Without a global v6 address the guest has no valid source address for
        // a ULA destination, and an unreachable entry in resolv.conf costs every
        // lookup a timeout before the v4 fallback.
        let v4Only = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [staticNIC(resolver: ["169.254.1.0", "fd00:ec2:1::100"])]))
        #expect(!v4Only.contains("fd00:ec2:1::100"))

        let dualStack = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                staticNIC(ip6: "fd00::5", resolver: ["169.254.1.0", "fd00:ec2:1::100"])
            ]))
        #expect(dualStack.contains("addresses: [169.254.1.0, fd00:ec2:1::100]"))
    }

    @Test("A static resolver NIC gets an on-link route to the resolver")
    func staticNICCarriesResolverRoute() throws {
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [staticNIC(resolver: ["169.254.1.0", "fd00:ec2:1::100"])]))
        #expect(yaml.contains("- to: 169.254.1.0/32"))
        #expect(yaml.contains("via: 0.0.0.0"))
    }

    @Test("A DHCP NIC gets no v4 resolver route — option 121 already carries it")
    func dhcpNICLeavesV4ToOption121() throws {
        // Option 121 reaches every DHCP client on the network, not only the ones
        // booting from this seed.
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [dhcpNIC(resolver: ["169.254.1.0", "fd00:ec2:1::100"])]))
        #expect(!yaml.contains("- to: 169.254.1.0/32"))
    }

    @Test("A dual-stack DHCP NIC gets the v6 resolver route, which DHCPv6 cannot carry")
    func dhcpNICCarriesV6ResolverRoute() throws {
        // There is no DHCPv6 counterpart to option 121, and an RA cannot help:
        // RFC 4191 advertises a route *via the advertising router*, which has no
        // path to a localport hanging off the switch.
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                dhcpNIC(ip6: "fd00::5", resolver: ["169.254.1.0", "fd00:ec2:1::100"])
            ]))
        #expect(yaml.contains("- to: fd00:ec2:1::100/128"))
        #expect(yaml.contains("via: \"::\""))
    }

    @Test("Both services' routes coexist, metadata first")
    func bothServicesRender() throws {
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(
                for: [staticNIC(ip6: "fd00::5", metadata: true, resolver: ["169.254.1.0", "fd00:ec2:1::100"])]))
        let metadataIndex = try #require(yaml.range(of: "169.254.169.254/32")).lowerBound
        let resolverIndex = try #require(yaml.range(of: "169.254.1.0/32")).lowerBound
        // Metadata first, so a NIC that carries both renders the same bytes it
        // did before the resolver existed plus an appended pair.
        #expect(metadataIndex < resolverIndex)
        #expect(yaml.contains("fd00:ec2::254/128"))
        #expect(yaml.contains("fd00:ec2:1::100/128"))
    }

    @Test("NICs on two networks each carry the route to their own resolver")
    func eachNetworkKeepsItsResolverRoute() throws {
        // Every network's resolver has its own address, and the guest is
        // pointed at both, so it needs a route to both.
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                staticNIC(
                    mac: "52:54:00:aa:bb:01", ip6: "fd00::5",
                    resolver: ["169.254.1.0", "fd00:ec2:1::100"]),
                staticNIC(
                    mac: "52:54:00:aa:bb:02", ip: "192.168.2.5", ip6: "fd01::5",
                    resolver: ["169.254.1.1", "fd00:ec2:1::101"]),
            ]))
        let second = try #require(yaml.components(separatedBy: "nic1:").last)
        #expect(yaml.contains("- to: 169.254.1.0/32"))
        #expect(yaml.contains("- to: fd00:ec2:1::100/128"))
        #expect(second.contains("- to: 169.254.1.1/32"))
        #expect(second.contains("- to: fd00:ec2:1::101/128"))
    }

    @Test("A DHCP NIC doesn't take the resolver route from a NIC on another network")
    func dhcpNICLeavesOtherNetworksResolverRoute() throws {
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                dhcpNIC(ip6: "fd00::5", resolver: ["169.254.1.0", "fd00:ec2:1::100"]),
                staticNIC(
                    mac: "52:54:00:aa:bb:02", ip: "192.168.2.5", ip6: "fd01::5",
                    resolver: ["169.254.1.1", "fd00:ec2:1::101"]),
            ]))
        #expect(!yaml.contains("- to: 169.254.1.0/32"))
        #expect(yaml.contains("- to: 169.254.1.1/32"))
        #expect(yaml.contains("- to: fd00:ec2:1::100/128"))
        #expect(yaml.contains("- to: fd00:ec2:1::101/128"))
    }

    @Test("Two NICs on one network carry the resolver route once")
    func oneNICPerFamilyClaimsTheRoute() throws {
        // Two interfaces claiming one destination is a duplicate route the guest
        // resolves arbitrarily.
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                staticNIC(mac: "52:54:00:aa:bb:01", ip: "192.168.1.5", resolver: ["169.254.1.0", "fd00:ec2:1::100"]),
                staticNIC(mac: "52:54:00:aa:bb:02", ip: "192.168.1.6", resolver: ["169.254.1.0", "fd00:ec2:1::100"]),
            ]))
        #expect(yaml.components(separatedBy: "- to: 169.254.1.0/32").count - 1 == 1)
    }

    @Test("The metadata and resolver claims are tracked independently")
    func claimsAreIndependentPerService() throws {
        // The NIC that discharges the metadata route is not necessarily the one
        // that discharges the resolver route.
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                staticNIC(mac: "52:54:00:aa:bb:01", ip: "192.168.1.5", metadata: true, resolver: []),
                staticNIC(
                    mac: "52:54:00:aa:bb:02", ip: "192.168.1.6", metadata: false,
                    resolver: ["169.254.1.0", "fd00:ec2:1::100"]),
            ]))
        #expect(yaml.contains("- to: 169.254.169.254/32"))
        #expect(yaml.contains("- to: 169.254.1.0/32"))
    }

    // MARK: - NICs without IPv4

    private func ipv6NIC(
        dhcp: Bool, dnsServers: [String] = [], resolver: [String] = ["169.254.1.0", "fd00:ec2:1::100"]
    ) -> ResolvedNetworkAttachment {
        ResolvedNetworkAttachment(
            network: "six",
            attachment: .tap(interface: "tap0123456789ab"),
            macAddress: "52:54:00:aa:bb:cc",
            ip6Address: "fd12::100",
            prefixLength6: 64,
            gateway6: "fd12::1",
            dhcpEnabled: dhcp,
            dnsServers: dnsServers,
            metadataEnabled: true,
            resolverAddresses: resolver)
    }

    @Test("A DHCP NIC without IPv4 asks for IPv6 only, and reaches both services over IPv6")
    func ipv6OnlyDHCP() throws {
        let yaml = try #require(CloudInitProvisioner.networkConfigYAML(for: [ipv6NIC(dhcp: true)]))
        // Waiting for a DHCPv4 answer that never comes would hold up the boot.
        #expect(!yaml.contains("dhcp4: true"))
        #expect(yaml.contains("dhcp6: true"))
        #expect(yaml.contains("accept-ra: true"))
        #expect(yaml.contains("- to: fd00:ec2::254/128"))
        #expect(yaml.contains("- to: fd00:ec2:1::100/128"))
        #expect(!yaml.contains("169.254."))
    }

    @Test("A static NIC without IPv4 gets its address, route and resolver over IPv6 only")
    func ipv6OnlyStatic() throws {
        let yaml = try #require(CloudInitProvisioner.networkConfigYAML(for: [ipv6NIC(dhcp: false)]))
        #expect(yaml.contains("addresses:\n      - fd12::100/64"))
        #expect(yaml.contains("gateway6: fd12::1"))
        #expect(yaml.contains("- to: fd00:ec2::254/128"))
        #expect(yaml.contains("fd00:ec2:1::100"))
        #expect(!yaml.contains("gateway4") && !yaml.contains("169.254."))

        // IPv4 servers are out of reach, and each would cost a lookup its timeout.
        let own = try #require(
            CloudInitProvisioner.networkConfigYAML(
                for: [ipv6NIC(dhcp: false, dnsServers: ["1.1.1.1", "2606:4700:4700::1111"], resolver: [])]))
        #expect(own.contains("2606:4700:4700::1111") && !own.contains("1.1.1.1"))
    }

    @Test("A NIC without IPv4 leaves the IPv4 metadata route to the next one")
    func ipv6OnlyLeavesIPv4Claims() throws {
        let yaml = try #require(
            CloudInitProvisioner.networkConfigYAML(for: [
                ipv6NIC(dhcp: false), staticNIC(mac: "52:54:00:aa:bb:02", ip: "192.168.1.6", metadata: true),
            ]))
        #expect(yaml.components(separatedBy: "- to: 169.254.169.254/32").count == 2)
        #expect(yaml.components(separatedBy: "- to: fd00:ec2::254/128").count == 2)
    }
}
