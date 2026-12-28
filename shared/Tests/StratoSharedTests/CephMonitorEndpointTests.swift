import StratoShared
import Testing

@Suite("Ceph monitor endpoints")
struct CephMonitorEndpointTests {
    @Test(
        "Messenger v2 endpoints retain their host and port spelling for disk attachments",
        arguments: [
            ("v2:mon-1.internal:1", "mon-1.internal", "1"),
            ("v2:192.0.2.1:03300", "192.0.2.1", "03300"),
            ("v2:[2001:db8::1]:65535", "2001:db8::1", "65535"),
        ])
    func valid(endpoint: String, host: String, port: String) throws {
        let parsed = CephMonitorEndpoint(endpoint)
        try parsed.validateMessengerV2()
        #expect(parsed.host == host)
        #expect(parsed.port == port)
    }

    @Test(
        "New storage requires an explicit v2 address and usable port",
        arguments: [
            ("mon:6789", CephMonitorEndpoint.ValidationError.missingVersion),
            ("v2:2001:db8::1:3300", .missingAddress),
            ("v2::3300", .missingAddress),
            ("v2:[2001:db8::1]3300", .invalidBracketSyntax),
            ("v2:[mon:3300", .invalidBracketSyntax),
            ("v2:[mon]:3300", .invalidIPv6Host),
            ("v2:mon,other:3300", .invalidHostname),
            ("v2:mon:0", .invalidPort),
            ("v2:[::1]:65536", .invalidPort),
            ("v2:mon:", .invalidPort),
        ])
    func invalid(endpoint: String, reason: CephMonitorEndpoint.ValidationError) {
        #expect(throws: reason) { try CephMonitorEndpoint(endpoint).validateMessengerV2() }
    }
}
