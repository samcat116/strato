import Foundation
import Testing

@testable import StratoShared

/// The value checks behind a zone file, and the parts its two callers choose.
/// How whole zones render is covered through the agent's `CoreDNSZoneRenderer`.
@Suite("DNS zone file renderer")
struct DNSZoneFileRendererTests {
    @Test("The caller's serial and timers become the SOA")
    func soaComesFromTheCaller() throws {
        let zones = DNSZoneFileRenderer.zones(from: [
            DesiredDNSZone(
                zoneId: UUID(), zoneName: "corp.example.com", networkIds: [], records: [], recordsHash: "")
        ]).zones
        let (contents, diagnostics) = DNSZoneFileRenderer.contents(
            of: try #require(zones.first), serial: 42,
            timers: .init(refresh: 1, retry: 2, expire: 3, minimum: 4))
        #expect(contents.contains("SOA\tns.strato.invalid. hostmaster.strato.invalid. (42 1 2 3 4 )"))
        #expect(diagnostics.isEmpty)
    }

    @Test("A truncated reverse name does not trap")
    func shortReverseNameIsRejected() {
        // The arithmetic that drops the host labels would go negative on a name
        // shorter than the zone it implies.
        #expect(DNSZoneFileRenderer.reverseOrigin(forPTRName: "10.in-addr.arpa") == nil)
        #expect(DNSZoneFileRenderer.reverseOrigin(forPTRName: "0.10.in-addr.arpa") == nil)
        #expect(DNSZoneFileRenderer.reverseOrigin(forPTRName: "0.0.10.in-addr.arpa") == nil)
        #expect(DNSZoneFileRenderer.reverseOrigin(forPTRName: "a.b.ip6.arpa") == nil)
    }

    @Test("A long non-ASCII TXT chunks on codepoint boundaries rather than vanishing")
    func longUnicodeTXTChunksSafely() throws {
        // Slicing mid-codepoint makes the UTF-8 decode fail and drops the whole
        // value, for a reason nothing about the record suggests.
        let value = String(repeating: "é", count: 200)  // 400 bytes
        let quoted = try #require(DNSZoneFileRenderer.quotedTXT(value))
        #expect(quoted.contains("\" \""))
        // Every chunk is valid text, and they concatenate back to the original.
        let rejoined = quoted.split(separator: " ").map {
            String($0.dropFirst().dropLast())
        }.joined()
        #expect(rejoined == value)
    }

    @Test("A TXT value carrying a quote or backslash is refused rather than escaped")
    func txtEscapesAreRefused() {
        // Escaping would be correct for a zone file and is what a full writer
        // does, but the value round-trips through the API and the OVN driver
        // unescaped — so an escape here would make one record read differently
        // depending on which backend answered.
        #expect(DNSZoneFileRenderer.quotedTXT("say \"hi\"") == nil)
        #expect(DNSZoneFileRenderer.quotedTXT("back\\slash") == nil)
        #expect(DNSZoneFileRenderer.quotedTXT("plain") == "\"plain\"")
    }

    @Test("A long TXT is split into adjacent character-strings")
    func longTXTIsChunked() throws {
        // A character-string cannot exceed 255 octets; adjacent strings
        // concatenate back into one value at the resolver.
        let value = String(repeating: "a", count: 300)
        let quoted = try #require(DNSZoneFileRenderer.quotedTXT(value))
        #expect(quoted.hasPrefix("\"" + String(repeating: "a", count: 255) + "\" \""))
        #expect(quoted.hasSuffix(String(repeating: "a", count: 45) + "\""))
    }

    @Test("A newline in any value is refused")
    func newlinesAreRefused() {
        // A stray newline shifts every line after it and CoreDNS refuses the
        // whole file — the failure this validation exists for.
        #expect(DNSZoneFileRenderer.validated("10.0.0.1\n; evil", forType: "A") == nil)
        #expect(DNSZoneFileRenderer.validated("a.example\nb.example", forType: "CNAME") == nil)
    }

    @Test("Values are re-checked against their type's shape")
    func valuesAreTypeChecked() {
        #expect(DNSZoneFileRenderer.validated("10.0.0.1", forType: "A") == "10.0.0.1")
        #expect(DNSZoneFileRenderer.validated("fd00::1", forType: "A") == nil)
        #expect(DNSZoneFileRenderer.validated("fd00::1", forType: "AAAA") == "fd00::1")
        #expect(DNSZoneFileRenderer.validated("10.0.0.1", forType: "AAAA") == nil)
        #expect(DNSZoneFileRenderer.validated("a.example.com", forType: "CNAME") == "a.example.com.")
        #expect(DNSZoneFileRenderer.validated("not a name", forType: "CNAME") == nil)
    }

    @Test("SRV keeps its four fields, and the RFC 2782 null target")
    func srvIsValidated() {
        #expect(
            DNSZoneFileRenderer.validatedSRV("10 20 5060 sip.example.com") == "10 20 5060 sip.example.com.")
        // A single `.` means "definitively not available" and is not a name.
        #expect(DNSZoneFileRenderer.validatedSRV("0 0 0 .") == "0 0 0 .")
        #expect(DNSZoneFileRenderer.validatedSRV("10 20 sip.example.com") == nil)
        #expect(DNSZoneFileRenderer.validatedSRV("10 20 99999 sip.example.com") == nil)
    }
}
