/// RFC 1123 name syntax shared by API validation and document renderers.
///
/// The API normalizes names before storing them. Renderers also accept uppercase
/// and recheck syntax to handle legacy rows and names from other senders.
public enum DNSNameSyntax {
    /// RFC 1035 allows up to 63 octets per label and 255 including length
    /// bytes for a full name, leaving 253 ASCII characters in text form.
    public static let maxLabelLength = 63
    public static let maxNameLength = 253

    /// Whether `label` is a legal RFC 1123 host label: 1–63 characters of
    /// letters, digits, and hyphens, not starting or ending with a hyphen.
    public static func isValidLabel(_ label: String) -> Bool {
        guard (1...maxLabelLength).contains(label.count) else { return false }
        guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
        return label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// Whether `name` is a sequence of valid labels — one or more, since a
    /// single-label search domain (`internal`, `lan`) is legitimate.
    public static func isValidDomainName(_ name: String) -> Bool {
        guard (1...maxNameLength).contains(name.count) else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            isValidLabel(String($0))
        }
    }

    /// Whether `name` is legal as a **record owner** name: `isValidDomainName`
    /// plus a leading `*` wildcard label and RFC 8552 underscored labels
    /// (`_sip._tcp.example.com`).
    ///
    /// The API also permits a bare wildcard relative to the zone. A rendered
    /// owner must include the zone itself. Neither underscores nor wildcards
    /// belong in a host name or a DHCP search domain.
    public static func isValidOwnerName(_ name: String) -> Bool {
        guard (1...maxNameLength).contains(name.count) else { return false }
        var labels = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if labels.first == "*" { labels.removeFirst() }
        guard !labels.isEmpty else { return false }
        return labels.allSatisfy { label in
            guard label.hasPrefix("_") else { return isValidLabel(label) }
            // The underscore is a prefix marker, not a character the rest of the
            // label may use.
            return isValidLabel(String(label.dropFirst()))
        }
    }
}
