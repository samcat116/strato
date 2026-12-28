/// Ceph monitor coordinates. Existing disk attachments can include a bare host,
/// host:port or unbracketed IPv6 address. New storage configurations must pass
/// ``validateMessengerV2()`` at both admission and use.
public struct CephMonitorEndpoint: Sendable {
    public let host: String
    /// Keep the spelling from the attachment when rendering a libvirt host.
    public let port: String?
    private let isMessengerV2: Bool
    private enum Syntax { case bracketed, unclosedBracket, plain }
    private let syntax: Syntax

    public init(_ endpoint: String) {
        isMessengerV2 = endpoint.hasPrefix("v2:")
        let address = endpoint.dropFirst(isMessengerV2 ? 3 : 0)
        if address.first == "[", let close = address.firstIndex(of: "]") {
            syntax = .bracketed
            host = String(address[address.index(after: address.startIndex)..<close])
            let remainder = address[address.index(after: close)...]
            port = remainder.first == ":" ? String(remainder.dropFirst()) : nil
            return
        }
        syntax = address.first == "[" ? .unclosedBracket : .plain
        if let colon = address.firstIndex(of: ":"), colon == address.lastIndex(of: ":") {
            host = String(address[..<colon])
            port = String(address[address.index(after: colon)...])
        } else {
            host = String(address)
            port = nil
        }
    }

    public enum ValidationError: String, Error {
        case missingVersion = "Each monitor endpoint must use msgr2 syntax 'v2:host:port'"
        case missingAddress = "Each monitor endpoint must use 'v2:host:port'"
        case invalidBracketSyntax = "IPv6 monitor endpoints must use 'v2:[address]:port'"
        case invalidIPv6Host = "IPv6 monitor endpoints must contain a bracketed IPv6 address"
        case invalidHostname = "Monitor host names contain an invalid character"
        case invalidPort = "Each monitor endpoint must contain a host and port from 1 through 65535"
    }

    public func validateMessengerV2() throws(ValidationError) {
        guard isMessengerV2 else { throw .missingVersion }
        switch syntax {
        case .unclosedBracket:
            throw .invalidBracketSyntax
        case .bracketed:
            guard port != nil else { throw .invalidBracketSyntax }
            guard host.contains(":"),
                host.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" })
            else { throw .invalidIPv6Host }
        case .plain:
            guard port != nil, !host.isEmpty else { throw .missingAddress }
            guard host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) else {
                throw .invalidHostname
            }
        }
        guard let port, let number = UInt16(port), number > 0 else { throw .invalidPort }
    }
}
