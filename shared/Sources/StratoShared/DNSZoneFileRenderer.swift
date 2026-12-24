import Foundation

/// Renders DNS zones as zone files (RFC 1035 master files).
///
/// Shared because two things write them from the same records: the agent, for
/// each network's guest resolver, and the control plane, for the zones outside
/// clients may resolve (ADR 0016). The callers supply the serial and SOA timers,
/// which is where the two differ.
///
/// Pure by construction. A zone file is a document CoreDNS parses as a whole: one
/// malformed line does not cost a record, it costs every name in the zone. So a
/// record that cannot be written is left out and reported, never passed through.
public enum DNSZoneFileRenderer {
    /// The record types a zone file publishes here.
    ///
    /// Deliberately not "everything the model has": each type below has a
    /// checked value shape in `validated(_:)`, and a type with no check would be
    /// interpolated into the file unexamined. Adding one means adding its
    /// validation in the same commit.
    public static let supportedTypes: Set<String> = ["A", "AAAA", "CNAME", "TXT", "SRV", "PTR"]

    /// The TTL used for a record the control plane sent without one, and for the
    /// synthesized SOA/NS. Matches `DNSRecord.defaultTTL`, which is where an
    /// authored record's TTL comes from when the operator does not choose.
    public static let defaultTTL = 300

    /// The SOA's timers, in seconds.
    public struct SOATimers: Equatable, Sendable {
        /// How often a secondary checks for a higher serial.
        public let refresh: Int
        /// How long a secondary waits after a failed check.
        public let retry: Int
        /// How long a secondary keeps answering when checks keep failing.
        public let expire: Int
        /// How long a resolver may remember that a name does not exist.
        public let minimum: Int

        public init(refresh: Int, retry: Int, expire: Int, minimum: Int) {
            self.refresh = refresh
            self.retry = retry
            self.expire = expire
            self.minimum = minimum
        }
    }

    /// One zone file's worth of records.
    public struct Zone: Equatable, Sendable {
        /// The zone's name, lowercased and without a trailing dot.
        public let origin: String
        /// The name diagnostics use: the zone as it was sent.
        public let label: String
        public let records: [DesiredDNSRecord]
    }

    // MARK: - Grouping

    /// The zone files `zones` need, ordered by origin: one per zone, plus a
    /// reverse zone for each prefix their PTR records fall in.
    public static func zones(from zones: [DesiredDNSZone]) -> (zones: [Zone], diagnostics: [String]) {
        var diagnostics: [String] = []

        // Everything is bucketed by **origin**, not by zone, and one file is
        // written per origin. Two things make that necessary rather than tidy:
        //
        //  - A `PTR` for 10.0.0.5 is owned by `0.0.10.in-addr.arpa`, never by
        //    the forward zone the address's name lives in. Writing one into the
        //    forward file would make CoreDNS refuse the zone as out of
        //    bailiwick, so PTRs are pulled out and regrouped.
        //  - `0.0.10.in-addr.arpa` is itself a legal `DNSZone` name, so an
        //    operator can author one. Emitting the forward zone and the
        //    synthesized reverse zone separately would then write two files at
        //    one path and two server blocks for one origin — and CoreDNS
        //    refuses to start on a duplicate zone block, which costs the network
        //    its whole resolver rather than one zone.
        var recordsByOrigin: [String: [DesiredDNSRecord]] = [:]
        var labelForOrigin: [String: String] = [:]

        for zone in zones.sorted(by: { $0.zoneName < $1.zoneName }) {
            let origin = normalizedOrigin(zone.zoneName)
            guard DNSNameSyntax.isValidDomainName(zone.zoneName) else {
                diagnostics.append("zone '\(zone.zoneName)' has an invalid name; skipped")
                continue
            }
            // Present even with no records, so an empty attached zone is still
            // served authoritatively. Without the entry the catch-all would
            // forward its names upstream, which is the wrong answer: an empty
            // internal zone should NXDOMAIN, not leak the query.
            if recordsByOrigin[origin] == nil { recordsByOrigin[origin] = [] }
            labelForOrigin[origin] = zone.zoneName

            for record in zone.records.values {
                let type = record.type.uppercased()
                guard supportedTypes.contains(type) else {
                    diagnostics.append("zone '\(zone.zoneName)': record type \(type) is not realized")
                    continue
                }
                if type == "PTR" {
                    // Grouped at the /24 and /64 boundary derived from the PTR
                    // name itself, not from the network's subnet — which this
                    // renderer does not have, and which would be the wrong key
                    // anyway for a zone attached to two networks. The
                    // consequence is that a reverse lookup in a prefix with
                    // no record here is not answered, which is correct: it is not
                    // our name to answer for.
                    guard let reverseOrigin = reverseOrigin(forPTRName: record.name) else {
                        diagnostics.append(
                            "zone '\(zone.zoneName)': PTR '\(record.name)' is not a reverse name; skipped")
                        continue
                    }
                    recordsByOrigin[reverseOrigin, default: []].append(record)
                    labelForOrigin[reverseOrigin] = labelForOrigin[reverseOrigin] ?? reverseOrigin
                } else {
                    recordsByOrigin[origin, default: []].append(record)
                }
            }
        }

        let grouped = recordsByOrigin.keys.sorted().map { origin in
            Zone(origin: origin, label: labelForOrigin[origin] ?? origin, records: recordsByOrigin[origin] ?? [])
        }
        return (grouped, diagnostics)
    }

    // MARK: - Contents

    /// The text of one zone file.
    public static func contents(
        of zone: Zone, serial: UInt32, timers: SOATimers
    ) -> (contents: String, diagnostics: [String]) {
        var diagnostics: [String] = []

        // A CNAME may not coexist with other data at the same owner name (RFC
        // 1034 §3.6.2), and CoreDNS's `file` plugin refuses to load a zone that
        // violates it. Dropping the CNAME rather than the address records is the
        // right direction: the addresses are what the derived tier produced from
        // real VMs, and `DNSZoneAssembler.merge` has already decided derived
        // beats authored on a collision.
        var namesWithOtherData: Set<String> = []
        // The apex always carries the synthesized SOA and NS, so a CNAME there
        // violates the rule even in a zone with no other records. Reachable:
        // `DNSName.normalizedRecordName` accepts `@`, and the write-time
        // conflict check only compares against derived names and sibling rows —
        // of which the apex has none.
        namesWithOtherData.insert(zone.origin)
        for record in zone.records where record.type.uppercased() != "CNAME" {
            namesWithOtherData.insert(record.name.lowercased())
        }

        var lines: [String] = []
        for record in zone.records.sorted(by: { ($0.name, $0.type) < ($1.name, $1.type) }) {
            let type = record.type.uppercased()
            guard DNSNameSyntax.isValidOwnerName(record.name) else {
                diagnostics.append("zone '\(zone.label)': owner name '\(record.name)' is invalid; skipped")
                continue
            }
            if type == "CNAME", namesWithOtherData.contains(record.name.lowercased()) {
                diagnostics.append(
                    "zone '\(zone.label)': CNAME at '\(record.name)' coexists with other data; skipped")
                continue
            }
            let ttl = record.ttl
            for value in record.values.values {
                guard let rdata = validated(value, forType: type) else {
                    diagnostics.append(
                        "zone '\(zone.label)': \(type) value at '\(record.name)' is malformed; skipped")
                    continue
                }
                lines.append("\(absolute(record.name))\t\(ttl)\tIN\t\(type)\t\(rdata)")
            }
        }

        let body =
            """
            $ORIGIN \(zone.origin).
            $TTL \(defaultTTL)
            @\t\(defaultTTL)\tIN\tSOA\t\(nameserverName) \(hostmasterName) (\
            \(serial) \(timers.refresh) \(timers.retry) \(timers.expire) \(timers.minimum) )
            @\t\(defaultTTL)\tIN\tNS\t\(nameserverName)
            \(lines.joined(separator: "\n"))
            """ + "\n"
        return (body, diagnostics)
    }

    /// The SOA `MNAME` and the zone's single `NS`, deliberately **outside** every
    /// zone this renders.
    ///
    /// `.invalid` is reserved by RFC 2606 and can never be a real name, so
    /// nothing resolves it and nothing needs to: clients are pointed at a server's
    /// address, secondaries are configured with one, and a zone loads without its
    /// NS target existing. An in-zone name like `ns.<zone>` would have needed glue, and —
    /// the reason this is not merely tidier — would collide with a tenant's own
    /// record: a VM whose hostname is `ns`, or an authored `CNAME` at that name,
    /// would put a CNAME beside other data and make CoreDNS refuse the entire
    /// zone.
    static let nameserverName = "ns.strato.invalid."
    /// The SOA `RNAME`. Out of zone for `nameserverName`'s reason; nothing ever
    /// mails it.
    static let hostmasterName = "hostmaster.strato.invalid."

    // MARK: - Names

    /// The zone origin without a trailing dot, lowercased.
    static func normalizedOrigin(_ name: String) -> String {
        var origin = name.lowercased()
        while origin.hasSuffix(".") { origin.removeLast() }
        return origin
    }

    /// A record's owner name as an absolute name. Written absolute rather than
    /// relative to `$ORIGIN` because the control plane already sends every name
    /// fully qualified (`DNSName.qualified`), and re-relativizing it would mean
    /// this renderer deciding whether a name is in bailiwick — a decision that
    /// is wrong exactly once and silently.
    static func absolute(_ name: String) -> String {
        name.hasSuffix(".") ? name : name + "."
    }

    /// The reverse zone a `PTR` owner name belongs to.
    ///
    /// `/24` for `in-addr.arpa` (drop the host label) and `/64` for `ip6.arpa`
    /// (drop the 16 host nibbles). Those are the boundaries Strato's own
    /// allocation works in — IPv6 subnets are always a `/64`, and a v4 tenant
    /// subnet is rarely larger than a `/24` — so a zone lines up with a subnet in
    /// the common case without this needing to know the subnet.
    ///
    /// Nil when the name is not a reverse name at all, which is a record the
    /// control plane should not have produced.
    static func reverseOrigin(forPTRName name: String) -> String? {
        let lowered = normalizedOrigin(name)
        let labels = lowered.split(separator: ".").map(String.init)
        if lowered.hasSuffix(".in-addr.arpa") {
            // <host>.<c>.<b>.<a>.in-addr.arpa → <c>.<b>.<a>.in-addr.arpa
            // 3 octets + `in-addr` + `arpa` is the zone itself; a PTR needs at
            // least one host label above it. Checked before the arithmetic
            // below, which would otherwise trap on a negative `dropFirst`.
            guard labels.count > 5 else { return nil }
            return labels.dropFirst(labels.count - 3 - 2).joined(separator: ".")
        }
        if lowered.hasSuffix(".ip6.arpa") {
            // 32 nibbles + "ip6" + "arpa"; a /64 keeps the leading 16 nibbles.
            guard labels.count > 2 + 16 else { return nil }
            return labels.dropFirst(labels.count - 16 - 2).joined(separator: ".")
        }
        return nil
    }

    // MARK: - Values

    /// A record value re-checked against its type's shape, and quoted where the
    /// zone-file grammar needs it.
    ///
    /// Re-validated rather than trusted on `OVNDNSRecords.flatten`'s reasoning,
    /// which is even sharper here: an unquoted space in a TXT value or a stray
    /// newline anywhere does not corrupt one record, it shifts every line after
    /// it and CoreDNS refuses to load the file — costing the network every name
    /// in the zone, and (because the Corefile references a file that will not
    /// parse) potentially the resolver's ability to start at all.
    static func validated(_ value: String, forType type: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isNewline }) else { return nil }
        switch type {
        case "A":
            return IPv4Address(trimmed) != nil ? trimmed : nil
        case "AAAA":
            return IPv6Address(trimmed) != nil ? trimmed : nil
        case "CNAME", "PTR":
            let target = normalizedOrigin(trimmed)
            return DNSNameSyntax.isValidDomainName(target) ? absolute(target) : nil
        case "TXT":
            return quotedTXT(trimmed)
        case "SRV":
            return validatedSRV(trimmed)
        default:
            return nil
        }
    }

    /// A TXT value as one or more quoted character-strings.
    ///
    /// Rejects a value carrying a `"` or `\` outright rather than escaping it.
    /// Escaping would be correct and is what a full zone-file writer does, but
    /// the value round-trips through the control plane's API and its OVN
    /// sibling unescaped, so an escape here would make the same record read
    /// differently depending on which backend answered.
    ///
    /// Split at 255 octets because a character-string cannot be longer, and a
    /// long TXT (a DKIM key) is expressed as several adjacent strings — which
    /// concatenate back into one value at the resolver.
    static func quotedTXT(_ value: String) -> String? {
        guard !value.contains("\""), !value.contains("\\") else { return nil }
        let bytes = Array(value.utf8)
        guard bytes.count <= 65_535 else { return nil }
        var chunks: [String] = []
        var index = 0
        while index < bytes.count {
            var end = min(index + 255, bytes.count)
            // Back the boundary up to a UTF-8 lead byte. Splitting mid-codepoint
            // would make the decode below fail and drop the whole value — so a
            // long non-ASCII TXT would vanish for a reason nothing about it
            // suggests. Continuation bytes are `10xxxxxx`.
            while end > index, end < bytes.count, bytes[end] & 0xC0 == 0x80 { end -= 1 }
            guard end > index, let chunk = String(bytes: bytes[index..<end], encoding: .utf8) else {
                return nil
            }
            chunks.append("\"\(chunk)\"")
            index = end
        }
        return chunks.isEmpty ? "\"\"" : chunks.joined(separator: " ")
    }

    /// An SRV value: `priority weight port target`, the same four fields the
    /// control plane validates on write (`DNSZoneService.validatedSRVValue`).
    static func validatedSRV(_ value: String) -> String? {
        let fields = value.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard fields.count == 4,
            let priority = UInt16(fields[0]), let weight = UInt16(fields[1]),
            let port = UInt16(fields[2])
        else { return nil }
        let target = normalizedOrigin(fields[3])
        // A single `.` is the RFC 2782 "service definitively not available"
        // target, and it is not a domain name — so it needs its own arm rather
        // than falling into the grammar check.
        guard target.isEmpty || DNSNameSyntax.isValidDomainName(target) else { return nil }
        return "\(priority) \(weight) \(port) \(target.isEmpty ? "." : absolute(target))"
    }
}
