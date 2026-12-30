import Foundation

/// Where a site's S3 gateway is.
public struct ObjectGatewayAddress: Equatable, Sendable {
    /// In lower case and without a dot at the end.
    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Nil for a URL without a DNS name, since guests find their way by the name.
    public init?(_ endpoint: String) {
        guard let url = URLComponents(string: endpoint), let scheme = url.scheme?.lowercased(),
            ["http", "https"].contains(scheme), var host = url.host?.lowercased()
        else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard DNSNameSyntax.isValidDomainName(host), !IPFamily.ipv4.matches(host) else { return nil }
        self.init(host: host, port: url.port ?? (scheme == "https" ? 443 : 80))
    }
}
